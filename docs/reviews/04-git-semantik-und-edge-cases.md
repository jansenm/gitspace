# Review 04 – Git-Semantik und Edge Cases

**Stand:** 2026-12-16  
**Scope:** Ref-/Branch-Auflösung, Validierung, Worktrees, Status/History, Rebase-Basen und -Konflikte, Push, Fetch/Mirror, Dateinamen und Git-Ausgaben.  
**Methode:** Statische Analyse der Git-Adapter und Aufrufer; gezielte `git check-ref-format`-Gegenproben.

## Zusammenfassung

Die Git-Integration ist überwiegend sauber gekapselt: Argumente werden als Listen an Git übergeben (keine Shell-Interpolation), Ref-Validierung blockiert viele option-artige und mehrdeutige Namen, `--porcelain=v2 -z` wird für maschinenlesbare Ausgaben genutzt, und Push nutzt einen expliziten Refspec statt impliziter Upstreams. Dennoch gibt es einige semantische Fallen: einen stillen Fallback bei einer **veralteten aufgezeichneten Rebase-Basis**, eine Lücke bei der **Branch-Namen-Validierung**, Sonderfälle bei **`origin/*`-Branch-Namen**, sowie einen **Argument-Injection-Pfad in `tar`** beim Archivieren untracked Dateien.

## Befunde

### F-04-01 – `tar`-Aufruf beim Archivieren untracked Dateien ist anfällig für Options-Injection

**Schwere:** Hoch (Security-/Datenverlust-Randfall)  
**Orte:** `lib/gitspace/safety.ex:95-104`, aufgerufen aus `lib/gitspace/teardown.ex:490-500`

`Safety.archive_untracked!/3` ruft auf:

```elixir
System.cmd(tar, ["-czf", out, "-C", worktree | paths], ...)
```

Die `paths` stammen aus Repository-Inhalten (`git status --porcelain=v2 -z --untracked-files=normal`). Ein untracked Dateiname wie `--checkpoint-action=exec=...` oder `-C` wird von GNU `tar` als Option interpretiert, weil kein `--` vor die Pfade gesetzt wird. Beim `workspace rm --force` eines riskanten Worktrees kann ein präpariertes Repository so tar-Kommandos ausführen oder Archivierungsoptionen umbiegen.

**Empfehlung:**
- `["-czf", out, "-C", worktree, "--" | paths]` verwenden; zusätzlich Dateinamen mit führendem `-` oder Steuerzeichen ablehnen/gesondert behandeln.
- Bevorzugt `git ls-files --others --exclude-standard -z` oder eine Archivierungsmethode mit expliziten Dateilisten ohne Options-Parsing.
- Test mit untracked Dateien namens `-C`, `--help`, `--checkpoint-action=...`.

### F-04-02 – Veraltete aufgezeichnete Rebase-Basis fällt still auf den Upstream zurück

**Schwere:** Hoch/Mittel  
**Orte:** `lib/gitspace/git/refs.ex:189-203`, `lib/gitspace/git/history.ex:156-175`, Aufrufer `lib/gitspace/git/rebase.ex:294-305`

`Refs.rebase_base/2` behandelt jede Rückgabe von `recorded_base/2` außer `{:ok, base}` gleich und fällt dann auf `upstream_ref/2` zurück:

```elixir
case recorded_base(worktree, status) do
  {:ok, base} -> {:ok, base}
  _ -> case upstream_ref(worktree, status) do ... end
end
```

`recorded_base/2` liefert aber bewusst `{:stale, base}`, wenn der konfigurierte Ref nicht mehr auflöst (z. B. nach `git fetch --prune` oder gelöschtem Remote-Branch). In diesem Fall wird nicht gemeldet, dass die Basis fehlt, sondern still auf den konfigurierten Upstream (bei Topic-Branches typischerweise der gleichnamige Push-Branch) zurückgefallen. `gitspace base` zeigt zwar `recorded (missing)`, aber `gitspace rebase` rebased unbemerkt auf einen anderen Ref.

**Auswirkung:** Ein Rebase kann unbemerkt auf einen anderen Ref als die ursprünglich aufgezeichnete Basis wechseln. Der bestehende Test `ignores a recorded base that no longer resolves` (`test/gitspace/git/rebase_test.exs`) dokumentiert dieses Verhalten zwar als gewollt; in der Nutzerdokumentation ist der Unterschied zwischen „keine Basis aufgezeichnet“ und „Basis veraltet“ aber nicht eindeutig erklärt.

**Empfehlung:**
- Entscheiden: Soll `{:stale, base}` bewusst auf den Upstream zurückfallen (dann im README/Help bei `base`/`rebase` explizit dokumentieren und im Ergebnis sichtbar machen, z. B. Hinweis „stale base ignored; using upstream“), oder soll es einen Fehler mit Hinweis `gitspace base <target> <new-ref>`/`--clear` geben? Gegebenenfalls `--allow-stale-base`/`--upstream` explizit anbieten.
- `History.incoming_ref/3` und `branch_base/3` dieselbe Regel verwenden lassen, damit Anzeige und Rebase übereinstimmen.
- Tests: aufgezeichnete Basis löschen/fetchen-prunen, dann `rebase`, `log --incoming`, `base` und Doku-Erwartung prüfen (der bestehende Test müsste bei Verhaltensänderung angepasst werden).

### F-04-03 – Branch-Validierung bildet `git check-ref-format --branch` nicht vollständig ab

**Schwere:** Mittel  
**Orte:** `lib/gitspace/layout.ex:219-225`, `lib/gitspace/create.ex:1120-1125`

`Layout.valid_branch?/1` prüft eine Reihe von Verboten, akzeptiert aber u. a.:

- `foo//bar` (doppelte Slashes; `git check-ref-format --branch` lehnt ab),
- `foo.lock/bar` (Komponente endet auf `.lock`),
- `foo/.bar` (Komponente beginnt mit `.`),
- `HEAD` (kein gültiger Branch-Name).

Die Validierung läuft vor der Planung, aber Git lehnt solche Namen erst beim eigentlichen `git worktree add -b ...` ab. Bei mehreren Membern kann das zu einem partiellen Workspace führen (erste Member angelegt, Folgemember scheitert am Git-Fehler), statt früh mit einer klaren Validierungsmeldung abzubrechen. `valid_topic?/1` erlaubt ebenfalls Segmente, die in abgeleiteten Branches problematisch sind, auch wenn der Workspace-Slug separat bereinigt wird.

**Empfehlung:**
- Entweder vollständige Git-Regeln implementieren (inkl. Komponentenprüfung, `//`, `.lock`, `HEAD`) oder vor der Planung `git check-ref-format --branch <name>` gegen den Mirror/Checkout ausführen und das Ergebnis cachen.
- Tests mit `foo//bar`, `foo.lock/bar`, `HEAD`, `foo/.bar`; prüfe, dass kein Worktree angelegt wird, bevor der Name validiert ist.

### F-04-04 – Lokale Branches mit `origin/`-Präfix werden als Remote-Branch fehlklassifiziert

**Schwere:** Mittel  
**Orte:** `lib/gitspace/git/refs.ex:23-45,79-105`

`Refs.resolve/2` ruft zuerst `strip_origin/1` auf. Für einen Ref `origin/foo` wird deshalb **nicht** zuerst `local_info` geprüft, sondern `remote_info(bare, "foo")` gesucht; existiert kein `refs/remotes/origin/foo`, fällt es auf `commit_info(bare, "origin/foo")` zurück. Ein lokal existierender Branch `origin/foo` (Git erlaubt solche Namen) wird dadurch:

- als Remote-Branch `foo` interpretiert, wenn `origin/foo` existiert, oder
- als Commit/`detached` aufgelöst, wenn nur der lokale Branch existiert.

Das verletzt die dokumentierte Priorität „local branch wins over remote branch" für diesen Namensraum.

**Empfehlung:**
- Zuerst exakte lokale Branch-Prüfung (`local_info(bare, ref)`), erst danach die `origin/`-Alias-Auflösung; oder `origin/`-Präfix nur verwenden, wenn kein lokaler Branch mit exakt diesem Namen existiert.
- Test mit einem lokalen Branch `origin/foo` und/oder Remote-Branch `foo`.

### F-04-05 – Branch-Commit-Zählung kann für nicht abgeleitete Branches gegen den Projekt-Default statt gegen den Upstream zählen

**Schwere:** Mittel/Niedrig  
**Orte:** `lib/gitspace/git/history.ex:156-175,108-130`

`branch_base/3` fällt ohne aufgezeichnete `gitspace-base` zuerst auf `origin/<default_branch>` zurück und erst danach auf den konfigurierten Upstream. Für einen normalen Branch, der z. B. `origin/release/2.4` trackt, der Projektdefault aber `main` ist, zeigen `log --branch-commits` und die `UNMERGED`-Spalte in `ls` alle Commits seit `origin/main` statt seit `origin/release/2.4`. Das kann bei langlebigen Release-Branches zu großen, irreführenden Zahlen und falschen Risiko-/Übersichtsanzeigen führen.

**Empfehlung:**
- Reihenfolge klären: Für Branches mit konfiguriertem Upstream sollte der Upstream (oder ein explizit aufgezeichneter Base) Vorrang vor dem Projektdefault haben; `origin/<default>` nur als letzter Fallback für Branches ohne Upstream.
- Dokumentation/README und Tests für Release-Branches mit abweichendem Upstream ergänzen.

### F-04-06 – Operationserkennung erfasst nicht alle laufenden Git-Zustände

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace/git/operation.ex:22-49`, `lib/gitspace/cli/rebase.ex:330-380`, `lib/gitspace/git/rebase.ex:269-278`

`Operation.read/1` erkennt nur `rebase-merge`, `rebase-apply`, `MERGE_HEAD`, `CHERRY_PICK_HEAD` und `REVERT_HEAD`. Nicht abgedeckt sind u. a.:

- `sequencer`-Zustände (mehrteilige Cherry-pick-/Revert-Sequenzen ohne aktuell gesetzten `CHERRY_PICK_HEAD` zwischen den Schritten),
- `BISECT_LOG`/Bisect,
- `git am` wird über `rebase-apply` als „rebase in progress" beschrieben (irreführend),
- `AUTO_MERGE`/`REBASE_HEAD` sind für die Erkennung selbst nicht nötig, können aber bei Diagnosen fehlen.

**Auswirkung:** `status`/`ls` melden in solchen Zuständen keinen Vorgang; `rebase` könnte starten, obwohl ein anderer Sequencer-Zustand aktiv ist, oder `--abort`/`--continue` trifft eine falsche Operation.

**Empfehlung:**
- Erkennung um Sequencer-/Bisect-Zustände erweitern (inkl. eigener Beschreibung und passender Recovery-Hinweise) und `git am` unterscheiden.
- Tests mit `git am`, sequenziertem Cherry-pick und Bisect (mindestens über Zustandsdateien/Git-Fixtures).

### F-04-07 – Remote-Namen mit `/` und option-artige Remotes in Push/Fetch

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace/git/publish.ex:68-131,133-157`, `lib/gitspace/git/mirror.ex:108-125`

`Publish.select_remote/3` akzeptiert nur Remotes aus `git remote`, aber `upstream_remote/1` trennt den Upstream-String am **ersten** `/`. Ein Remote-Name mit `/` (Git erlaubt solche Namen) wird dadurch falsch abgeschnitten; die Funktion fällt dann möglicherweise auf `prefer_remote/1` zurück und pusht auf `origin` statt auf den konfigurierten Remote. Zudem wird der Remote-Name bei `git push` ohne `--` als Argument übergeben; bei ungewöhnlichen Remote-Namen (beginnend mit `-`) ist die Option-/Argumentgrenze nicht abgesichert.

**Empfehlung:**
- Upstream-Refs über `git config branch.<name>.remote` und `branch.<name>.merge` ermitteln, statt den String zu splitten.
- Bei Git-Aufrufen mit Remote-/Ref-Namen `--` verwenden, wo Git es unterstützt, und Remote-Namen gegen erlaubte Zeichen validieren.
- Test mit Remote-Namen mit `/` und mit explizitem `--remote`.

### F-04-08 – `Layout.valid_ref?/1` und `valid_branch?/1` sind nicht deckungsgleich mit Git-Regeln für Sonderzeichen

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/layout.ex:219-263`

`valid_ref?/1` ist bewusst breiter (Tags/SHAs), blockiert aber z. B. `//` nicht vollständig? (doch, `not String.contains?(ref, "//")` ist vorhanden), erlaubt aber `HEAD`/`@`-artige Revisionen und prüft nicht alle Unicode-/Control-/Lockfile-Regeln, die Git für Ref-Komponenten anwendet. `valid_topic?/1` erlaubt Punkte am Segmentrand (`.foo`, `foo.`), die in abgeleiteten Branch-Templates je nach Template problematisch sind. Die eigentliche Ablehnung passiert dadurch erst beim Git-Aufruf; Fehlermeldungen werden je nach Codepfad unterschiedlich (`usage` vs. `conflict`/Git-Fehler) formuliert.

**Empfehlung:**
- Eine zentrale `Git.validate_branch!/2`-Funktion einführen, die `git check-ref-format --branch` nutzt bzw. die Regeln vollständig spiegelt und in der Planungsphase vor jeder Dateisystemänderung aufgerufen wird.
- Property-Tests mit generierten Branch-/Topic-Namen gegen `git check-ref-format`.

## Positiv aufgefallen

- Git wird durchgängig mit Argumentlisten ohne Shell aufgerufen (`lib/gitspace/git.ex:48-128`), und `Layout.valid_ref?/1` blockiert führende `-` sowie viele rev-parse-Metazeichen.
- Status- und Änderungsdaten werden mit `--porcelain=v2 -z` geparst (`lib/gitspace/git/status.ex`, `lib/gitspace/git/changes.ex`), was Leerzeichen/Sonderzeichen in Pfaden weitgehend robust macht.
- Push nutzt einen expliziten Refspec `HEAD:refs/heads/<branch>` und setzt Upstreams bewusst, statt sich auf `push.default` zu verlassen (`lib/gitspace/git/publish.ex:133-141`).
- Rebase setzt nicht-interaktive Editoren explizit und trennt Konflikt- von Fehlerfällen (`lib/gitspace/git/rebase.ex:15,194-230`).

## Offene Fragen

- Soll eine fehlende/veraltete Rebase-Basis automatisch aus dem Remote-Tracking-Ref neu aufgelöst werden, oder soll der Nutzer sie explizit mit `gitspace base` setzen müssen?
- Sollen Remote-Namen mit `/` überhaupt unterstützt oder bei `repo add`/`set-url` abgelehnt werden?
- Wie soll mit Repository-Dateinamen umgegangen werden, die mit `-` beginnen (Archivierung, Statusausgaben, JSON-Pfade)?

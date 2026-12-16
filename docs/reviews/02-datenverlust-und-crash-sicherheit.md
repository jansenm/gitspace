# Review 02 – Datenverlust & Crash-Sicherheit

**Stand:** 2026-12-16  
**Scope:** Atomarität von Marker-, Index- und Dateisystemänderungen, Teardown, Rebase-Rollback, Repo-/Bundle-Import, Archivierung, Keep-Refs, Wiederherstellung nach Prozessabbruch.  
**Methode:** Statische Analyse der Schreibpfade und Recovery-Pfade. Keine Fault-Injection-Läufe in dieser Runde.

## Zusammenfassung

Die Sicherheitsphilosophie ist grundsätzlich gut: riskante Worktrees werden vor dem Entfernen unter `<data>/trash` archiviert, Branches nur bei nachweisbarer Erreichbarkeit gelöscht, lokale Repos vor `repo rm` gebundelt, und der Index ist als disposabel gedacht. Die größte Schwachstelle ist die **fehlende Atomarität an mehreren Stellen**: Workspace-Marker werden nicht atomar geschrieben, Teardown löscht den Marker vor dem DB-Update und ignoriert Fehler, und das Rebase-Journal verschluckt Schreibfehler. Ein Absturz oder volles Dateisystem kann dadurch Zustände hinterlassen, die nicht sauber als Erfolg oder Fehler erkennbar sind.

## Befunde

### F-02-01 – Workspace-Marker werden nicht atomar geschrieben

**Schwere:** Hoch  
**Orte:** `lib/gitspace/marker.ex:16-27`, `lib/gitspace/create.ex:1990-2003`, `lib/gitspace/workspaces.ex:350-445`, `lib/gitspace/teardown.ex:760-790`

`Marker.write!/2` schreibt direkt mit `File.write!(path, ...)`. Ein Absturz, Stromausfall, volles Dateisystem oder abgebrochener Schreibvorgang kann `.gitspace.json` leer oder halb geschrieben hinterlassen. Da der Marker die autoritative Recovery-Quelle ist, kann ein korrupter Marker den Workspace unlesbar machen; nachfolgende `Create`-/`Teardown`-Operationen behandeln ihn als invalid/conflict und blockieren ggf. die Wiederherstellung.

**Empfehlung:**
- Atomar schreiben: temporäre Datei im selben Verzeichnis, `File.write` + `File.sync`, `File.rename`, optional Verzeichnis-Flush; vorherige Marker-Version als `.gitspace.json.bak` behalten.
- Schreibfehler klar als Fehler propagieren (nicht nur `rescue` in einzelnen Aufrufern); Recovery sollte eine `.bak` oder das letzte valide Marker-JSON akzeptieren.
- Fault-Injection-Test: Schreibvorgang nach N Bytes abbrechen, danach `doctor reindex`/`workspace ls` prüfen.

### F-02-02 – Teardown löscht den Marker vor dem DB-Update und ignoriert Fehler

**Schwere:** Hoch  
**Orte:** `lib/gitspace/teardown.ex:750-790`

`tombstone_workspace/7` beginnt mit:

```elixir
_ = File.rm(Path.join(dir, Marker.marker_filename()))
```

Der Rückgabewert wird verworfen. Erst danach wird die Workspace-Zeile per `Repo.update` auf `torn_down` gesetzt, dann werden Workspace-Dateien entfernt und Verzeichnisse geprüft. Zwei Fehlerszenarien:

1. **Marker-Löschen schlägt fehl** (z. B. Rechte, I/O-Fehler): Die Workspace-Zeile wird trotzdem `torn_down`, die Dateien werden entfernt, aber der Marker bleibt liegen. Ein späterer `doctor reindex` kann den vermeintlich entfernten Workspace aus dem Marker wieder anlegen.
2. **Abbruch zwischen `File.rm` und `Repo.update`:** Der aktive Workspace verliert seinen Marker, bleibt aber in der DB aktiv. Metadaten (Labels, Description, Snooze) sind im Marker nicht mehr vorhanden; eine Wiederherstellung ist nur über DB/Backups möglich.

**Empfehlung:**
- Entweder Marker zuerst atomar als „tombstoned“ markieren (oder in Trash verschieben) und erst danach DB-Status ändern, mit idempotentem Recovery; oder DB-Transaction + Marker-Operation mit klarer Reihenfolge und Fehlerbehandlung.
- `File.rm`-Fehler nicht ignorieren; bei Fehler darf der Workspace nicht als erfolgreich entfernt gemeldet werden.
- Test: Marker unlöschbar machen (Rechte) und `workspace rm --yes` prüfen; Crash-Simulation zwischen Marker-Entfernung und DB-Update.

### F-02-03 – Teardown-Entfernung ist über mehrere Schritte nicht atomar

**Schwere:** Mittel/Hoch  
**Orte:** `lib/gitspace/teardown.ex:530-605,682-698,750-800`

Pro Member werden nacheinander Worktree-Verzeichnis entfernt, DB-Membership gelöscht, Checkout ggf. gelöscht und danach der Branch gelöscht. Ein Abbruch dazwischen führt zu:

- Worktree weg, DB-Membership noch da → `doctor reindex` markiert Checkout als missing, Workspace enthält weiterhin ein Geist-Mitglied; Marker wird erst am Ende neu geschrieben.
- Worktree und Membership weg, Branch aber noch da → Branch bleibt erhalten (kein Datenverlust), aber der Benutzer sieht kein „deleted“-Ergebnis; bei `--delete-branch` ist der Zustand unklar.
- Bei mehreren Mitgliedern kann ein Fehler beim Branch-Löschen nach bereits entferntem Worktree einen `:partial`-Status erzeugen, obwohl das Workspace-Tombstone ggf. bereits geschrieben wurde (`finalize/7` wertet `failures` erst danach aus).

**Empfehlung:**
- Schritte als idempotente Recovery-Operationen modellieren: Marker zunächst auf den Zielzustand (z. B. `pending_removal` mit Member-Liste) schreiben, dann physische Schritte ausführen, dann finalisieren; Wiederanlauf kann jeden Zwischenzustand fortsetzen.
- Klar definieren, ob Branch-Löschfehler ein Workspace-Tombstone verhindern oder als Warnung mit erhaltenem Branch gemeldet werden.
- Tests für Abbruch nach jedem Schritt (Worktree entfernt, Membership entfernt, Branch-Löschen fehlgeschlagen).

### F-02-04 – Rebase-Journal verschluckt Schreibfehler und ist nicht crash-sicher

**Schwere:** Hoch  
**Orte:** `lib/gitspace/rebase_journal.ex:26-55,57-72`, `lib/gitspace/cli/rebase.ex:26,700-745`

`RebaseJournal.save/2` gibt bei jedem Schreib-/Rename-Fehler `:ok` zurück (`else _ -> ... :ok`, `rescue _ -> :ok`). Der Aufrufer `write_journal/3` schreibt das Journal erst **nach** Abschluss aller Rebase-Ergebnisse. Folgen:

- Ist `<data>` schreibgeschützt oder voll, wird der Nutzer nicht gewarnt; `gitspace rebase --abort --yes` kann später nicht rollbacken, obwohl die vorherige Ausgabe einen Rollback-Pfad suggeriert.
- Crash während des Rebase-Batches vor `write_journal/3`: bereits erfolgreich abgeschlossene Rebase-Schritte sind nicht im Journal; `--abort` kann sie nicht zurückrollen.
- `RebaseJournal.record/3` macht Read-Modify-Write auf `rebase.json` ohne Lock/Transaktion; parallele `rebase --continue`-Aufrufe können Einträge verlieren.
- `load/1` prüft weder Schema-Version noch Struktur der Einträge; beschädigte Einträge können später zu Fehlinterpretationen führen.

**Empfehlung:**
- Schreibfehler als Fehler propagieren; Journal vor Beginn jedes Rebase-Schritts (Write-Ahead) mit `old_head`/`new_head`/Status schreiben und nach Erfolg aktualisieren; `--abort` tolerant gegen abgebrochene Einträge machen.
- Atomar mit Temp-Datei + `fsync` + Rename; Locking (z. B. Datei-Lock) für parallele Prozesse; Schema-Version und Validierung beim Laden.
- Test: `rebase.json` nicht schreibbar, Simulation eines Absturzes zwischen zwei Worktrees, zwei parallele `--continue`.

### F-02-05 – `repo rm` löscht DB-Eintrag und Mirror in nicht-atomarer Reihenfolge

**Schwere:** Mittel  
**Orte:** `lib/gitspace/repos.ex:908-1000`

`Repos.remove/3` schreibt für lokale Repos zuerst ein Bundle, löscht dann den DB-Eintrag (`Repo.delete(repo)`), entfernt danach den Mirror mit `File.rm_rf!(bare)` und ruft `sync_index` auf. Bei einem Abbruch zwischen DB-Delete und `rm_rf` bleibt ein Mirror auf der Platte zurück. Da Mirrors aus `<data>/repos/*.git` wiederentdeckt werden können, kann `doctor reindex` einen vermeintlich entfernten Store wieder sichtbar machen; bei entfernten Remote-Repos ist die Quelle wieder fetchbar, bei lokalen Repos bleibt das Bundle im Trash (gut), aber der Spiegel ist wieder da und verweist ggf. auf fehlende Identität.

**Empfehlung:**
- Mirror zuerst in einen Trash-/Quarantäne-Pfad verschieben (atomarer Rename), dann DB-Eintrag löschen, dann endgültig aufräumen; oder DB-Löschung als letzten Schritt nach erfolgreichem Entfernen/Umbenennen.
- `File.rm_rf!`-Fehler behandeln und als partiellen Fehler melden; Recovery-Test mit abgebrochenem `repo rm`.

### F-02-06 – Workspace-Erstellung: Crash zwischen Worktrees und Marker hinterlässt verwaiste Worktrees

**Schwere:** Mittel  
**Orte:** `lib/gitspace/create.ex:1663-1710,1990-2003`

Die Erstellung legt zuerst Worktrees an und schreibt den Marker erst danach (`write_workspace/6`). Das ist für partielle Fehler bewusst ensure-only und ein erneuter Lauf ergänzt fehlende Member. Ein harter Prozessabbruch **vor** dem Marker-Schreiben hinterlässt jedoch Worktrees, die weder im Index noch im Marker stehen. `doctor reindex` findet Worktrees über die Mirrors, aber ohne Marker keinen Workspace; ein erneutes `co`/`workspace new` muss entscheiden, ob es die vorhandenen Verzeichnisse als Konflikt behandelt oder adoptiert. Der Code hat dafür Pfadkonflikt-/Worktree-Prüfungen, aber die Wiederanlauf-Semantik nach Crash ist nicht symmetrisch zu Teardown.

**Empfehlung:**
- Intention vor physischer Aktion persistieren (z. B. temporärer Marker/Journal mit geplanten Membern), oder beim Start/`co` vorhandene valid Worktrees im Zielverzeichnis erkennen und idempotent adoptieren.
- Expliziter Test: Worktrees anlegen, Marker-Schreiben abbrechen, dann `workspace new` erneut ausführen und `doctor`/`reindex` prüfen.

### F-02-07 – Verwaiste Keep-Refs bei gleicher Sekunde möglich

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace/safety.ex:43-46`, `lib/gitspace/teardown.ex:610-630`

Keep-Ref-Namen enthalten `System.system_time(:second)`:

- `Safety.keep!`: `refs/gitspace/keep/<id>/<seconds>`
- `anchor_branch`: `refs/gitspace/keep/branch/<repo>/<branch>/<seconds>`

Zwei sichernde Operationen mit gleicher ID bzw. gleichem Repo/Branch innerhalb derselben Sekunde (z. B. Skripte, parallele Prozesse, Retry) erzeugen denselben Ref-Namen. `git update-ref` überschreibt dann den früheren Anker; der zuvor gesicherte Commit ist nicht mehr als eigener Keep-Ref erhalten (er kann noch über Reflog/Objekte existieren, aber die beabsichtigte Sicherung ist weg).

**Empfehlung:**
- Eindeutige Suffixe (UUID, Mikrosekunden + Zähler, Content-Hash) verwenden; bei Kollision neuen Namen versuchen.
- Test: zwei `keep!`-Aufrufe innerhalb derselben Sekunde erzeugen zwei unterschiedliche Refs.

### F-02-08 – Workspace-Dateien werden beim Teardown ohne Archiv entfernt

**Schwere:** Niedrig/Mittel (dokumentiertes Verhalten, aber Datenverlust-Risiko)  
**Orte:** `lib/gitspace/prune.ex:22-45`, `lib/gitspace/teardown.ex:758-769`

`Prune.remove_workspace_files/1` löscht `.env`, `.env.local`, `.envrc`, `.envrc.local` ohne sie vorher unter `trash` zu sichern. `.env.local` enthält typischerweise lokale Secrets/Overrides, die nicht in Git versioniert sind. Selbst mit `workspace rm --force` werden Member-Worktrees archiviert, die Workspace-Dateien aber nicht.

**Empfehlung:**
- Workspace-Dateien vor dem Löschen in den Trash-Ordner der Workspace-Entfernung kopieren/verschieben; mindestens bei vorhandenen `.env.local`/`.envrc.local` eine Warnung ausgeben.
- Test: `.env.local` bleibt nach `workspace rm --force` im Trash erhalten bzw. wird gemeldet.

### F-02-09 – `config import` kann Repos ohne Rollback anlegen, wenn Projekte scheitern

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/bundle.ex:460-500`

`execute/3` legt zuerst Repositories an (`create_repos/3`) und danach Projekte (`create_projects/3`). Scheitert die Projektanlage (z. B. ungültiger Name, Pfadkonflikt, Schreibfehler bei `.env`), bleiben die neu angelegten Repositories bestehen; der Fehler wird als `{:error, ...}` (nicht als `:partial` mit Zusammenfassung) gemeldet. Ein erneuter Import ist wegen Idempotenz meist möglich, aber der Zwischenzustand ist für Automatisierung schwer unterscheidbar.

**Empfehlung:**
- Zusammenfassung der bereits angelegten Repos im Fehler mitliefern (`details.created_repos` ist teilweise vorhanden, aber nicht bei Projektfehlern) oder Transaktions-/Rollback-Strategie für neu erzeugte Repos definieren.
- Test: Bundle mit gültigem Repo und ungültigem Projektnamen; Verhalten und Wiederholbarkeit prüfen.

### F-02-10 – Metadaten-Updates: Marker zuerst, DB danach ohne Recovery-Hinweis

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/workspaces.ex:208-285,407-450`

`edit`, `label`, `snooze`, `unsnooze` schreiben zuerst den Marker und aktualisieren danach die SQLite-Daten. Das ist konsistent mit „Marker ist autoritativ“, aber bei einem DB-Fehler nach erfolgreichem Marker-Schreiben wird ein Fehler gemeldet, obwohl der Marker bereits geändert ist; der Hinweis im Fehlerfall suggeriert teils „nothing was changed“ (beim Marker-Schreiben) und die DB bleibt bis zum nächsten Reindex veraltet. Ein `doctor reindex` oder ein klarer Hinweis „Marker geändert, Index muss synchronisiert werden“ wäre hilfreich.

**Empfehlung:**
- Bei DB-Fehler nach Marker-Schreiben eine spezifische Fehlermeldung mit Hinweis auf `gitspace doctor reindex` liefern; optional Marker-Write und DB-Update in einer Recovery-fähigen Reihenfolge mit Journal.
- Test mit DB-Update-Fehler (z. B. geschlossene DB) nach Marker-Schreiben.

## Positiv aufgefallen

- Riskante Member werden vor `workspace rm --force` mit Keep-Ref, `tracked.patch`, `untracked.tar.gz` und `info.json` archiviert (`lib/gitspace/teardown.ex:400-490`).
- Borrowed Links werden vor dem Entfernen gegen ihr erwartetes Ziel geprüft und nicht blind gelöscht (`lib/gitspace/teardown.ex:644-680`).
- Branch-Löschung prüft Default-Branch, andere Worktrees und Erreichbarkeit; `--force` anchort vorher (`lib/gitspace/teardown.ex:310-395,556-635`).
- `Config`, `Projects` und `Trust` schreiben über temporäre Datei + Rename; `Trust` setzt zusätzlich `0600`.
- Lokale Repos werden vor `repo rm` als `git bundle --all` gesichert (`lib/gitspace/repos.ex:972-995`).

## Offene Fragen

- Soll ein Workspace-Marker nach erfolgreichem Write nochmals gelesen/validiert werden, bevor der Index aktualisiert wird?
- Gibt es eine Aufbewahrungsfrist/Automatik für `<data>/trash`, oder wächst das Verzeichnis unbegrenzt?
- Wie soll `workspace rm --force` mit schreibgeschützten Worktrees/Markern umgehen (Fehler vs. Quarantäne)?

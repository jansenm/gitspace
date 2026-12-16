# Review 08 – Tests & Qualitätssicherung

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Testabdeckung, Fixturen/Isolation, Property-Tests, Fehler-/Crash-/Concurrency-/PTY-/Security-/JSON-Tests, Completion-Tests, Performance-/Regressionsmessungen, CI-Konfiguration.  
**Methode:** Bestandsaufnahme der 41 Testdateien (~9.000 Zeilen, 438 Checks) und Abgleich mit den in den Reviews 01–07 identifizierten Risikobereichen.

## Zusammenfassung

Die Testsuite ist für ein CLI-Werkzeug dieser Größe überdurchschnittlich umfangreich: Sie arbeitet mit **echten Git-Repositories** in Temp-Verzeichnissen (keine Mocks), deckt viele CLI-Pfade inklusive JSON/Exit-Codes ab und enthält Property-Tests für Layout-Regeln. Die größten Lücken liegen genau dort, wo die vorangegangenen Reviews die höchsten Risiken sehen: **Crash-/Fault-Injection**, **echte Parallelität**, **PTY-Interaktion**, **Security-Randfälle (Symlinks, `tar`, Git-Env)**, **Shell-Completion-Integration** und **JSON-Vertrags-/Performance-Regressionstests**.

## Befunde

### F-08-01 – Keine Crash-/Fault-Injection-Tests für atomare Schreibpfade

**Schwere:** Hoch/Mittel  
**Orte:** `test/` gesamt; kritische Pfade u. a. `lib/gitspace/marker.ex`, `lib/gitspace/teardown.ex`, `lib/gitspace/rebase_journal.ex`, `lib/gitspace/workspaces.ex`, `lib/gitspace/index.ex`

Die Tests prüfen normale Abläufe und fachliche Fehler (Konflikte, Refusals), aber nicht:

- Schreibfehler/abgebrochene Writes bei Workspace-Markern (halb geschriebenes/leeres JSON),
- Fehler beim Marker-Löschen/DB-Update im Teardown,
- Schreibfehler/Read-Modify-Write-Verluste im Rebase-Journal,
- fehlende Schreibrechte / volles Dateisystem bei Config/Projects/Trust/Marker,
- Prozessabbruch zwischen Worktree-Anlage und Marker-Schreiben bzw. zwischen den Teardown-Schritten.

**Auswirkung:** Die in Review 02 beschriebenen Inkonsistenzen bleiben unentdeckt; Regressionen in Recovery-Pfaden fallen erst beim Nutzer auf.

**Empfehlung:**
- Dateisystem-/Prozess-Fehler über eine kleine testbare Abstraktion (oder temporäre Verzeichnisse mit `chmod`, `File`-Wrapper) injizieren; Tests für „Fehler nach Schritt X“ mit anschließendem `doctor reindex`/Wiederanlauf.
- Property-/State-Machine-Tests für Create/Teardown: zufällige Fehlerpunkte, Invariante = Marker/DB/Dateisystem bleiben konsistent oder klar als recoverbar markiert.

### F-08-02 – Keine echten Nebenläufigkeits-/Lock-Tests

**Schwere:** Mittel/Hoch  
**Orte:** `test/support/index_case.ex`, `test/gitspace/cli_test.exs` und 23 weitere `async: false`-Dateien; keine Tests mit mehreren OS-Prozessen

`Gitspace.IndexCase` stoppt/startet das global benannte Ecto-Repo pro Test und setzt globale Env-Variablen; alle CLI-Integrationstests laufen `async: false` und sequenziell im selben BEAM. Es gibt keine Tests, die zwei echte `gitspace`-Prozesse parallel starten oder Lock-/Retry-Verhalten prüfen. Auch SQLite-`busy_timeout`-Fehler, Completion-Stamp-Races und parallele Marker-/Trust-Updates sind ungetestet.

**Empfehlung:**
- Einige wenige End-to-End-Tests als separate OS-Prozesse (z. B. `mix run -e ...` oder gebautes Binary/Port) für `co`+`co`, `label`+`label`, `allow`+`revoke`, `reindex`+`ls`.
- Lock-/Retry-Tests mit künstlich gehaltener DB-/Datei-Sperre; Completion-Cache-Race-Test (mehrere gleichzeitige `__complete`/Mutationen).

### F-08-03 – PTY-/Interaktionstests nur als Unit-Test des Prompt-Moduls

**Schwere:** Mittel  
**Orte:** `test/gitspace/cli/prompt_test.exs`, `lib/gitspace/cli/output.ex:110-137`, `lib/gitspace/cli/prompt.ex`, `README.md` (Known limits)

`PromptTest` prüft die Entscheidungslogik über `CaptureIO` mit Eingabe-Strings. Es fehlt die Ende-zu-Ende-Prüfung mit echtem Terminal/PTY:

- TTY-Erkennung über `/proc/self/fd/0` bzw. `/proc/self/fd/1` (Prompts vs. Farbe),
- Bestätigungsdialoge (`Helpers.require_confirmation`) bei `workspace rm`, `repo rm`, `config import`, `hooks/tasks allow`,
- interaktive Shell über `script(1)` und Job-Control,
- `GITSPACE_NO_PROMPT=1` in Kombination mit TTY,
- `workspace edit`/`env edit`-Editor-Aufruf mit Terminal.

Die README nennt selbst, dass eine vollständige automatisierte PTY-Suite fehlt.

**Empfehlung:**
- PTY-Testhelfer (z. B. `script`, `expect` oder Python-`pty` über Port) für die wichtigsten Dialoge; mindestens Smoke-Tests für occupied-branch-Dialog, Ja/Nein-Bestätigung, Shell-Job-Control und `NO_PROMPT`.
- Tests deterministisch mit Timeouts und ohne Abhängigkeit von Host-Terminalgrößen gestalten.

### F-08-04 – Completion-Tests prüfen nur Strings und `__complete`, nicht die Shell-Integration

**Schwere:** Mittel  
**Orte:** `test/gitspace/cli/completion_test.exs`

Die Tests prüfen, dass die generierten Skripte bestimmte Marker enthalten (`complete -o nospace`, `#compdef`, `complete -c`), und rufen `__complete` direkt auf (inkl. Cache-/Korruptions-/Invalidierungstests). Es fehlt:

- tatsächliches Sourcen/Registrieren in `bash`, `zsh` und `fish` (Syntaxfehler, falsche Optionen, zsh-`compdef`-Nutzung),
- Verhalten bei Pfaden mit Leerzeichen/Sonderzeichen,
- parallele Cache-/Stamp-Zugriffe,
- Konsistenz zwischen `Spec`-Flags und tatsächlich vorgeschlagenen Flags für alle Befehle (z. B. `--no-*`).

**Empfehlung:**
- CI-Schritt mit den verfügbaren Shells: Skript in `bash -n`/`zsh -n`/`fish -n` prüfen und Completion-Aufrufe mit simulierten `COMP_WORDS`/`words`-Arrays testen.
- Ein generierter Vollständigkeitstest, der für jeden Befehl/Subcommand die Spec-Flags mit den `__complete`-Ergebnissen vergleicht.

### F-08-05 – JSON-Vertragstests sind punktuell, keine Golden-/Schema-Tests

**Schwere:** Mittel  
**Orte:** verteilte `cli/*_test.exs` (`assert Jason.decode!(...)["data"][...]`), `test/gitspace/cli/config_bundle_test.exs`, `test/gitspace/cli_test.exs`

Viele Befehle werden mit `--json` getestet, aber in der Regel nur auf einzelne Felder. Es fehlen:

- vollständige Golden- oder Schema-Tests pro Befehl (inkl. leerer Listen, Fehlerfälle, `--dry-run`, partielle Ergebnisse),
- Tests für die in Review 05 identifizierte Lücke, dass `{:partial, data, ...}` im JSON-Modus `data` verliert,
- ein Test, der alle sichtbaren Befehle mit `--json` aufruft und das Verhalten (`ok:true/false`, Verbote wie `shell`/`config export`) festhält,
- ein Test, der die dokumentierten Exit-Codes je Fehlercode prüft (inkl. Einzel- vs. Mehrfachfehler bei `rebase`/`exec`/`run`).

**Empfehlung:**
- JSON-Golden-Tests mit normalisierten volatilen Feldern (Zeitstempel, Pfade/Temp-Roots) oder JSON-Schema-Validierung; pro Befehl mindestens Erfolg, Fehler, leer, partial.
- Exit-Code-Tabelle als parametrisierter Test gegen `Error`-Konstruktion und repräsentative CLI-Fehler.

### F-08-06 – Security-Randfälle sind nicht als Tests abgedeckt

**Schwere:** Mittel/Hoch  
**Orte:** `test/gitspace/hooks_test.exs`, `test/gitspace/cli/tasks_test.exs`, `test/gitspace/env_test.exs`, `test/gitspace/projects_test.exs` (bzw. `cli/project_test.exs`), `test/gitspace/safety_test.exs`

Es fehlen gezielte Tests für die in Review 01/04 gefundenen Risiken:

- Symlinks als Hooks/Task-Skript/Elternverzeichnis von `--at`,
- untracked Dateinamen, die mit `-` beginnen, beim `tar`-Archivieren,
- `.env`-Interpolation von Prozessvariablen (`${AWS_SECRET}`) und `env --values`,
- Git-Env-Bereinigung (`GIT_CONFIG_PARAMETERS` etc.),
- URL-Validierung (führendes `-`, `ext::`, `file://`) und Bundle-Import mit solchen URLs,
- Trust-Hash-Änderung zwischen Prüfung und Ausführung (TOCTOU) sowie Änderung der Dateimodi/Symlinkziele.

**Empfehlung:**
- Jeden Sicherheitsbefund zuerst mit einem fehlschlagenden Test festhalten (Regressionstests), danach fixen; Tests mit klarer Dokumentation der erwarteten Ablehnung/Warnung.

### F-08-07 – Git-Edge-Cases nur teilweise abgedeckt

**Schwere:** Mittel  
**Orte:** `test/gitspace/git/` (`refs_test.exs`, `history_test.exs`, `operation_test.exs`, `publish_test.exs`, `rebase_test.exs`), `test/gitspace/layout_test.exs`

Vorhanden sind gute Tests für Publish/Force-with-Lease, Rebase-Konflikte/Autostash, Worktree-Parsing, Status/Changes-Basis. Lücken:

- `Layout.valid_branch?/1` wird nur gegen sich selbst/getestete Beispiele geprüft, nicht gegen `git check-ref-format --branch` (dadurch bleiben Fälle wie `foo//bar`, `foo.lock/bar`, `HEAD` unentdeckt).
- Lokale Branches mit `origin/`-Präfix, Remote-Namen mit `/`, `--remote`-Sonderfälle.
- Laufende Sequencer-/`git am`-/Bisect-Zustände in `Operation.read/1`.
- Dateinamen mit führendem `-`, Leerzeichen, Zeilenumbrüchen, Unicode in Status/Changes/Archivierung.
- Der Test `ignores a recorded base that no longer resolves` in `git/rebase_test.exs` dokumentiert den aktuellen Fallback auf den Upstream – hier sollte bewusst entschieden werden, ob das gewünschte Semantik ist (siehe Review 04 F-04-02) und die Doku entsprechend angepasst werden.

**Empfehlung:**
- Property-Test: generierte Branch-Namen akzeptiert von `Layout.valid_branch?` müssen von `git check-ref-format --branch` akzeptiert werden (oder umgekehrt als bewusste Teilmenge dokumentiert).
- Gezielte Fixture-Tests für die genannten Sonderfälle.

### F-08-08 – Performance-/Regressionsmessungen sind nicht automatisiert

**Schwere:** Niedrig/Mittel  
**Orte:** `bench/bench.exs`, `Makefile` (`bench` Target), `README.md` (Benchmark-Tabelle)

`bench/bench.exs` misst nur Low-Level-Operationen (`Mirror.init!`, `Worktree.add`, `Worktree.list`, `Status.read`) und ist ein manuelles Skript. Es gibt keine automatisierten Schwellwerte/Regressionstests für die CLI selbst (`ls`, Inbox, `status --refresh`, `co`, `doctor`, Completion-Cache) und keine Tests mit großen Checkout-/Workspace-Zahlen (>20, >100). Die vollständige Testsuite dauert ~120 s, was schnelle Rückmeldung erschwert.

**Empfehlung:**
- `bench` um End-to-End-CLI-Metriken mit synthetischen N-Workspaces erweitern und optional in CI mit großzügigen Schwellwerten/Alarmierung laufen lassen (nicht als harter Flake-Test).
- Test-Tags einführen (`:slow`, `:integration`) für schnelle lokale Läufe; `make test` bleibt vollständig, `make test-fast` optional.

### F-08-09 – Testisolation und globaler Zustand

**Schwere:** Niedrig  
**Orte:** `test/test_helper.exs:1-12`, `test/support/index_case.ex`, `test/gitspace/cli_test.exs` u. a.

Die meisten CLI-Tests sind `async: false`, weil `Gitspace.IndexCase` ein globales Ecto-Repo startet/stoppt und Tests globale Umgebungsvariablen (`GITSPACE_CONFIG`, `GITSPACE_DATA`, `GITSPACE_PROJECTS_ROOT`, `GIT_CONFIG_GLOBAL`, `GITSPACE_NO_PROMPT`) setzen. `CLI.run/2` schreibt `Application.put_env(:gitspace, :verbose, ...)` und Completion-Stamps; Fehler in einem Test können den globalen Zustand für Folgetests beeinflussen (z. B. stderr-Ausgaben durch verbose). Die Suite ist dadurch langsam und potenziell reihenfolgeabhängig.

**Empfehlung:**
- Globalen Zustand in Tests explizit zurücksetzen (`on_exit` für Application-Env/ENV/Stamp) oder stärker über explizite Kontexte/Instanzen isolieren.
- Langfristig Repo-Instanzen/Config injizierbar machen (siehe Review 06 F-06-05), um mehr Tests parallel (`async: true`) ausführen zu können.

## Positiv aufgefallen

- Umfangreiche Suite mit **echten Git-Repositories** in Temp-Verzeichnissen statt Mocks (`test/support/fixtures.ex`).
- 41 Testdateien, ~9.000 Zeilen, 438 Checks; klare Trennung von Unit- und CLI-Integrationstests.
- Property-Tests für Layout (`Layout.work_slug/1`, Branch-Ableitung, Pfad-Containment) mit `StreamData`.
- Gute Abdeckung von Rebase/Publish-Konflikt- und Force-Lease-Fällen sowie von Workspace-Removal-Risiken.
- Completion-Cache hat Tests für Snapshot, Korruption und Mutations-Invalidierung.
- `make ci` führt Formatprüfung, Compile mit `--warnings-as-errors`, Tests und Manpage-Lint aus.

## Offene Fragen

- Welche Qualitätsziele gelten (Mindest-Coverage, Muss-Tests für neue Befehle/Flags)?
- Sollen PTY-/Parallelitäts-/Fault-Tests Teil der Standard-CI oder eines separaten Nightly-Laufs werden?
- Wird die Testsuite in naher Zukunft auf >1.000 Tests wachsen? Dann lohnt sich eine Aufteilung in schnelle Unit-Tests und langsame Git-Integrationstests.

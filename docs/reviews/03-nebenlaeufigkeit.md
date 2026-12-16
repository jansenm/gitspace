# Review 03 – Nebenläufigkeit

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Gleichzeitige `gitspace`-Prozesse, SQLite-Zugriffe, Git-Mirror-/Worktree-Operationen, Konfigurations-, Trust- und Completion-Dateien, Marker-Read-Modify-Write.  
**Methode:** Statische Analyse der Schreibpfade und Synchronisationsmechanismen; keine Last-/Race-Tests in dieser Runde.

## Zusammenfassung

gitspace ist ein CLI-Tool ohne Daemon; mehrere Prozesse können jederzeit parallel auf dasselbe `<data>`-Verzeichnis, dieselben Mirrors und dieselben Workspaces zugreifen. SQLite mit WAL und `busy_timeout` deckt nur die Datenbank teilweise ab. Für Dateien, Marker, Worktrees und Mirror-Operationen gibt es **kein prozessübergreifendes Locking**. Zusätzlich kollidieren alle „atomaren“ Writer auf denselben `.tmp`-Dateinamen. Typische Folgen sind verlorene Metadaten-Updates, sporadische `database is locked`-Fehler, Git-Ref-/Worktree-Races und beschädigte Cache-Dateien.

## Befunde

### F-03-05 – SQLite-Konkurrenz und Migrationen ohne Retry/Lock

**Schwere:** Mittel  
**Orte:** `lib/gitspace/index.ex:35-48,140-168`

SQLite nutzt WAL und `busy_timeout=5000` (`lib/gitspace/index.ex:183-186`), Ecto-Pool ist pro Prozess auf 1 Verbindung begrenzt. Mehrere Prozesse können trotzdem:

- bei längeren Schreibvorgängen (z. B. `reindex`, Many-Insert-Workspaces) nach 5 s `SQLITE_BUSY`/`database is locked` erhalten; es gibt keinen Retry-Wrapper um Repo-Operationen.
- beim allerersten Start gleichzeitig `migrated?/0` prüfen und danach `Ecto.Migrator.run/4` starten; zwei Prozesse können parallel migrieren (SQLite-/Ecto-Fehler oder doppelte Schema-Änderungen).
- `Workspaces.recover_workspace/3` löscht Member/Labels und fügt sie danach ein, ohne umgebende DB-Transaktion (`lib/gitspace/workspaces.ex:456-545`); parallele Leser sehen kurzzeitig einen leeren Workspace, bei Fehler bleibt ein Zwischenzustand.

**Empfehlung:**
- Retry mit Backoff für `SQLITE_BUSY`/`SQLITE_LOCKED` an zentraler Stelle (oder `busy_timeout` erhöhen und Fehler in `Helpers.start_index` verständlich mappen).
- Migrationen unter einem Datei-/DB-Lock ausführen und Fehler „already migrated“ tolerieren.
- `recover_workspace` in eine `Repo.transaction` kapseln; auch `save_metadata`/`save_snooze` und Teardown-DB-Schritte transaktional bündeln.
- Test: zwei Prozesse starten gleichzeitig auf frischer DB; parallele `workspace label`- und `ls`-Aufrufe.

## Positiv aufgefallen

- SQLite nutzt WAL, `foreign_keys=ON` und einen `busy_timeout` von 5 s (`lib/gitspace/index.ex:183-186`).
- Git-Aufrufe verwenden für schreibende Operationen `locks: true` und für lesende standardmäßig `GIT_OPTIONAL_LOCKS=0`, sodass Lesebefehle keine unnötigen Index-Locks erzeugen (`lib/gitspace/git.ex:101-103`).
- Die Completion-Caches sind absichtlich so gebaut, dass ein Cache-Miss nur Performance kostet und keine fachliche Korruption verursacht.
- Viele Operationen sind ensure-only/idempotent ausgelegt, was parallele Wiederholungen entschärft, aber nicht ersetzt.

## Offene Fragen

- Soll es ein globales Lock pro `<data>`-Verzeichnis geben (einfach, aber serialisiert alle Mutationen) oder feinere Locks pro Projekt/Workspace/Mirror (mehr Parallelität, mehr Komplexität)?
- Wie sollen sich Read-only-Befehle (`ls`, `status`, `show`) bei laufendem Lock verhalten: warten, mit Hinweis scheitern oder Snapshot lesen?
- Wird gitspace jemals in einem langlebigen Prozess/einer Bibliothek mit mehreren gleichzeitigen Aufrufen im selben BEAM laufen? Dann braucht es zusätzlich In-Process-Synchronisation (heute ist der ETS-/Repo-Prozess pro OS-Prozess gedacht).

# Review 03 – Nebenläufigkeit

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Gleichzeitige `gitspace`-Prozesse, SQLite-Zugriffe, Git-Mirror-/Worktree-Operationen, Konfigurations-, Trust- und Completion-Dateien, Marker-Read-Modify-Write.  
**Methode:** Statische Analyse der Schreibpfade und Synchronisationsmechanismen; keine Last-/Race-Tests in dieser Runde.

## Zusammenfassung

gitspace ist ein CLI-Tool ohne Daemon; mehrere Prozesse können jederzeit parallel auf dasselbe `<data>`-Verzeichnis, dieselben Mirrors und dieselben Workspaces zugreifen. SQLite mit WAL und `busy_timeout` deckt nur die Datenbank teilweise ab. Für Dateien, Marker, Worktrees und Mirror-Operationen gibt es **kein prozessübergreifendes Locking**. Zusätzlich kollidieren alle „atomaren“ Writer auf denselben `.tmp`-Dateinamen. Typische Folgen sind verlorene Metadaten-Updates, sporadische `database is locked`-Fehler, Git-Ref-/Worktree-Races und beschädigte Cache-Dateien.

## Befunde

## Positiv aufgefallen

- SQLite nutzt WAL, `foreign_keys=ON` und einen `busy_timeout` von 5 s (`lib/gitspace/index.ex:183-186`).
- Git-Aufrufe verwenden für schreibende Operationen `locks: true` und für lesende standardmäßig `GIT_OPTIONAL_LOCKS=0`, sodass Lesebefehle keine unnötigen Index-Locks erzeugen (`lib/gitspace/git.ex:101-103`).
- Die Completion-Caches sind absichtlich so gebaut, dass ein Cache-Miss nur Performance kostet und keine fachliche Korruption verursacht.
- Viele Operationen sind ensure-only/idempotent ausgelegt, was parallele Wiederholungen entschärft, aber nicht ersetzt.

## Offene Fragen

- Soll es ein globales Lock pro `<data>`-Verzeichnis geben (einfach, aber serialisiert alle Mutationen) oder feinere Locks pro Projekt/Workspace/Mirror (mehr Parallelität, mehr Komplexität)?
- Wie sollen sich Read-only-Befehle (`ls`, `status`, `show`) bei laufendem Lock verhalten: warten, mit Hinweis scheitern oder Snapshot lesen?
- Wird gitspace jemals in einem langlebigen Prozess/einer Bibliothek mit mehreren gleichzeitigen Aufrufen im selben BEAM laufen? Dann braucht es zusätzlich In-Process-Synchronisation (heute ist der ETS-/Repo-Prozess pro OS-Prozess gedacht).

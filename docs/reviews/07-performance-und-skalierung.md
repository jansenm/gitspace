# Review 07 – Performance & Skalierung

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Laufzeit von `ls`/Inbox/`status`/`refresh`, Git-Subprozessanzahl, SQLite-Zugriffsmuster, Reindex/Fetch, Speicherverbrauch, Completion-Cache, CLI-Startzeit/Burrito.  
**Methode:** Statische Analyse der Schleifen/Queries und Abgleich mit den dokumentierten Benchmarks (`README.md`, `bench/bench.exs`). Keine neuen Lastprofile erhoben.

## Zusammenfassung

Die wichtigste Performance-Maßnahme ist bereits eingebaut: Der Status-Cache (TTL 1 h) vermeidet, dass `ls` und Inbox bei jedem Aufruf Git in allen Checkouts ausführen. **Sobald aber tatsächlich aktualisiert wird** (`--refresh`, `reindex`, `fetch`), sind die Operationen strikt sequenziell und erzeugen pro Checkout mehrere Git-Subprozesse (laut README ~240 ms/Checkout auf einem großen Repo). Bei vielen Workspaces/Checkouts wächst die Laufzeit linear mit hoher Konstante. Dazu kommen Voll-Loads und In-Memory-Filter im Read-Model sowie wiederholtes Parsen von `projects.toml`.

## Befunde

### F-07-04 – Reindex und `doctor` verursachen viele Einzeloperationen

**Schwere:** Mittel  
**Orte:** `lib/gitspace/index.ex:51-105`, `lib/gitspace/checkouts.ex:130-194`, `lib/gitspace/workspaces.ex:14-80`, `lib/gitspace/cli/doctor.ex:76-110`

`Index.reindex/2` lädt alle Repos, ruft pro Repo `Repos.sync` → `Checkouts.sync_repo` → `Worktree.list` + pro Worktree `import` (mit mehreren Git-Aufrufen und einzelnem DB-Upsert) und markiert danach fehlende Checkouts in einem `update_all`. Anschließend werden alle Marker gelesen/validiert und pro Workspace/Member einzeln in die DB geschrieben (`Workspaces.reimport`), plus `doctor`-Checks, die erneut Mirrors/Worktrees prüfen. Auf großen Installationen ist das langsam und erzeugt viele SQLite-Einzeltransaktionen (siehe Review 03).

**Empfehlung:**
- Reindex in Phasen mit Batch-Transaktionen (`insert_all`/`update_all` oder `Repo.transaction` pro Batch) und optionaler paralleler Git-Abfrage.
- Worktree-/Repo-Status aus vorhandenen Porcelain-Ausgaben wiederverwenden; Reindex standardmäßig ohne vollständige Status-Neuberechnung (Cache beibehalten) anbieten, ggf. `--refresh-status`.
- Fortschritt/ETA und `--jobs` für Reindex/Fetch; Benchmark mit N=100/1000 synthetischen Checkouts.

### F-07-07 – End-to-End-Startzeit und Completion-Cache

**Schwere:** Niedrig/Mittel  
**Orte:** `README.md` (Binary-Startzeiten, Completion-Cache), `lib/gitspace/cli/completion.ex:9-13,460-520,575-605`, `lib/gitspace/cli.ex:35-40`

Jeder CLI-Aufruf startet die BEAM (Burrito kalt ~1.58 s, warm `ls` ~0.60 s, warm `doctor` ~1.37 s laut README). Die Completion-Skripte mildern das durch Cache + `.stamp`, aber:

- jeder mutierende Befehl bumpt den Stamp und invalidiert damit alle Completion-Kontexte,
- ein Cache-Miss startet den vollen Befehl inklusive Config/Index,
- der Stamp/Cache-Write ist nicht race-sicher (siehe Review 03).

**Empfehlung:**
- Akzeptable Startzeit als Budget dokumentieren und im Benchmark/CI messen (End-to-End `hyperfine`-artig oder `:timer.tc` um `Gitspace.CLI.run/2`).
- Cache-Invalidierung ggf. granularer (z. B. nur von der Mutation betroffene Listen) oder Stamp-Writes robuster machen; Cold-Start-Anteile durch Lazy-Index/Config-Nutzung prüfen.

## Positiv aufgefallen

- Status-Cache mit TTL verhindert teure Git-Aufrufe bei normalen Listenaufrufen (`Checkouts.fresh?/2`, `config.status_max_age`).
- `exec` und `run` nutzen bereits `Task.async_stream` mit `max_concurrency` (`lib/gitspace/cli/exec.ex:65-79`, `lib/gitspace/tasks.ex:263-276`).
- Fortschritts-Callbacks sind vorhanden und im JSON-Modus abgeschaltet.
- `README.md` dokumentiert konkrete Messwerte und `bench/bench.exs` existiert als Ausgangspunkt.
- Completion-Ansatz mit Snapshot-Cache ist ein sinnvoller Kompromiss gegen die BEAM-Startkosten.

## Offene Fragen

- Welche Zielgrößen gelten als akzeptabel (z. B. 100 Checkouts `--refresh` < 5 s, Inbox < 1 s)?
- Soll Parallelität standardmäßig aktiv sein oder opt-in über `--jobs`/Config?
- Darf `reindex` statusdaten aus dem Cache übernehmen, oder soll er immer frische Git-Statuswerte liefern?

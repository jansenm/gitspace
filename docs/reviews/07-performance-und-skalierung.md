# Review 07 – Performance & Skalierung

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Laufzeit von `ls`/Inbox/`status`/`refresh`, Git-Subprozessanzahl, SQLite-Zugriffsmuster, Reindex/Fetch, Speicherverbrauch, Completion-Cache, CLI-Startzeit/Burrito.  
**Methode:** Statische Analyse der Schleifen/Queries und Abgleich mit den dokumentierten Benchmarks (`README.md`, `bench/bench.exs`). Keine neuen Lastprofile erhoben.

## Zusammenfassung

Die wichtigste Performance-Maßnahme ist bereits eingebaut: Der Status-Cache (TTL 1 h) vermeidet, dass `ls` und Inbox bei jedem Aufruf Git in allen Checkouts ausführen. **Sobald aber tatsächlich aktualisiert wird** (`--refresh`, `reindex`, `fetch`), sind die Operationen strikt sequenziell und erzeugen pro Checkout mehrere Git-Subprozesse (laut README ~240 ms/Checkout auf einem großen Repo). Bei vielen Workspaces/Checkouts wächst die Laufzeit linear mit hoher Konstante. Dazu kommen Voll-Loads und In-Memory-Filter im Read-Model sowie wiederholtes Parsen von `projects.toml`.

## Befunde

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

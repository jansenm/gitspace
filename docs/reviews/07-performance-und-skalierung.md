# Review 07 – Performance & Skalierung

**Stand:** 2026-12-16  
**Scope:** Laufzeit von `ls`/Inbox/`status`/`refresh`, Git-Subprozessanzahl, SQLite-Zugriffsmuster, Reindex/Fetch, Speicherverbrauch, Completion-Cache, CLI-Startzeit/Burrito.  
**Methode:** Statische Analyse der Schleifen/Queries und Abgleich mit den dokumentierten Benchmarks (`README.md`, `bench/bench.exs`). Keine neuen Lastprofile erhoben.

## Zusammenfassung

Die wichtigste Performance-Maßnahme ist bereits eingebaut: Der Status-Cache (TTL 1 h) vermeidet, dass `ls` und Inbox bei jedem Aufruf Git in allen Checkouts ausführen. **Sobald aber tatsächlich aktualisiert wird** (`--refresh`, `reindex`, `fetch`), sind die Operationen strikt sequenziell und erzeugen pro Checkout mehrere Git-Subprozesse (laut README ~240 ms/Checkout auf einem großen Repo). Bei vielen Workspaces/Checkouts wächst die Laufzeit linear mit hoher Konstante. Dazu kommen Voll-Loads und In-Memory-Filter im Read-Model sowie wiederholtes Parsen von `projects.toml`.

## Befunde

### F-07-01 – Status-Refresh, Fetch und Reindex sind rein sequenziell

**Schwere:** Hoch/Mittel  
**Orte:** `lib/gitspace/checkouts.ex:87-110`, `lib/gitspace/inventory.ex:418-435`, `lib/gitspace/repos.ex:813-845`, `lib/gitspace/index.ex:51-105`, `lib/gitspace/workspaces.ex:14-80`

- `Checkouts.refresh_many/3` und `Inventory.refresh_all/3` iterieren sequenziell über Checkouts und rufen pro Checkout `Checkouts.refresh/2` auf.
- `Repos.fetch_many/3` fetcht Repositories nacheinander.
- `Index.reindex/2` läuft sequenziell über Repos, pro Repo über `Worktrees`, pro Worktree über `Checkouts.import/4`.
- `exec`/`run` haben bereits `--jobs` mit `Task.async_stream`; für Status/Fetch/Reindex gibt es nichts Vergleichbares.

Laut README kostet `status` auf einem großen Repo ~240 ms pro Checkout; `gitspace --refresh` mit 100 Checkouts würde also >20 s sequenziell blockieren.

**Empfehlung:**
- Bounded Parallelität mit `Task.async_stream(max_concurrency: ...)` für unabhängige Git-Aufrufe einführen (Status lesen pro Checkout, Fetch pro Mirror, ggf. Reindex pro Repo); DB-Schreibvorgänge anschließend serialisiert/batched ausführen oder SQLite-Transaktionen pro Batch nutzen.
- Optionales `--jobs N` (Default z. B. `min(System.schedulers_online(), 8)`) oder Konfigurationswert; Fortschrittsausgabe stabil/geordnet halten.
- Tests mit mehreren Checkouts und Fehlern in einzelnen Workern (Partial-Ergebnisse, keine verlorenen Updates).

### F-07-02 – Pro Checkout werden viele Git-Subprozesse gestartet

**Schwere:** Mittel/Hoch  
**Orte:** `lib/gitspace/checkouts.ex:43-79,320-325`, `lib/gitspace/git/status.ex:14-18`, `lib/gitspace/git/refs.ex:262-305`, `lib/gitspace/git/history.ex:110-130,214-224`

`Checkouts.refresh/2` führt mindestens vier Git-Prozesse aus:

1. `rev-parse --show-toplevel` (`read_status/1`),
2. `status --porcelain=v2 --branch -z` (`Status.read/1`),
3. `rev-list --count ...` für `Refs.unpushed/3`,
4. `rev-list --count ...` für `History.branch_count/3`.

Bei abweichendem Base/Upstream können weitere `rev-parse --verify`/`config`-Aufrufe hinzukommen (`Refs.recorded_base`, `Refs.upstream_ref`, `rebase_base`). Jeder `Exile`-Prozessstart kostet merklich Zeit; bei 100 Checkouts sind das 400+ Prozesse pro `--refresh`.

**Empfehlung:**
- Git-Aufrufe pro Checkout bündeln, wo möglich: `rev-parse --show-toplevel` durch `git -C`/bekannten Pfad ersetzen (bei Worktrees ist der Pfad bereits normalisiert; nur bei externen Checkouts nötig), `branch_commits`/`unpushed` in einem `rev-list` oder optional lazy erst bei Bedarf berechnen.
- In `reindex`/`sync_repo` die bereits aus `worktree list --porcelain` bekannten `HEAD`/`branch`-Werte nutzen und Statusdaten optional nicht sofort neu berechnen (Cache-TTL respektieren statt erzwungenem Refresh).
- Benchmark der CLI selbst (nicht nur `Worktree.add`/`Status.read`) mit realistischem Repo und N Checkouts als Regressionstest.

### F-07-03 – Voll-Loads und In-Memory-Filter im Read-Model

**Schwere:** Mittel  
**Orte:** `lib/gitspace/inventory.ex:13-85,197-218,448-455`, `lib/gitspace/cli/project.ex:56-88`, `lib/gitspace/workspaces.ex:87-133`, `lib/gitspace/checkouts.ex:175-194`

- `Inventory.ls/2` lädt alle Checkouts inkl. `repository`-Preload, danach alle aktiven Memberships inkl. `workspace`-Preload (`memberships_by_checkout/0`), und filtert `project`/`topic`/Snooze erst in Elixir.
- `Inventory.inbox/1` lädt `Workspaces.list/1` (alle Workspaces inkl. Members/Checkouts/Repositories/Labels), zusätzlich `Checkouts.list(source: "external")` und `Checkouts.list(source: "managed")`, und baut daraus die Mengen.
- `CLI.Project.list/2` lädt alle Workspaces und filtert pro Projekt (`Enum.filter` in einer Schleife über Projekte) → O(Projekte × Workspaces × Members).
- `Workspaces.get/2` lädt bei einem Topic-Kurznamen **alle** aktiven Workspaces mit vollen Preloads und filtert per `String.ends_with?`.
- `Projects.get/2`/`list/1` laden und parsen `projects.toml` bei jedem Aufruf erneut; in Schleifen (z. B. `Resolve_members`, `Bundles`) kann das mehrfach pro Befehl passieren.

**Auswirkung:** Mit tausenden Checkouts/Workspaces steigen Speicher- und CPU-Bedarf der reinen Listenbefehle, obwohl SQLite Filter/Counts effizient liefern könnte.

**Empfehlung:**
- Filter (`project`, `topic`, `workspace`, `label`, `source`, `state`) in SQL-Joins/`where` verlagern, statt nach `Repo.all` zu filtern; Projekt-/Topic-Spalten wo sinnvoll denormalisieren oder über Workspace-Joins filtern.
- Counts per `Repo.aggregate`/`select count` statt Voll-Load; `project ls` mit einem Query/Group-by statt N Schleifen.
- `Projects`-Datei innerhalb eines CLI-Laufs einmal laden und durchreichen (oder kurzer Prozess-Cache mit Invalidierung) — unter Beachtung der Nebenläufigkeits-/Stale-Fragen.
- `Workspaces.get/2` Topic-Fallback als SQL-Suffix-Suche oder über `project@topic`-Parsing lösen, ohne alle Workspaces zu preloaden.

### F-07-04 – Reindex und `doctor` verursachen viele Einzeloperationen

**Schwere:** Mittel  
**Orte:** `lib/gitspace/index.ex:51-105`, `lib/gitspace/checkouts.ex:130-194`, `lib/gitspace/workspaces.ex:14-80`, `lib/gitspace/cli/doctor.ex:76-110`

`Index.reindex/2` lädt alle Repos, ruft pro Repo `Repos.sync` → `Checkouts.sync_repo` → `Worktree.list` + pro Worktree `import` (mit mehreren Git-Aufrufen und einzelnem DB-Upsert) und markiert danach fehlende Checkouts in einem `update_all`. Anschließend werden alle Marker gelesen/validiert und pro Workspace/Member einzeln in die DB geschrieben (`Workspaces.reimport`), plus `doctor`-Checks, die erneut Mirrors/Worktrees prüfen. Auf großen Installationen ist das langsam und erzeugt viele SQLite-Einzeltransaktionen (siehe Review 03).

**Empfehlung:**
- Reindex in Phasen mit Batch-Transaktionen (`insert_all`/`update_all` oder `Repo.transaction` pro Batch) und optionaler paralleler Git-Abfrage.
- Worktree-/Repo-Status aus vorhandenen Porcelain-Ausgaben wiederverwenden; Reindex standardmäßig ohne vollständige Status-Neuberechnung (Cache beibehalten) anbieten, ggf. `--refresh-status`.
- Fortschritt/ETA und `--jobs` für Reindex/Fetch; Benchmark mit N=100/1000 synthetischen Checkouts.

### F-07-05 – Status-Cache: Initial-Refresh-Limit und Reihenfolge

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace/inventory.ex:10,401-415`, `lib/gitspace/checkouts.ex:175-180`

`@initial_refresh_limit 20` begrenzt den automatischen Erst-Refresh in `inbox`/`status`/`show` auf die ersten 20 Checkouts (nach `Enum.take`). Bei mehr als 20 unbekannten Checkouts bleiben die übrigen `?`/stale, bis der Nutzer explizit `--refresh` ausführt. Die Auswahl ist außerdem von der Reihenfolge der übergebenen Liste abhängig (Workspaces zuerst, dann externe/orphans), nicht von Dringlichkeit. Für sehr große Installationen ist das Limit sinnvoll, für mittlere kann es überraschend wirken.

**Empfehlung:**
- Limit konfigurierbar machen und in der Ausgabe/Doku transparent anzeigen („20 von N Checkouts aktualisiert; `--refresh` für alle“); ggf. nach Risiko/letzter Aktivität priorisieren.
- Test mit >20 unbekannten Checkouts und klarer Erwartung an `stale`-Markierung.

### F-07-06 – `Workspaces.get/2`-Fallback und wiederholte `Projects`-Parses

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/workspaces.ex:97-133`, `lib/gitspace/projects.ex:45-66,104-118`

Der Topic-Kurzname-Fallback in `Workspaces.get/2` lädt alle aktiven Workspaces mit Members/Checkouts/Repositories/Labels und filtert in Elixir. `Projects.load/1` parst `projects.toml` bei jedem `get`/`list`-Aufruf; in Befehlen mit vielen Projektzugriffen wiederholt sich das. (Überschneidung mit F-07-03; hier als konkrete Hotspots festgehalten.)

**Empfehlung:**
- Wie F-07-03: SQL-basierter Lookup und einmaliges Laden/Parsen pro CLI-Lauf bzw. übergebene Projekt-Map.
- Test mit vielen Projekten/Workspaces und Messung der Aufrufzeit.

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

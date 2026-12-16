# Review 03 – Nebenläufigkeit

**Stand:** 2026-12-16  
**Scope:** Gleichzeitige `gitspace`-Prozesse, SQLite-Zugriffe, Git-Mirror-/Worktree-Operationen, Konfigurations-, Trust- und Completion-Dateien, Marker-Read-Modify-Write.  
**Methode:** Statische Analyse der Schreibpfade und Synchronisationsmechanismen; keine Last-/Race-Tests in dieser Runde.

## Zusammenfassung

gitspace ist ein CLI-Tool ohne Daemon; mehrere Prozesse können jederzeit parallel auf dasselbe `<data>`-Verzeichnis, dieselben Mirrors und dieselben Workspaces zugreifen. SQLite mit WAL und `busy_timeout` deckt nur die Datenbank teilweise ab. Für Dateien, Marker, Worktrees und Mirror-Operationen gibt es **kein prozessübergreifendes Locking**. Zusätzlich kollidieren alle „atomaren“ Writer auf denselben `.tmp`-Dateinamen. Typische Folgen sind verlorene Metadaten-Updates, sporadische `database is locked`-Fehler, Git-Ref-/Worktree-Races und beschädigte Cache-Dateien.

## Befunde

### F-03-01 – Kein prozessübergreifendes Locking für mutierende Operationen

**Schwere:** Hoch  
**Orte:** u. a. `lib/gitspace/config.ex:99-118`, `lib/gitspace/projects.ex:69-100`, `lib/gitspace/trust.ex:57-80`, `lib/gitspace/workspaces.ex:208-285`, `lib/gitspace/teardown.ex:750-800`, `lib/gitspace/repos.ex:33-75,908-1000`

Mutierende Befehle führen Read-Modify-Write- oder Dateisystem-Schritte ohne gemeinsame Sperre aus. Beispiele:

- `workspace edit`/`label`/`snooze`: Marker lesen, ändern, schreiben; zwei Prozesse verlieren das Update des jeweils anderen (Lost Update).
- `hooks allow`/`tasks allow`: `Trust.entries` lesen, filtern, `Trust.save` schreiben; parallele Freigaben können sich gegenseitig überschreiben.
- `config set`/`project add/remove`: Konfigurationsdatei lesen/ändern/schreiben ohne Lock.
- `workspace rm`, `co`, `workspace new`: prüfen Zustand (Plan), ändern danach Dateisystem, Marker und DB; ein zweiter Prozess kann zwischen Plan und Ausführung denselben Zustand sehen.
- `repo add`: Alias-Rebalancing und Mirror-Anlage laufen ohne Serialisierung.

**Auswirkung:** Verlorene Labels/Descriptions/Trust-Einträge, doppelte oder konkurrierende Worktree-/Branch-Operationen, inkonsistente Marker/DB-Zustände und schwer reproduzierbare Fehler.

**Empfehlung:**
- Einfaches prozessübergreifendes Mutations-Lock pro `<data>`-Verzeichnis (z. B. atomar geöffnete Lock-Datei mit PID/Zeitstempel, Lock-Timeout mit klarer Meldung) für alle schreibenden Befehle; optional feinere Locks pro Mirror/Projekt/Workspace parallel dazu.
- Lock-Reihenfolge dokumentieren, Deadlocks vermeiden; Read-only-Befehle bleiben lock-frei.
- Integrations-/Property-Tests, die zwei CLI-Prozesse parallel starten (`co` + `ls`, `label` + `label`, `rm` + `rm`).

### F-03-02 – Alle Writer verwenden denselben `.tmp`-Dateinamen

**Schwere:** Hoch  
**Orte:** `lib/gitspace/config.ex:105`, `lib/gitspace/projects.ex:84`, `lib/gitspace/trust.ex:67`, `lib/gitspace/rebase_journal.ex:33`, `lib/gitspace/cli/completion.ex:502,592`

Die vermeintlich atomaren Speicherfunktionen schreiben zuerst nach `<ziel>.tmp` und benennen dann um. Bei parallelen Prozessen kollidieren sie auf derselben temporären Datei:

1. Prozess A schreibt `.tmp`, Prozess B überschreibt `.tmp` mit seinem Inhalt; A benennt die Datei mit B-Inhalt um, B findet `.tmp` nicht mehr vor und verliert seinen Schreibvorgang (oder beide schreiben abwechselnd).
2. Fehler werden teilweise verschluckt (`RebaseJournal.save`, `Completion.write_cache`/`touch`), sodass der Aufrufer Erfolg sieht, obwohl nichts persistiert wurde.

**Empfehlung:**
- Eindeutige temporäre Dateien verwenden: `<ziel>.tmp.<os-pid>.<unique>` (z. B. `:crypto.strong_rand_bytes(6) |> Base.encode16()`), danach `File.rename`; bei Fehler nur die eigene Temp-Datei aufräumen.
- Zusätzlich `File.sync` vor dem Rename, wenn Crash-Sicherheit gefordert ist.
- Test: 10 parallele `trust allow`/`config set`/`workspace label`-Aufrufe, danach alle Änderungen prüfen.

### F-03-03 – Completion-Cache und `.stamp` sind nicht race-sicher

**Schwere:** Mittel/Niedrig  
**Orte:** `lib/gitspace/cli/completion.ex:460-520,575-605`

`write_cache/3` und `touch/0` verwenden beide `<config>.complete.json.tmp` bzw. `<config>.stamp.tmp` und verschlucken Fehler. Zwei gleichzeitige Befehle können:

- den jeweils anderen Cache-/Stamp-Write überschreiben oder am Rename scheitern,
- durch einen halb geschriebenen Cache (falls ein Leser zwischen Write und Rename nicht geschützt ist) einen Cache-Miss oder eine Ausnahme provozieren (Lesen fängt Fehler ab, aber Performance/Verhalten schwankt).

**Empfehlung:**
- Eindeutige Temp-Namen (siehe F-03-02), Schreibfehler nicht stumm ignorieren (mindestens optional mit `--verbose` melden).
- Cache-Datei mit einem Versions-/Integritätsfeld (z. B. Größe/Hash) versehen oder atomar mit eindeutigem Temp + Rename schreiben; parallele Writes sind dann unkritisch, weil der letzte gültige Stand gewinnt.

### F-03-04 – Git-Mirror- und Worktree-Operationen sind nicht serialisiert

**Schwere:** Hoch/Mittel  
**Orte:** `lib/gitspace/create.ex:426,1134-1210,1663-1745`, `lib/gitspace/repos.ex:735-800,1091-1145`, `lib/gitspace/git/worktree.ex:1-50`

Git schützt einzelne Ref-/Index-Dateien mit eigenen Lock-Dateien, aber die gitspace-Logik prüft Zustände (Branch belegt? Pfad frei? Workspace existiert?) getrennt von der Ausführung:

- Zwei `co`-Aufrufe für dasselbe Topic/den gleichen Branch können beide planen und dann `git worktree add` ausführen; einer scheitert oder beide schreiben konkurrierend Marker/DB.
- Zwei `fetch`-Aufrufe für denselben Mirror können konkurrierend `remote set-head`, Ref-Updates und `git gc`/Prune ausführen.
- `workspace rm` und `co`/`fetch` auf demselben Mirror können Worktree-Metadaten und Branches gegeneinander verändern.
- Alias-Rebalancing in `Repos.add` ist ein DB-/Datei-Read-Modify-Write ohne Lock.

**Empfehlung:**
- Locking einführen: pro Mirror (`<data>/repos/<hash>.lock`) für fetch/worktree/branch-Änderungen, zusätzlich pro Workspace-Pfad für Create/Teardown; Lock-Timeout sinnvoll setzen und Fehlermeldung mit „anderer Prozess arbeitet an …“.
- Bei Git-Fehlern durch Lock-Konflikte sauber unterscheiden (Retry/Usage vs. echter Fehler).
- Tests mit parallelen `co`-Aufrufen für denselben Branch/Pfad und parallelem `fetch`.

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

### F-03-06 – Marker-Read-Modify-Write ohne Versionsprüfung

**Schwere:** Mittel  
**Orte:** `lib/gitspace/workspaces.ex:208-285,407-445`

`edit`, `label`, `snooze`, `unsnooze` lesen den Marker, berechnen den neuen Inhalt und schreiben ihn zurück. Es gibt keine Revisionsnummer/ETag und keine Sperre; zwei gleichzeitige Änderungen (z. B. `label add` und `snooze`) überschreiben sich gegenseitig. Da der Marker die Recovery-Quelle ist, kann ein verlorenes Update auch nach `doctor reindex` nicht wiederhergestellt werden.

**Empfehlung:**
- Marker um eine `revision`/`updated_at`-Prüfung erweitern (Compare-and-Swap unter Lock) oder alle Metadatenänderungen über eine zentrale Lock-Datei serialisieren; bei Konflikt neu laden und anwenden.
- Test: zwei parallele `workspace label add` mit unterschiedlichen Labels; beide Labels müssen erhalten bleiben.

### F-03-07 – Trust-Store: parallele Freigaben/Widerrufe verlieren Einträge

**Schwere:** Mittel  
**Orte:** `lib/gitspace/trust.ex:17-55,57-80`

`Trust.allow/4` und `Trust.revoke/3` lesen `trust.json`, filtern die Liste und schreiben sie zurück. Zwei parallele `hooks allow`/`tasks allow`-Aufrufe (oder `allow` + `revoke`) können sich gegenseitig überschreiben. Da Trust-Entscheidungen sicherheitsrelevant sind, ist ein verlorener `revoke` besonders unangenehm (Hook bleibt vertraut, obwohl der Nutzer ihn widerrufen wollte).

**Empfehlung:**
- Trust-Änderungen unter demselben Mutations-Lock wie Config/Marker ausführen; eindeutige Temp-Dateien verwenden; nach dem Schreiben verifizieren.
- Test: paralleles `allow` und `revoke` für verschiedene Repos; beide Effekte müssen sichtbar sein.

## Positiv aufgefallen

- SQLite nutzt WAL, `foreign_keys=ON` und einen `busy_timeout` von 5 s (`lib/gitspace/index.ex:183-186`).
- Git-Aufrufe verwenden für schreibende Operationen `locks: true` und für lesende standardmäßig `GIT_OPTIONAL_LOCKS=0`, sodass Lesebefehle keine unnötigen Index-Locks erzeugen (`lib/gitspace/git.ex:101-103`).
- Die Completion-Caches sind absichtlich so gebaut, dass ein Cache-Miss nur Performance kostet und keine fachliche Korruption verursacht.
- Viele Operationen sind ensure-only/idempotent ausgelegt, was parallele Wiederholungen entschärft, aber nicht ersetzt.

## Offene Fragen

- Soll es ein globales Lock pro `<data>`-Verzeichnis geben (einfach, aber serialisiert alle Mutationen) oder feinere Locks pro Projekt/Workspace/Mirror (mehr Parallelität, mehr Komplexität)?
- Wie sollen sich Read-only-Befehle (`ls`, `status`, `show`) bei laufendem Lock verhalten: warten, mit Hinweis scheitern oder Snapshot lesen?
- Wird gitspace jemals in einem langlebigen Prozess/einer Bibliothek mit mehreren gleichzeitigen Aufrufen im selben BEAM laufen? Dann braucht es zusätzlich In-Process-Synchronisation (heute ist der ETS-/Repo-Prozess pro OS-Prozess gedacht).

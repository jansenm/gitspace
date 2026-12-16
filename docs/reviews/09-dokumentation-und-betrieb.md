# Review 09 – Dokumentation & Betrieb

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** README, Manpage, `docs/`, Help-Texte, Konfigurations-/Umgebungsvariablen-Referenz, Backup/Restore, Upgrade/Migration, Diagnose/Runbooks, Packaging/Installation, Entwickler- vs. Nutzerdokumentation.  
**Methode:** Statischer Abgleich der Dokumentation mit `Spec`, CLI-Help, Code-Defaults und Betriebs-/Recovery-Pfaden.

## Zusammenfassung

Die Dokumentation ist funktional breit: README und `gitspace(1)` beschreiben fast alle Befehle, `docs/agent-workspaces.md` ist klar als Zukunftsidee markiert, REUSE/Lizenzdateien sind vorhanden, und das Makefile dokumentiert Build/Install/Test. Für den **Betrieb** fehlen jedoch wesentliche Teile: ein Backup-/Restore-/Upgrade-Runbook, eine kompakte Troubleshooting-/Diagnose-Anleitung und eine vollständige Referenz der dauerhaften vs. wegwerfbaren Daten. Zudem enthält die README noch veraltete Roadmap-/M2-Aussagen und überverspricht `--json`.

## Befunde

### F-09-01 – README enthält veraltete M2-/Roadmap-Aussagen und unvollständige Feature-Tabelle

**Schwere:** Mittel  
**Orte:** `README.md:1-6,20-35,1042-1065`

Die README beginnt mit `# gitspace (M2)` und sagt „Pruning and the full safety net are M3“, obwohl `workspace rm` inklusive Archivierung, Keep-Refs und Branch-Schutz bereits implementiert und dokumentiert ist. Ebenso veraltet:

- „Known limits“: „`prune` and the full safety net are M3; `workspace rm` covers safe workspace and member removal“ (M3-Formulierung).
- „`workspace ls` lists active workspaces; `--all`/torn-down listings belong with M3 teardown.“
- „Not here yet“: „M3 prune/safety and torn-down listings, M4 handoff and `run --all`, M5 full machine contract …“ – einige dieser Punkte (`run --all`? `run` existiert, Machine contract teilweise) sind inzwischen umgesetzt oder anders benannt.
- Die Tabelle „What works“ listet z. B. `workspace snooze|unsnooze|env|label|edit|rm`, `tasks`, `exec`, `run`, `config`-Details und viele Maintenance-Befehle nicht vollständig auf.

Zudem verweist die README auf einen absoluten Planning-Pfad (`/data/mjansen/nextcloud/shared/Dokumente/planning/...`), der nur auf dem Entwicklerrechner existiert und nicht ins Repository gehört. Auch das Planungs-Repo wird nicht als optional/extern gekennzeichnet.

**Empfehlung:**
- Einleitung/Status auf den tatsächlichen Stand bringen (Roadmap-Abschnitt von Feature-Doku trennen oder in `docs/roadmap.md` verschieben); „What works“ aus `Spec.commands/0` generieren oder regelmäßig abgleichen.
- Persönliche Pfade durch relative Verweise/Repository-URLs ersetzen oder klar als lokale Entwicklernotiz kennzeichnen.

### F-09-02 – `README` überverspricht Maschinen-Interface und Stille

**Schwere:** Mittel  
**Orte:** `README.md:34,794`, `man/gitspace.1:719ff` (OPTIONS), im Vergleich zu `lib/gitspace/cli/shell_command.ex:81-85`, `lib/gitspace/cli/config.ex:107-114`, `lib/gitspace/cli/env_command.ex:42-43`, `lib/gitspace/hooks.ex:275-281`

Die README-Tabelle sagt „`--json` on every command“ und an anderer Stelle „`--json` is always silent and stays a single document“. Tatsächlich lehnen `shell`, `config export` und `env --shell` `--json` ab; im JSON-Modus können weiterhin Diagnose-/Hook-Ausgaben auf stderr erscheinen (siehe Review 05 F-05-03/F-05-05). Auch die Manpage dokumentiert die Ausnahmen nicht.

**Empfehlung:**
- Nach der Entscheidung aus Review 05 entweder Verhalten ändern oder Doku präzisieren: „`--json` is available for data commands; `shell`, `env --shell` and `config export` stream or emit shell/bundle text; stdout remains a single JSON document while diagnostics may use stderr.“
- Eine Tabelle „JSON-Unterstützung pro Befehl“ (oder aus `Spec` generiert) in Doku/Manpage aufnehmen.

### F-09-03 – Kein Backup-/Restore-/Upgrade-Runbook für dauerhafte Daten

**Schwere:** Mittel/Hoch (betriebskritisch)  
**Orte:** `README.md` (FILES/Recovery-Abschnitte), `man/gitspace.1:847-900` (FILES), `lib/gitspace/config.ex`, `lib/gitspace/projects.ex`, `lib/gitspace/trust.ex`, `lib/gitspace/marker.ex`, `lib/gitspace/bundle.ex`, `lib/gitspace/rebase_journal.ex`

Es ist nirgends systematisch dokumentiert, welche Daten dauerhaft und welche wegwerfbar sind und wie man sie sichert/wiederherstellt. Aus dem Code ergibt sich:

- **Dauerhaft:** `$XDG_CONFIG_HOME/gitspace/config.toml` (oder `GITSPACE_CONFIG`), `<data>/projects.toml`, `<data>/repos/<sha256>.git` (Mirrors; bei lokalen Repos die einzige Kopie!), `<data>/repos/remotes.txt` (Cache/Metadaten), `<data>/trust.json` (Hook-/Task-Trust, maschinenlokal), Workspace-Marker `<project.path>/<topic>/.gitspace.json`, Projektmarker `.gitspace-project.json`, Projekt-/Workspace-`.env*`/`.env.secrets`/`.envrc.local`, lokale Checkout-Verzeichnisse.
- **Wegwerfbar/regenerierbar:** `<data>/index.sqlite3` (+ WAL/SHM) via `doctor reindex`; Completion-Cache/Stamp; ggf. `remotes.txt`.
- **Sicherungen/Archive:** `<data>/trash/...` (archivierte Worktrees, Bundles, untracked.tar.gz) und `refs/gitspace/keep/...` in Mirrors; `<data>/rebase.json` (Rollback-Journal).

Es fehlen Hinweise zu:

- konsistentem Backup (DB kann im WAL-Modus nicht einfach im laufenden Betrieb kopiert werden; Mirrors und Checkouts sollten konsistent/gestoppt gesichert werden),
- Restore-Reihenfolge und anschließendem `doctor reindex`/`doctor check`,
- Aufbewahrung/Löschung von `<data>/trash` (wächst unbegrenzt; siehe Review 02),
- Schema-Versionen (`config`/`projects`/`marker`/`bundle`/`trust`) und was bei einem Upgrade/unsupported schema passiert,
- Upgrade-Hinweis für das Burrito-Binary/den Extraktions-Cache (der „Burrito caveats“-Abschnitt ist entwicklerorientiert; Nutzer brauchen eine klare Upgrade-/Cache-Hinweis).

**Empfehlung:**
- `docs/operations.md` (oder Manpage-Abschnitt OPERATIONS) mit „Was ist dauerhaft?“, Backup-/Restore-Rezept, Upgrade-/Migrationsablauf, Trash-Retention und Disaster-Recovery (`doctor reindex` aus Markern + Mirrors) erstellen.
- Im `doctor`-Check ggf. auf fehlende Backups/verwaiste Mirrors hinweisen; im `setup`/Upgrade-Pfad Schema-Versionen melden.

### F-09-04 – Kein Troubleshooting-/Diagnose-Runbook

**Schwere:** Mittel  
**Orte:** `README.md` (Known limits, Decisions, Burrito caveats), `lib/gitspace/cli/doctor.ex`, `lib/gitspace/cli/doctor.ex:54-64`, `lib/gitspace/cli/keep.ex:136-150`

`doctor` ist das zentrale Diagnosewerkzeug, aber die Doku erklärt nicht systematisch:

- was `doctor`, `doctor fix` und `doctor reindex` jeweils genau verändern (inkl. Risiken: `doctor fix` prunt Worktree-Metadaten/Keep-Refs und registriert Mirrors; kein `--dry-run`),
- welche Checks existieren (git, paths, index, repositories, mirrors, checkouts, workspaces, keep, sync) und was `warn` vs. `fail` bedeutet,
- welche Befehle bei typischen Störungen zuerst laufen (korrupter Marker, fehlender Mirror, DB locked, Config-Schema, untrusted Hook, occupied branch, fehlgeschlagener Rebase),
- welche Diagnosearitfakte man bei einem Bugreport sammeln sollte (`gitspace doctor debug --json`, `gitspace doctor check --json`, `--verbose`-Ausgabe, Version, OS, `erl_crash.dump`),
- wo Logs landen (es gibt kein Logfile; Ausgaben gehen auf stderr, Git-Kommandos nur mit `--verbose`).

**Empfehlung:**
- Troubleshooting-Abschnitt mit Symptom → Diagnosebefehl → sichere Wiederherstellung; explizit warnen, dass `doctor fix`/`reindex` schreibende Reparaturen sind.
- `doctor fix --dry-run` erwägen oder in Doku den aktuellen Umfang klar beschreiben; Diagnose-/Support-Bundle-Befehl (oder dokumentierte Sammlung) ergänzen.

### F-09-05 – Referenz der Konfiguration und Umgebungsvariablen ist unvollständig/verstreut

**Schwere:** Niedrig/Mittel  
**Orte:** `README.md:84-96,474-475,505-509,764,794,832`, `man/gitspace.1:847-950`, `lib/gitspace/cli/config.ex:7`, `lib/gitspace/config.ex:120-136,240-260`

Konfigurationsschlüssel und Umgebungsvariablen sind über README, Manpage, CLI-Help und Code verstreut:

- Die Manpage enthält viele Config-Keys nur im Zusammenhang mit einzelnen Features (`hooks.*`, `direnv.enabled`, `fetch.prune`), aber keine vollständige kanonische Tabelle mit Typ, Default, Quelle (`file`/`env`/`default`) und Gültigkeitsbereich.
- `GITSPACE_CHECKOUTS` (Legacy-Alias für `GITSPACE_PROJECTS_ROOT` in `Config.apply_env/1` und `CLI.Config`) ist in Manpage-ENVIRONMENT und README nicht dokumentiert.
- `GITSPACE_NO_PROMPT` ist in Manpage/README erwähnt, aber nicht in allen Help-Kontexten; interne/Development-Variablen (`GITSPACE_ERTS`, `GITSPACE_BENCH_*`, `__BURRITO`) sind nur in Entwicklerabschnitten bzw. gar nicht erklärt.
- Die Liste der `config`-Keys existiert mehrfach (CLI-Help, Manpage, README-Beispiele, `CLI.Config.keys/0`); Completion nutzt inzwischen `keys/0`, die Doku nicht.

**Empfehlung:**
- Eine kanonische Referenztabelle (aus `Config`-Defaults/Typen generierbar) in `docs/configuration.md` und/oder Manpage: Key, Default, Bedeutung, Env-Override, Beispiel.
- Legacy-/Entwickler-Variablen in einem Abschnitt „Environment variables“ vollständig auflisten und intern/öffentlich markieren.

### F-09-06 – Help/Manpage sind gegenüber `Spec` noch nicht vollständig flag-genau

**Schwere:** Niedrig  
**Orte:** `man/gitspace.1` (Abschnitte Create/Work/Maintain), `lib/gitspace/cli.ex`/`lib/gitspace/cli/*.ex` Help-Texte, `lib/gitspace/cli/spec.ex`

Die letzten Fixes haben konkrete Fehler in der Manpage beseitigt; dennoch sind viele Manpage-Usage-Zeilen gegenüber `Spec`/Parser unvollständig, z. B.:

- `gitspace checkout` listet in der Manpage nicht `--only`, `--exclude`, `--as`, `--label`, `--fetch`, `--dry-run`, `--json` (je nach aktuellem Stand),
- `gitspace workspace new` erwähnt nicht alle Flags (`--as`, `--dry-run`, `--json`) in der Usage-Zeile,
- `gitspace repo init/import/add` lassen `--branch/--topic/--path`, `--no-link`, `--project/--no-fetch` in der Usage weg (teilweise in Prosa),
- `gitspace project new` erwähnt `--description`/`--json` nicht in jeder Usage-Zeile.

Der `spec_test` prüft nur, ob Command-/Subcommand-Namen in der Manpage vorkommen – nicht, ob Flags vollständig/identisch sind. Dadurch kann Manpage-Doku driften, ohne dass Tests fehlschlagen.

**Empfehlung:**
- Usage-Zeilen in Help/Manpage aus `Spec` generieren (oder ein Test, der für jeden Befehl/Subcommand alle Spec-Flags in Usage/Help findet); Prosa bleibt ergänzend.
- `make man`/CI um einen Flag-Abgleich erweitern.

### F-09-07 – README vermischt Nutzer-, Entwickler- und Betriebsdoku

**Schwere:** Niedrig  
**Orte:** `README.md` (~52 KB), Abschnitte „Decisions“, „Burrito caveats“, „Benchmarks“, „Not here yet“, „Known limits“

Die README ist sehr lang und enthält gleichzeitig Schnellstart, vollständige Befehlsreferenz (teilweise redundant zur Manpage), interne Designentscheidungen, Burrito-/Build-Caveats, Benchmarkzahlen und Roadmap. Für neue Nutzer ist der Einstieg dadurch schwer; für Entwickler sind die Caveats wichtig, aber an unerwarteter Stelle.

**Empfehlung:**
- README als Einstieg + Übersicht kürzen; Details in `docs/` aufteilen (`docs/usage.md`, `docs/development.md`, `docs/operations.md`, `docs/troubleshooting.md`); Manpage als Referenz.
- Links/Querverweise pflegen; in README klar zwischen Nutzer- und Entwicklerdoku trennen.

## Positiv aufgefallen

- README und Manpage decken sehr viele Features und Beispiele ab; die Manpage ist installierbar (`make install` installiert Binary, `gsp`-Alias und `gitspace.1`).
- `docs/agent-workspaces.md` ist explizit als „future ideas, not a commitment“ gekennzeichnet.
- Fehler-Hints im CLI verweisen auf konkrete nächste Befehle; `doctor debug` liefert Version/Branch/Commit/Build-Zeit/Runtime für Bugreports.
- Lizenz/REUSE-Konfiguration (`LICENSE`, `LICENSES/MPL-2.0.txt`, `REUSE.toml`) ist vorhanden.
- Makefile dokumentiert Build-, Test-, Install- und Bench-Targets inklusive `help`.
- Burrito-Caveats und Build-Entscheidungen sind für Maintainer ausführlich festgehalten.

## Offene Fragen

- Welche Zielgruppe ist primär: Einzelentwickler auf dem eigenen Rechner, Team/CI oder Agent-Harness? Danach richtet sich, wie viel Betriebsdoku (Backup, Locking, Service) nötig ist.
- Soll `README.md` bewusst die vollständige Referenz bleiben, oder wird sie zugunsten von Manpage/`docs/` verschlankt?
- Gibt es bereits ein internes Runbook/Support-Prozess, das in `docs/operations.md` überführt werden kann?

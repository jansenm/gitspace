# Review 05 – Maschinen-Interface (`--json`) und Exit-Codes

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** JSON-Envelope, strukturierte Daten pro Befehl, partielle Ergebnisse, Exit-Codes, stdout/stderr-Trennung, `--yes`/Prompt-Verhalten im JSON-Modus, Stabilität/Dokumentation der maschinenlesbaren Oberfläche.  
**Methode:** Statische Analyse von `Output`, `Error`, den Render-/Datenpfaden der Befehle und der CLI-Dokumentation.

## Zusammenfassung

Der JSON-Envelope ist einheitlich aufgebaut (`schema_version`, `ok`, `data` bzw. `error`) und die meisten Befehle liefern bereits strukturierte Daten statt Text. Die größten Kontraktlücken sind: **partielle Ergebnisse gehen im JSON-Modus verloren**, Exit-Codes sind bei partiellen Fehlern nicht einheitlich (zugrunde liegender Code vs. `partial`), und die Aussage „`--json` auf jedem Befehl" stimmt nicht für alle Befehle. Zudem ist der JSON-Vertrag pro Befehl kaum dokumentiert oder durch Golden-Tests abgesichert.

## Befunde

### F-05-04 – JSON-Feldvertrag ist nicht zentral dokumentiert oder versioniert

**Schwere:** Mittel  
**Orte:** `lib/gitspace/cli/output.ex:6-10,19-68`, `README.md`, `man/gitspace.1` (OPTIONS/JSON), diverse `cli/*.ex`-Datenmaps

Es gibt ein globales `schema_version: 1`, aber keine dokumentierten pro-Befehl-Schemata. Feldnamen sind teilweise redundant oder unterschiedlich:

- `co` liefert u. a. `workspace` **und** `work` (Alias), `marker` statt `marker_path` in `co_data`, während `workspace new` `marker_path` liefert (`lib/gitspace/cli/co.ex:93-117`),
- `status`/`ls` nutzen `head_sha` bzw. `head`, `path`, `branch`, `detached` unterschiedlich je Objekt,
- `json_safe/1` wandelt beliebige Structs in Maps und Funktionen/PIDs/References still in `nil` um (`lib/gitspace/cli/output.ex:200-218`); damit können interne Strukturen oder unerwartete `nil`-Felder in den Vertrag geraten.

**Auswirkung:** Konsumenten (Skripte, Agent-Harness, MCP) können sich nicht auf stabile Feldnamen verlassen; eine spätere Bereinigung wird zum Breaking Change.

**Empfehlung:**
- Pro Befehl ein dokumentiertes Schema (Felder, Typen, optionale Felder) in `man`/`docs` oder einer maschinenlesbaren Datei pflegen; `schema_version` bei Breaking Changes erhöhen.
- Redundante Aliase (`work`) als deprecated markieren oder entfernen; `json_safe` nur für bekannte Typen verwenden und unbekannte Werte laut fehlschlagen lassen (bzw. Tests).
- Golden-Tests je Befehl (inkl. Fehler- und Leerfälle).

### F-05-05 – JSON-Modus ist nicht überall „still" auf stderr

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace/hooks.ex:275-281`, `lib/gitspace/cli/progress.ex:10-27`, `lib/gitspace/git.ex:55-57`, `README.md`

Der JSON-Dokumentationsanspruch „`--json` is always silent and stays a single document" gilt für stdout und für den Progress-Callback, aber nicht für alle stderr-Ausgaben:

- Hooks schreiben `running setup hook: ...` direkt auf stderr, auch bei `--json`,
- `--verbose` in Kombination mit `--json` lässt `Git.run` die Git-argv auf stderr ausgeben,
- Warnungen aus `HookOutput`/`Direnv` können auf stderr erscheinen.

Immerhin bleibt stdout ein einzelnes JSON-Dokument; die Aussage „silent" ist aber irreführend, wenn Skripte stderr als Fehlerkanal interpretieren.

**Empfehlung:**
- Dokumentieren: „JSON bleibt auf stdout ein Dokument; Diagnose-/Warnausgaben können auf stderr erscheinen" oder im JSON-Modus Hook-Logs unterdrücken und in die JSON-Daten aufnehmen (`ran`/`skipped` sind bereits vorhanden).
- Test: `--json` mit Setup-Hook prüfen (stdout parses als JSON, stderr leer oder definiert).

### F-05-06 – Secrets können in JSON-Ausgaben erscheinen

**Schwere:** Mittel (Dokumentations-/Sicherheitsaspekt)  
**Orte:** `lib/gitspace/cli/env_command.ex:16-25`, `lib/gitspace/cli/project.ex:141-155`, `lib/gitspace/cli/workspace.ex:499-508`, `lib/gitspace/cli/env_file.ex:48-63`

JSON-Ausgaben sind keine redigierte Ansicht:

- `gitspace project env ls --json` liefert Werte immer (ohne `--values`), weil Env-Werte standardmäßig angezeigt werden,
- `gitspace workspace env ls --json --local` liefert Werte aus `.env.local`,
- `gitspace project secret ls --values --json` liefert Secret-Werte (bewusst),
- `gitspace env --values --json` liefert aufgelöste Werte inkl. interpolierter Prozessvariablen (siehe Security-Review F-01-06).

Das ist für `--values` erwartbar, aber der Unterschied zwischen Text- und JSON-Ausgabe bzw. die Tatsache, dass JSON-Werte nicht maskiert sind, sollte klar dokumentiert sein (z. B. für Logs/CI-Artefakte).

**Empfehlung:**
- README/Manpage: Warnung, dass `--json` bei Env-/Secret-Befehlen Werte im Klartext enthalten kann; ggf. `--values` auch bei `workspace env ls`/`project env ls` explizit machen oder ein `--redact` anbieten.
- Test, der dokumentiert, welche Befehle Werte nur mit explizitem Flag ausgeben.

## Positiv aufgefallen

- Einheitlicher Envelope mit `schema_version`, `ok`, `data` bzw. `error` (`lib/gitspace/cli/output.ex:19-68`).
- Exit-Code-Tabelle ist zentral in `Gitspace.Error` definiert (`lib/gitspace/error.ex:9-20`).
- Progress-Callback ist im JSON-Modus deaktiviert (`lib/gitspace/cli/progress.ex:17`).
- Bestätigungen liefern im JSON-Modus ohne `--yes` zuverlässig `confirmation_required` (Exit 6) statt zu hängen (`lib/gitspace/cli/helpers.ex:69-91`).
- Viele Befehle liefern bereits vollständige strukturierte Daten statt nur formatierter Strings; Golden-Tests existieren für einige JSON-Pfade.

## Offene Fragen

- Soll `--json` bei `shell`/`env --shell`/`config export` verboten bleiben oder eine strukturierte Antwort liefern?
- Sollen partielle Ergebnisse im JSON-Modus `data` enthalten, oder ist ein striktes `ok:false` ohne Daten gewollt (dann bessere Doku)?
- Wie wird der JSON-Vertrag zukünftig versioniert: global `schema_version` oder pro Befehl?

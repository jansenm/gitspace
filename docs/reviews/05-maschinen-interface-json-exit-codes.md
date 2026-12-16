# Review 05 – Maschinen-Interface (`--json`) und Exit-Codes

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** JSON-Envelope, strukturierte Daten pro Befehl, partielle Ergebnisse, Exit-Codes, stdout/stderr-Trennung, `--yes`/Prompt-Verhalten im JSON-Modus, Stabilität/Dokumentation der maschinenlesbaren Oberfläche.  
**Methode:** Statische Analyse von `Output`, `Error`, den Render-/Datenpfaden der Befehle und der CLI-Dokumentation.

## Zusammenfassung

Der JSON-Envelope ist einheitlich aufgebaut (`schema_version`, `ok`, `data` bzw. `error`) und die meisten Befehle liefern bereits strukturierte Daten statt Text. Die größten Kontraktlücken sind: **partielle Ergebnisse gehen im JSON-Modus verloren**, Exit-Codes sind bei partiellen Fehlern nicht einheitlich (zugrunde liegender Code vs. `partial`), und die Aussage „`--json` auf jedem Befehl" stimmt nicht für alle Befehle. Zudem ist der JSON-Vertrag pro Befehl kaum dokumentiert oder durch Golden-Tests abgesichert.

## Befunde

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

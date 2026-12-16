# Review 05 – Maschinen-Interface (`--json`) und Exit-Codes

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** JSON-Envelope, strukturierte Daten pro Befehl, partielle Ergebnisse, Exit-Codes, stdout/stderr-Trennung, `--yes`/Prompt-Verhalten im JSON-Modus, Stabilität/Dokumentation der maschinenlesbaren Oberfläche.  
**Methode:** Statische Analyse von `Output`, `Error`, den Render-/Datenpfaden der Befehle und der CLI-Dokumentation.

## Zusammenfassung

Der JSON-Envelope ist einheitlich aufgebaut (`schema_version`, `ok`, `data` bzw. `error`) und die meisten Befehle liefern bereits strukturierte Daten statt Text. Die größten Kontraktlücken sind: **partielle Ergebnisse gehen im JSON-Modus verloren**, Exit-Codes sind bei partiellen Fehlern nicht einheitlich (zugrunde liegender Code vs. `partial`), und die Aussage „`--json` auf jedem Befehl" stimmt nicht für alle Befehle. Zudem ist der JSON-Vertrag pro Befehl kaum dokumentiert oder durch Golden-Tests abgesichert.

## Befunde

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

# Review 09 – Dokumentation & Betrieb

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** README, Manpage, `docs/`, Help-Texte, Konfigurations-/Umgebungsvariablen-Referenz, Backup/Restore, Upgrade/Migration, Diagnose/Runbooks, Packaging/Installation, Entwickler- vs. Nutzerdokumentation.  
**Methode:** Statischer Abgleich der Dokumentation mit `Spec`, CLI-Help, Code-Defaults und Betriebs-/Recovery-Pfaden.

## Zusammenfassung

Die Dokumentation ist funktional breit: README und `gitspace(1)` beschreiben fast alle Befehle, `docs/agent-workspaces.md` ist klar als Zukunftsidee markiert, REUSE/Lizenzdateien sind vorhanden, und das Makefile dokumentiert Build/Install/Test. Für den **Betrieb** fehlen jedoch wesentliche Teile: ein Backup-/Restore-/Upgrade-Runbook, eine kompakte Troubleshooting-/Diagnose-Anleitung und eine vollständige Referenz der dauerhaften vs. wegwerfbaren Daten. Zudem enthält die README noch veraltete Roadmap-/M2-Aussagen und überverspricht `--json`.

## Befunde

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

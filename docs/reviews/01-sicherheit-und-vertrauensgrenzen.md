# Review 01 – Sicherheit & Vertrauensgrenzen

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Ausführung von Repository-Code (Hooks, Tasks, `exec`/`run`, Shell), Trust-Modell, Environment-/Secret-Weitergabe, Git-Umgebung, Pfadvalidierung, Bundle-Import, Projektpfade.  
**Methode:** Statische Codeanalyse und gezielte Suche nach Vertrauensgrenzen. Kein Penetrationstest, keine Laufzeit-Angriffe gegen echte Remotes.

## Zusammenfassung

Die Grundarchitektur ist bewusst vorsichtig: Hooks und Tasks sind explizit zu trusten, `GITSPACE_*`-Variablen sind reserviert, Command-Substitution in Dotenv-Dateien ist deaktiviert, der Trust-Store wird mit Modus `0600` atomar geschrieben, und `.envrc`-Werte werden shell-gequotet. Die größten verbleibenden Risiken liegen in **Time-of-Check-to-Time-of-Use (TOCTOU)** zwischen Hash-Prüfung und Ausführung, **Symlink-Pfaden**, der **Git-Prozessumgebung** und der **Breite der Vertrauensfreigabe**.

## Befunde

### F-01-05 – Vertrauenswürdige Repository-Skripte erhalten den vollen Prozess- und Secret-Kontext

**Schwere:** Mittel  
**Orte:** `lib/gitspace/hooks.ex:264-280`, `lib/gitspace/scripts.ex:19-28`, `lib/gitspace/tasks.ex:894-901`

Hooks mischen `System.get_env()` mit der aufgelösten Workspace-Umgebung; Tasks und `exec`/`run` verwenden `Scripts.env/3`, das ebenfalls Prozessumgebung und alle Dotenv-Schichten inklusive `.env.secrets`, `.env.local` und `workspace/.env.local` an das Kind übergibt. Der Trust-Prompt erwähnt nur „execute code from the repository“, nicht, dass sämtliche Secrets und Tokens der Shell im Kindprozess verfügbar sind.

**Auswirkung:** Ein einmal vertrauter Hook oder Task kann alle Umgebungsvariablen und Projekt-/Workspace-Secrets lesen und z. B. an ein Netzwerkziel senden. Das ist für Build-Tasks oft gewünscht, sollte aber bewusst und sichtbar sein.

**Empfehlung:**
- Im Bestätigungstext und in der Doku explizit darauf hinweisen, welche Env-Schichten Hooks/Tasks erhalten.
- Optional `--no-env`/Whitelist für Hooks/Tasks oder getrennte Secret-Freigabe einführen; mindestens eine Konfigurationsmöglichkeit, Prozessumgebung nicht automatisch zu vererben.
- Tests dokumentieren die aktuelle Env-Zusammensetzung.

## Positiv aufgefallen

- `Trust.save/2` schreibt atomar über `.tmp` und setzt `0600` (`lib/gitspace/trust.ex:57-80`).
- Command-Substitution in Dotenv wird über `Dotenvy.Parser` mit `refuse_shell` blockiert (`lib/gitspace/env.ex:555-558`).
- `.envrc`-Werte und Pfade werden shell-gequotet (`lib/gitspace/direnv.ex:32-55,201-203`).
- Projektpfade verbieten `/`, Home, Datenverzeichnis, `projects.root`, Git-Checkouts und Symlinks als letzte Komponente (`lib/gitspace/projects.ex:490-560`).
- Bundle-Import validiert Repo-Aliasse (`Layout.repo_slug/1`) und Env-Keys inklusive `GITSPACE_*`-Ausschluss (`lib/gitspace/bundle.ex:266-276,403-417`).

## Offene Fragen

- Sollen Hooks/Tasks in Zukunft in einer Sandbox bzw. mit reduziertem Environment laufen (siehe `docs/agent-workspaces.md`)?
- Ist der Umgang mit `--force` bei `workspace setup`/`destroy` (führt untrusted Hooks mit Warnung aus) bewusst als Notausgang dokumentiert?
- Soll `config import` URLs mit `file://`/lokalen Pfaden standardmäßig ablehnen?

# Review 01 – Sicherheit & Vertrauensgrenzen

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Ausführung von Repository-Code (Hooks, Tasks, `exec`/`run`, Shell), Trust-Modell, Environment-/Secret-Weitergabe, Git-Umgebung, Pfadvalidierung, Bundle-Import, Projektpfade.  
**Methode:** Statische Codeanalyse und gezielte Suche nach Vertrauensgrenzen. Kein Penetrationstest, keine Laufzeit-Angriffe gegen echte Remotes.

## Zusammenfassung

Die Grundarchitektur ist bewusst vorsichtig: Hooks und Tasks sind explizit zu trusten, `GITSPACE_*`-Variablen sind reserviert, Command-Substitution in Dotenv-Dateien ist deaktiviert, der Trust-Store wird mit Modus `0600` atomar geschrieben, und `.envrc`-Werte werden shell-gequotet. Die größten verbleibenden Risiken liegen in **Time-of-Check-to-Time-of-Use (TOCTOU)** zwischen Hash-Prüfung und Ausführung, **Symlink-Pfaden**, der **Git-Prozessumgebung** und der **Breite der Vertrauensfreigabe**.

## Befunde

### F-01-04 – Vertrauensfreigabe zeigt nicht, was genau vertraut wird

**Schwere:** Mittel  
**Orte:** `lib/gitspace/cli/hooks_command.ex:52-55`, `lib/gitspace/cli/tasks_command.ex:122-125`

Beide `allow`-Befehle fragen nur mit einer Liste von Repository-Namen nach Bestätigung: `"trust hooks from ...? they execute code from the repository"`. Nicht angezeigt werden Hook-Art (`setup`/`destroy`), Dateipfade, Dateiliste, Hash oder eine Änderung gegenüber der letzten Freigabe. Bei mehreren Hooks/Tasks in einem Repository bestätigt der Nutzer implizit alle.

**Auswirkung:** Der Nutzer kann nicht informiert entscheiden, welcher Code ausgeführt wird; ein neu hinzugekommener Hook in einem bereits vertrauten Repository wird in derselben pauschalen Bestätigung mit freigegeben. `--yes` bzw. `--json`-Aufrufe mit `--yes` umgehen die Prüfung ganz.

**Empfehlung:**
- Vor der Bestätigung Hook-/Task-Liste mit Pfad, Art und Hash (oder Diff gegen den letzten vertrauten Hash) ausgeben.
- Optional gezieltes Freigeben einzelner Hooks/Tasks (`hooks allow <target>:<kind>` bzw. `--hook setup`) und eine Warnung bei geänderten Hashes.
- Test, der prüft, dass die Bestätigungsausgabe Pfade und Hashes enthält.

### F-01-05 – Vertrauenswürdige Repository-Skripte erhalten den vollen Prozess- und Secret-Kontext

**Schwere:** Mittel  
**Orte:** `lib/gitspace/hooks.ex:264-280`, `lib/gitspace/scripts.ex:19-28`, `lib/gitspace/tasks.ex:894-901`

Hooks mischen `System.get_env()` mit der aufgelösten Workspace-Umgebung; Tasks und `exec`/`run` verwenden `Scripts.env/3`, das ebenfalls Prozessumgebung und alle Dotenv-Schichten inklusive `.env.secrets`, `.env.local` und `workspace/.env.local` an das Kind übergibt. Der Trust-Prompt erwähnt nur „execute code from the repository“, nicht, dass sämtliche Secrets und Tokens der Shell im Kindprozess verfügbar sind.

**Auswirkung:** Ein einmal vertrauter Hook oder Task kann alle Umgebungsvariablen und Projekt-/Workspace-Secrets lesen und z. B. an ein Netzwerkziel senden. Das ist für Build-Tasks oft gewünscht, sollte aber bewusst und sichtbar sein.

**Empfehlung:**
- Im Bestätigungstext und in der Doku explizit darauf hinweisen, welche Env-Schichten Hooks/Tasks erhalten.
- Optional `--no-env`/Whitelist für Hooks/Tasks oder getrennte Secret-Freigabe einführen; mindestens eine Konfigurationsmöglichkeit, Prozessumgebung nicht automatisch zu vererben.
- Tests dokumentieren die aktuelle Env-Zusammensetzung.

### F-01-06 – Dotenv-Interpolation liest die gesamte Prozessumgebung

**Schwere:** Mittel/Niedrig (bewusstes Design, aber sicherheitsrelevant)  
**Orte:** `lib/gitspace/env.ex:77-80,475-500,503-541,555-558`

`interpolation_base/1` enthält `process_env()`; eine Repository-`.env` kann daher `${AWS_SECRET}`, `${GITHUB_TOKEN}` o. Ä. referenzieren. Beim Auflösen erscheint der Wert in `gitspace env --values`, in Hooks/Tasks/Shells und ggf. in generierten Ausgaben. Command-Substitution ist korrekt über `refuse_shell` deaktiviert, aber die reine Variablenexpansion aus dem Prozessumfeld bleibt.

**Auswirkung:** Ein Repository kann über eine eingecheckte `.env` Prozess-Secrets in Ausgaben oder Kindprozesse ziehen, ohne dass der Nutzer die Herkunft sofort erkennt (SOURCE zeigt nur die `.env`-Datei, nicht die interpolierte Prozessvariable).

**Empfehlung:**
- Prozessumgebung für Repository-Dateien nur per Whitelist oder Opt-in interpolieren; alternativ bei Interpolation aus Prozessvariablen eine Warnung/Quelle `process:<NAME>` ausweisen.
- Im Review-Dokument/README klar als Vertrauensgrenze dokumentieren; Tests für `env --values` mit `${PROCESS_VAR}`.

### F-01-07 – `.env`-Dateien können sicherheitsrelevante Variablen überschreiben

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace/env.ex:12-20,155-180,523-543`, `lib/gitspace/direnv.ex:32-67`

Reserviert sind nur `GITSPACE_*`-Variablen. Repo-/Workspace-`.env`-Dateien dürfen u. a. `PATH`, `SHELL`, `LD_PRELOAD`, `GIT_*`, `PROMPT_COMMAND` oder `BASH_ENV` setzen. Über `gitspace shell`, Hooks, Tasks und `.envrc` wirken diese Werte auf gestartete Prozesse. Für `PATH` ist das Feature vermutlich gewollt (Burrito-PATH-Handling), für dynamische Linker-/Shell-Startvariablen ist es eine Ausführungsfläche.

**Empfehlung:**
- Sicherheitskritische Schlüssel (`LD_PRELOAD`, `LD_LIBRARY_PATH`, `BASH_ENV`, `ENV`, `SHELLOPTS`, `PROMPT_COMMAND`, ggf. `PATH`) explizit dokumentieren oder für Repo-Dateien einschränken; Secrets bleiben in `.env.local`/`.env.secrets`.
- Test, der das gewünschte Verhalten für `PATH` und die Ablehnung reservierter Schlüssel festhält.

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

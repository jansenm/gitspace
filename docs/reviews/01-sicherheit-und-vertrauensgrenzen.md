# Review 01 – Sicherheit & Vertrauensgrenzen

**Stand:** 2026-12-16  
**Scope:** Ausführung von Repository-Code (Hooks, Tasks, `exec`/`run`, Shell), Trust-Modell, Environment-/Secret-Weitergabe, Git-Umgebung, Pfadvalidierung, Bundle-Import, Projektpfade.  
**Methode:** Statische Codeanalyse und gezielte Suche nach Vertrauensgrenzen. Kein Penetrationstest, keine Laufzeit-Angriffe gegen echte Remotes.

## Zusammenfassung

Die Grundarchitektur ist bewusst vorsichtig: Hooks und Tasks sind explizit zu trusten, `GITSPACE_*`-Variablen sind reserviert, Command-Substitution in Dotenv-Dateien ist deaktiviert, der Trust-Store wird mit Modus `0600` atomar geschrieben, und `.envrc`-Werte werden shell-gequotet. Die größten verbleibenden Risiken liegen in **Time-of-Check-to-Time-of-Use (TOCTOU)** zwischen Hash-Prüfung und Ausführung, **Symlink-Pfaden**, der **Git-Prozessumgebung** und der **Breite der Vertrauensfreigabe**.

## Befunde

### F-01-01 – Trust-Prüfung und Ausführung sind nicht atomar (TOCTOU)

**Schwere:** Hoch  
**Orte:** `lib/gitspace/hooks.ex:51,56,167-184,226-278`, `lib/gitspace/tasks.ex:376-377,571-591,887-908`

`Hooks.discover/2` berechnet den Verzeichnis-Hash und das `trusted`-Flag einmalig. `Hooks.execute_hook/3` führt später `System.cmd(hook.path, [])` aus, ohne den Hash unmittelbar vor der Ausführung erneut zu prüfen. Bei Tasks ist das Zeitfenster noch größer: `discover_member/1` berechnet Hash und `trusted` beim Planen, aber `Tasks.execute/5` startet Skripte bzw. TOML-Kommandos erst nach der gesamten Abhängigkeitsplanung und ggf. nach anderen Tasks.

**Auswirkung:** Wird ein Hook oder Task-Skript zwischen Prüfung und Ausführung verändert (z. B. parallel laufender Checkout, Build-Schritt, Editor oder ein anderer Prozess), kann ungeprüfter Repository-Code ausgeführt werden, obwohl der Trust-Hash ursprünglich zu einem vertrauenswürdigen Stand gehörte. Bei TOML-Tasks wird zwar der `run`-String im Struct gehalten, aber das Skript selbst ist weiterhin über den Pfad ersetzbar.

**Empfehlung:**
- Hash (und metadaten wie Modus/Symlink-Status) unmittelbar vor jedem `System.cmd` erneut berechnen und mit dem vertrauten Hash vergleichen; bei Abweichung mit `:refused` abbrechen.
- Die geprüfte Datei möglichst über einen stabilen Dateideskriptor bzw. eine Kopie in ein temporäres Verzeichnis ausführen, oder mindestens `lstat`-Inode/Größe/mtime mitprüfen.
- Test mit einem Hook/Task, der zwischen `discover` und Ausführung verändert wird.

### F-01-02 – Symlinks werden bei Hooks/Tasks und Projektpfaden nicht ausreichend behandelt

**Schwere:** Hoch  
**Orte:** `lib/gitspace/hooks.ex:56,167-176,278`, `lib/gitspace/tasks.ex:546-550,571-589`, `lib/gitspace/projects.ex:490-560,572-590`

Zwei verwandte Probleme:

1. **Hooks und Task-Skripte:** `File.regular?(path)` folgt Symlinks. Ein Hook-Pfad oder Task-Skript im Checkout kann ein Symlink auf eine Datei außerhalb des Checkouts sein. `hash_dir/1` bzw. `Tasks.hash/1` hashen den Inhalt des Ziels, zeigen dem Nutzer aber den Pfad im Checkout. Ein Symlink kann außerdem nach dem Trust auf ein anderes Ziel zeigen; das ist nur durch die TOCTOU aus F-01-01 abgedeckt, nicht durch eine strukturelle Prüfung.
2. **Projektpfade:** `Projects.ensure_path/3` prüft per `File.lstat` nur die letzte Pfadkomponente auf einen Symlink. Ein Symlink in einem **Elternverzeichnis** wird von `Path.expand` nicht aufgelöst. Dadurch können Schutzregeln (nicht `/`, nicht Home, nicht `data_dir`, nicht `projects.root`, kein Git-Checkout, keine Überlappung mit anderen Projekten) über einen symlinked parent umgangen werden. Auch der Sync-Root-Check (`Config.sync_root?/1`) arbeitet auf dem nicht-kanonischen Pfad.

**Auswirkung:** Vertrauenswürdiger Hash kann an einem Pfad hängen, der auf Code außerhalb des Repositories zeigt. Projektpfade können in geschützte oder synchronisierte Verzeichnisse zeigen und dort Marker/Verzeichnisse anlegen.

**Empfehlung:**
- Hooks und Task-Skripte: Symlinks ablehnen oder mit `File.read_link`/`File.realpath` auflösen, Ziel anzeigen und erzwingen, dass das Ziel innerhalb des Checkout-Verzeichnisses liegt; `lstat`-Metadaten in den Hash aufnehmen.
- Projektpfade: alle Pfadkomponenten per `lstat` prüfen oder `File.realpath` für existierende Eltern verwenden und kanonische Pfade gegen `data_dir`, `projects_root`, Home und andere Projekte vergleichen; Sync-Root-Check auf dem kanonischen Pfad.
- Tests mit einem Symlink als Elternverzeichnis von `--at` und mit `.gitspace/hooks/setup` als Symlink.

### F-01-03 – Git-Aufrufe: unvollständige Umgebungsbereinigung und schwache URL-Validierung

**Schwere:** Mittel  
**Orte:** `lib/gitspace/git.ex:27-44,96-128`, `lib/gitspace/repos.ex:1657-1658`, `lib/gitspace/git/mirror.ex:61-76`

`Git.run/2` entfernt viele Variablen, die ein Repository umleiten können, aber nicht alle Git-Konfigurations- und Hilfsvariablen. Insbesondere fehlen `GIT_CONFIG`, `GIT_CONFIG_PARAMETERS` und die `GIT_CONFIG_KEY_*`/`GIT_CONFIG_VALUE_*`-Familie (nur `GIT_CONFIG_COUNT` wird entfernt). `GIT_CONFIG_PARAMETERS` kann Konfiguration wie `core.fsmonitor`, `core.sshCommand` oder Alias-Definitionen injizieren, die beim nächsten Git-Aufruf wirksam werden.

Zusätzlich prüft `Repos.validate_url/1` nur auf leeren String (`lib/gitspace/repos.ex:1657-1658`). Die URL wird u. a. an `git clone ... <url> <bare>` (`mirror.ex:62`) übergeben. Eine URL, die mit `-` beginnt, kann von Git als Option interpretiert werden; exotische Transporte (`ext::`, `file://`, benutzerdefinierte Remote-Helper) werden nicht eingeschränkt. Über `config import` stammen solche URLs aus potenziell untrusted JSON.

**Auswirkung:** In Umgebungen, in denen ein Aufrufer die Prozessumgebung kontrolliert (Agent-Harness, CI), können Git-Konfigurationsvariablen Verhalten oder Kommandos beeinflussen. Untrusted Bundle-Inhalte können Netzwerk-/Dateizugriffe oder unerwartete Transport-Commands auslösen.

**Empfehlung:**
- Alle `GIT_CONFIG*`-Variablen scrubben (oder mit `-c`/eigener Konfiguration überschreiben) und `GIT_SSH_COMMAND`/`GIT_ASKPASS` bewusst dokumentieren.
- URL-Validierung auf erlaubte Schemata (`ssh`, `https`, `http`, `git`, `file` nur auf Wunsch) und scp-like Formen begrenzen; URLs, die mit `-` beginnen, ablehnen; bei `git clone` ein `--` vor die URL setzen.
- Tests für `GIT_CONFIG_PARAMETERS`, führendes `-`, `ext::` und Bundle-Import mit ungewöhnlichen URLs.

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

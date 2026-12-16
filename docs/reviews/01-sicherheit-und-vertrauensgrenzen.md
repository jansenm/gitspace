# Review 01 – Sicherheit & Vertrauensgrenzen

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Ausführung von Repository-Code (Hooks, Tasks, `exec`/`run`, Shell), Trust-Modell, Environment-/Secret-Weitergabe, Git-Umgebung, Pfadvalidierung, Bundle-Import, Projektpfade.  
**Methode:** Statische Codeanalyse und gezielte Suche nach Vertrauensgrenzen. Kein Penetrationstest, keine Laufzeit-Angriffe gegen echte Remotes.

## Zusammenfassung

Die Grundarchitektur ist bewusst vorsichtig: Hooks und Tasks sind explizit zu trusten, `GITSPACE_*`-Variablen sind reserviert, Command-Substitution in Dotenv-Dateien ist deaktiviert, der Trust-Store wird mit Modus `0600` atomar geschrieben, und `.envrc`-Werte werden shell-gequotet. Die größten verbleibenden Risiken liegen in **Time-of-Check-to-Time-of-Use (TOCTOU)** zwischen Hash-Prüfung und Ausführung, **Symlink-Pfaden**, der **Git-Prozessumgebung** und der **Breite der Vertrauensfreigabe**.

## Befunde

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

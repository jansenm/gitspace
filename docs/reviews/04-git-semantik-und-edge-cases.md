# Review 04 – Git-Semantik und Edge Cases

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Ref-/Branch-Auflösung, Validierung, Worktrees, Status/History, Rebase-Basen und -Konflikte, Push, Fetch/Mirror, Dateinamen und Git-Ausgaben.  
**Methode:** Statische Analyse der Git-Adapter und Aufrufer; gezielte `git check-ref-format`-Gegenproben.

## Zusammenfassung

Die Git-Integration ist überwiegend sauber gekapselt: Argumente werden als Listen an Git übergeben (keine Shell-Interpolation), Ref-Validierung blockiert viele option-artige und mehrdeutige Namen, `--porcelain=v2 -z` wird für maschinenlesbare Ausgaben genutzt, und Push nutzt einen expliziten Refspec statt impliziter Upstreams. Dennoch gibt es einige semantische Fallen: einen stillen Fallback bei einer **veralteten aufgezeichneten Rebase-Basis**, eine Lücke bei der **Branch-Namen-Validierung**, Sonderfälle bei **`origin/*`-Branch-Namen**, sowie einen **Argument-Injection-Pfad in `tar`** beim Archivieren untracked Dateien.

## Befunde

## Positiv aufgefallen

- Git wird durchgängig mit Argumentlisten ohne Shell aufgerufen (`lib/gitspace/git.ex:48-128`), und `Layout.valid_ref?/1` blockiert führende `-` sowie viele rev-parse-Metazeichen.
- Status- und Änderungsdaten werden mit `--porcelain=v2 -z` geparst (`lib/gitspace/git/status.ex`, `lib/gitspace/git/changes.ex`), was Leerzeichen/Sonderzeichen in Pfaden weitgehend robust macht.
- Push nutzt einen expliziten Refspec `HEAD:refs/heads/<branch>` und setzt Upstreams bewusst, statt sich auf `push.default` zu verlassen (`lib/gitspace/git/publish.ex:133-141`).
- Rebase setzt nicht-interaktive Editoren explizit und trennt Konflikt- von Fehlerfällen (`lib/gitspace/git/rebase.ex:15,194-230`).

## Offene Fragen

- Soll eine fehlende/veraltete Rebase-Basis automatisch aus dem Remote-Tracking-Ref neu aufgelöst werden, oder soll der Nutzer sie explizit mit `gitspace base` setzen müssen?
- Sollen Remote-Namen mit `/` überhaupt unterstützt oder bei `repo add`/`set-url` abgelehnt werden?
- Wie soll mit Repository-Dateinamen umgegangen werden, die mit `-` beginnen (Archivierung, Statusausgaben, JSON-Pfade)?

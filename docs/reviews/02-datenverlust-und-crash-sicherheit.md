# Review 02 – Datenverlust & Crash-Sicherheit

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Atomarität von Marker-, Index- und Dateisystemänderungen, Teardown, Rebase-Rollback, Repo-/Bundle-Import, Archivierung, Keep-Refs, Wiederherstellung nach Prozessabbruch.  
**Methode:** Statische Analyse der Schreibpfade und Recovery-Pfade. Keine Fault-Injection-Läufe in dieser Runde.

## Zusammenfassung

Die Sicherheitsphilosophie ist grundsätzlich gut: riskante Worktrees werden vor dem Entfernen unter `<data>/trash` archiviert, Branches nur bei nachweisbarer Erreichbarkeit gelöscht, lokale Repos vor `repo rm` gebundelt, und der Index ist als disposabel gedacht. Die größte Schwachstelle ist die **fehlende Atomarität an mehreren Stellen**: Workspace-Marker werden nicht atomar geschrieben, Teardown löscht den Marker vor dem DB-Update und ignoriert Fehler, und das Rebase-Journal verschluckt Schreibfehler. Ein Absturz oder volles Dateisystem kann dadurch Zustände hinterlassen, die nicht sauber als Erfolg oder Fehler erkennbar sind.

## Befunde

### F-02-03 – Teardown-Entfernung ist über mehrere Schritte nicht atomar

**Schwere:** Mittel/Hoch  
**Orte:** `lib/gitspace/teardown.ex:530-605,682-698,750-800`

Pro Member werden nacheinander Worktree-Verzeichnis entfernt, DB-Membership gelöscht, Checkout ggf. gelöscht und danach der Branch gelöscht. Ein Abbruch dazwischen führt zu:

- Worktree weg, DB-Membership noch da → `doctor reindex` markiert Checkout als missing, Workspace enthält weiterhin ein Geist-Mitglied; Marker wird erst am Ende neu geschrieben.
- Worktree und Membership weg, Branch aber noch da → Branch bleibt erhalten (kein Datenverlust), aber der Benutzer sieht kein „deleted“-Ergebnis; bei `--delete-branch` ist der Zustand unklar.
- Bei mehreren Mitgliedern kann ein Fehler beim Branch-Löschen nach bereits entferntem Worktree einen `:partial`-Status erzeugen, obwohl das Workspace-Tombstone ggf. bereits geschrieben wurde (`finalize/7` wertet `failures` erst danach aus).

**Empfehlung:**
- Schritte als idempotente Recovery-Operationen modellieren: Marker zunächst auf den Zielzustand (z. B. `pending_removal` mit Member-Liste) schreiben, dann physische Schritte ausführen, dann finalisieren; Wiederanlauf kann jeden Zwischenzustand fortsetzen.
- Klar definieren, ob Branch-Löschfehler ein Workspace-Tombstone verhindern oder als Warnung mit erhaltenem Branch gemeldet werden.
- Tests für Abbruch nach jedem Schritt (Worktree entfernt, Membership entfernt, Branch-Löschen fehlgeschlagen).

### F-02-06 – Workspace-Erstellung: Crash zwischen Worktrees und Marker hinterlässt verwaiste Worktrees

**Schwere:** Mittel  
**Orte:** `lib/gitspace/create.ex:1663-1710,1990-2003`

Die Erstellung legt zuerst Worktrees an und schreibt den Marker erst danach (`write_workspace/6`). Das ist für partielle Fehler bewusst ensure-only und ein erneuter Lauf ergänzt fehlende Member. Ein harter Prozessabbruch **vor** dem Marker-Schreiben hinterlässt jedoch Worktrees, die weder im Index noch im Marker stehen. `doctor reindex` findet Worktrees über die Mirrors, aber ohne Marker keinen Workspace; ein erneutes `co`/`workspace new` muss entscheiden, ob es die vorhandenen Verzeichnisse als Konflikt behandelt oder adoptiert. Der Code hat dafür Pfadkonflikt-/Worktree-Prüfungen, aber die Wiederanlauf-Semantik nach Crash ist nicht symmetrisch zu Teardown.

**Empfehlung:**
- Intention vor physischer Aktion persistieren (z. B. temporärer Marker/Journal mit geplanten Membern), oder beim Start/`co` vorhandene valid Worktrees im Zielverzeichnis erkennen und idempotent adoptieren.
- Expliziter Test: Worktrees anlegen, Marker-Schreiben abbrechen, dann `workspace new` erneut ausführen und `doctor`/`reindex` prüfen.

### F-02-09 – `config import` kann Repos ohne Rollback anlegen, wenn Projekte scheitern

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/bundle.ex:460-500`

`execute/3` legt zuerst Repositories an (`create_repos/3`) und danach Projekte (`create_projects/3`). Scheitert die Projektanlage (z. B. ungültiger Name, Pfadkonflikt, Schreibfehler bei `.env`), bleiben die neu angelegten Repositories bestehen; der Fehler wird als `{:error, ...}` (nicht als `:partial` mit Zusammenfassung) gemeldet. Ein erneuter Import ist wegen Idempotenz meist möglich, aber der Zwischenzustand ist für Automatisierung schwer unterscheidbar.

**Empfehlung:**
- Zusammenfassung der bereits angelegten Repos im Fehler mitliefern (`details.created_repos` ist teilweise vorhanden, aber nicht bei Projektfehlern) oder Transaktions-/Rollback-Strategie für neu erzeugte Repos definieren.
- Test: Bundle mit gültigem Repo und ungültigem Projektnamen; Verhalten und Wiederholbarkeit prüfen.

### F-02-10 – Metadaten-Updates: Marker zuerst, DB danach ohne Recovery-Hinweis

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/workspaces.ex:208-285,407-450`

`edit`, `label`, `snooze`, `unsnooze` schreiben zuerst den Marker und aktualisieren danach die SQLite-Daten. Das ist konsistent mit „Marker ist autoritativ“, aber bei einem DB-Fehler nach erfolgreichem Marker-Schreiben wird ein Fehler gemeldet, obwohl der Marker bereits geändert ist; der Hinweis im Fehlerfall suggeriert teils „nothing was changed“ (beim Marker-Schreiben) und die DB bleibt bis zum nächsten Reindex veraltet. Ein `doctor reindex` oder ein klarer Hinweis „Marker geändert, Index muss synchronisiert werden“ wäre hilfreich.

**Empfehlung:**
- Bei DB-Fehler nach Marker-Schreiben eine spezifische Fehlermeldung mit Hinweis auf `gitspace doctor reindex` liefern; optional Marker-Write und DB-Update in einer Recovery-fähigen Reihenfolge mit Journal.
- Test mit DB-Update-Fehler (z. B. geschlossene DB) nach Marker-Schreiben.

## Positiv aufgefallen

- Riskante Member werden vor `workspace rm --force` mit Keep-Ref, `tracked.patch`, `untracked.tar.gz` und `info.json` archiviert (`lib/gitspace/teardown.ex:400-490`).
- Borrowed Links werden vor dem Entfernen gegen ihr erwartetes Ziel geprüft und nicht blind gelöscht (`lib/gitspace/teardown.ex:644-680`).
- Branch-Löschung prüft Default-Branch, andere Worktrees und Erreichbarkeit; `--force` anchort vorher (`lib/gitspace/teardown.ex:310-395,556-635`).
- `Config`, `Projects` und `Trust` schreiben über temporäre Datei + Rename; `Trust` setzt zusätzlich `0600`.
- Lokale Repos werden vor `repo rm` als `git bundle --all` gesichert (`lib/gitspace/repos.ex:972-995`).

## Offene Fragen

- Soll ein Workspace-Marker nach erfolgreichem Write nochmals gelesen/validiert werden, bevor der Index aktualisiert wird?
- Gibt es eine Aufbewahrungsfrist/Automatik für `<data>/trash`, oder wächst das Verzeichnis unbegrenzt?
- Wie soll `workspace rm --force` mit schreibgeschützten Worktrees/Markern umgehen (Fehler vs. Quarantäne)?

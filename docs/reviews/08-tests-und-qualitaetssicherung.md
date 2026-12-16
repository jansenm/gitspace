# Review 08 – Tests & Qualitätssicherung

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Testabdeckung, Fixturen/Isolation, Property-Tests, Fehler-/Crash-/Concurrency-/PTY-/Security-/JSON-Tests, Completion-Tests, Performance-/Regressionsmessungen, CI-Konfiguration.  
**Methode:** Bestandsaufnahme der 41 Testdateien (~9.000 Zeilen, 438 Checks) und Abgleich mit den in den Reviews 01–07 identifizierten Risikobereichen.

## Zusammenfassung

Die Testsuite ist für ein CLI-Werkzeug dieser Größe überdurchschnittlich umfangreich: Sie arbeitet mit **echten Git-Repositories** in Temp-Verzeichnissen (keine Mocks), deckt viele CLI-Pfade inklusive JSON/Exit-Codes ab und enthält Property-Tests für Layout-Regeln. Die größten Lücken liegen genau dort, wo die vorangegangenen Reviews die höchsten Risiken sehen: **Crash-/Fault-Injection**, **echte Parallelität**, **PTY-Interaktion**, **Security-Randfälle (Symlinks, `tar`, Git-Env)**, **Shell-Completion-Integration** und **JSON-Vertrags-/Performance-Regressionstests**.

## Befunde

## Positiv aufgefallen

- Umfangreiche Suite mit **echten Git-Repositories** in Temp-Verzeichnissen statt Mocks (`test/support/fixtures.ex`).
- 41 Testdateien, ~9.000 Zeilen, 438 Checks; klare Trennung von Unit- und CLI-Integrationstests.
- Property-Tests für Layout (`Layout.work_slug/1`, Branch-Ableitung, Pfad-Containment) mit `StreamData`.
- Gute Abdeckung von Rebase/Publish-Konflikt- und Force-Lease-Fällen sowie von Workspace-Removal-Risiken.
- Completion-Cache hat Tests für Snapshot, Korruption und Mutations-Invalidierung.
- `make ci` führt Formatprüfung, Compile mit `--warnings-as-errors`, Tests und Manpage-Lint aus.

## Offene Fragen

- Welche Qualitätsziele gelten (Mindest-Coverage, Muss-Tests für neue Befehle/Flags)?
- Sollen PTY-/Parallelitäts-/Fault-Tests Teil der Standard-CI oder eines separaten Nightly-Laufs werden?
- Wird die Testsuite in naher Zukunft auf >1.000 Tests wachsen? Dann lohnt sich eine Aufteilung in schnelle Unit-Tests und langsame Git-Integrationstests.

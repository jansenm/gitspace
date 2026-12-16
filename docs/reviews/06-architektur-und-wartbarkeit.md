# Review 06 – Architektur & Wartbarkeit

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Modulzuschnitt, Verantwortlichkeiten, Duplikation, toter Code, Fehlerbehandlung, Testbarkeit, statische Analyse, Kopplung an globale Prozesszustände.  
**Methode:** Statische Analyse (Modulgrößen, Aufrufbeziehungen, Duplikate, `mix.exs`/`Makefile`).

## Zusammenfassung

Die grundlegende Trennung zwischen Domänenmodulen (`Gitspace.*`) und CLI-Schicht (`Gitspace.CLI.*`) ist sinnvoll, und `Gitspace.CLI.Spec` als zentrale Befehlsbeschreibung ist ein guter Ansatz. Mit ~27.000 Zeilen Code in 83 Modulen gibt es jedoch einige **sehr große Module mit gemischten Verantwortlichkeiten**, viel duplizierte Metadatenpflege (Spec/Parser/Help/Manpage), wiederholte Target-Helfer und einige Relikte aus der Projektvorlage (u. a. `Gitspace.hello/0`, ungenutztes `CLI.Reindex`). Fehlerbehandlung und globale Zustände erschweren außerdem Tests und eine mögliche Einbettung.

## Befunde

## Positiv aufgefallen

- Klare Trennung von Domänenmodulen und CLI-Modulen; `CLI`-Module sind weitgehend dünne Adapter.
- Planungsfunktionen (z. B. in `Create`/`Teardown`) sind überwiegend seiteneffektarm und gut als Unit-Tests nutzbar.
- Einheitlicher `%Gitspace.Error{}` mit zentraler Exit-Code-Tabelle.
- `Spec` bündelt Befehle/Subcommands/Usage zentral; die kürzlich ergänzten Konsistenztests und `Spec.subcommand_path/2`/`flag_names_for/2` sind gute Bausteine für weitere Automatisierung.
- `Makefile` bietet bereits `build`, `test`, `lint`, `bench`, `install`, `man` und `--warnings-as-errors`.

## Offene Fragen

- Ist gitspace ausschließlich als CLI-Prozess gedacht, oder soll es perspektivisch als Bibliothek/Server (siehe `docs/agent-workspaces.md`) im selben BEAM mehrfach genutzt werden? Davon hängt ab, wie stark globale Zustände zurückgebaut werden müssen.
- Welche Module sollen zuerst aufgeteilt werden (prioritär `create.ex`, `teardown.ex`, `repos.ex`)?
- Sind Dialyzer/Credowillkommen, oder soll die Toolchain bewusst minimal bleiben?

# Review 06 – Architektur & Wartbarkeit

**Stand:** 2026-12-16  
**Status:** Nur offene Findings; bereits behobene Findings wurden entfernt.
**Scope:** Modulzuschnitt, Verantwortlichkeiten, Duplikation, toter Code, Fehlerbehandlung, Testbarkeit, statische Analyse, Kopplung an globale Prozesszustände.  
**Methode:** Statische Analyse (Modulgrößen, Aufrufbeziehungen, Duplikate, `mix.exs`/`Makefile`).

## Zusammenfassung

Die grundlegende Trennung zwischen Domänenmodulen (`Gitspace.*`) und CLI-Schicht (`Gitspace.CLI.*`) ist sinnvoll, und `Gitspace.CLI.Spec` als zentrale Befehlsbeschreibung ist ein guter Ansatz. Mit ~27.000 Zeilen Code in 83 Modulen gibt es jedoch einige **sehr große Module mit gemischten Verantwortlichkeiten**, viel duplizierte Metadatenpflege (Spec/Parser/Help/Manpage), wiederholte Target-Helfer und einige Relikte aus der Projektvorlage (u. a. `Gitspace.hello/0`, ungenutztes `CLI.Reindex`). Fehlerbehandlung und globale Zustände erschweren außerdem Tests und eine mögliche Einbettung.

## Befunde

### F-06-01 – Toter Code und Projektvorlagen-Reste

**Schwere:** Niedrig/Mittel  
**Orte:** `lib/gitspace.ex:1-18`, `lib/gitspace/cli/reindex.ex:1-59`, `lib/gitspace/application.ex:1-29`

- `Gitspace.hello/0` inklusive Doc-Beispiel ist ungenutzter Mix-Generator-Boilerplate.
- `Gitspace.CLI.Reindex` wird nirgends dispatchelt oder referenziert (der Befehl ist `doctor reindex`); das Modul ist toter Code und kann bei Refactorings verwirren (z. B. denkt man, `gitspace reindex` existiere noch).
- `application.ex` enthält noch die Supervisor-Kommentare aus der Vorlage und startet im Burrito-Fall direkt `Gitspace.CLI.main/1` (inkl. `System.halt/1`) aus `Application.start/2` heraus. Das koppelt Release-Entrypoint und OTP-Start und erschwert Tests/Einbettung.

**Empfehlung:**
- `Gitspace.hello/0` und `CLI.Reindex` löschen; falls eine Legacy-Alias-Funktion gewünscht ist, explizit dokumentieren und testen.
- Burrito-Entrypoint in ein eigenes Modul (z. B. `Gitspace.Burrito.main/1`) verschieben; `Application.start/2` schlank halten.

### F-06-02 – Sehr große Module mit gemischten Verantwortlichkeiten

**Schwere:** Mittel  
**Orte (Zeilenstand):**
- `lib/gitspace/create.ex` (~2.239)
- `lib/gitspace/repos.ex` (~1.943)
- `lib/gitspace/cli/spec.ex` (~1.346)
- `lib/gitspace/cli/workspace.ex` (~1.038)
- `lib/gitspace/teardown.ex` (~998)
- `lib/gitspace/tasks.ex` (~933)
- `lib/gitspace/cli/inventory.ex` (~834)
- `lib/gitspace/cli/rebase.ex` (~752)

Diese Module bündeln jeweils Planung, Validierung, Git-/Dateisystem-/DB-Ausführung, Recovery, Formatierung und teils CLI-Parsing. Besonders `create.ex` und `teardown.ex` sind sicherheitskritisch und enthalten viele Zustandsübergänge, die in einer Datei schwer zu überblicken und gezielt zu testen sind.

**Empfehlung:**
- Fachliche Schnitte entlang von Phasen: z. B. `Create.Plan`, `Create.Execute`, `Create.Marker`, `Create.Setup`; `Teardown.Plan`, `Teardown.Archive`, `Teardown.Remove`, `Teardown.Recovery`; `Repos.Store`/`Repos.Alias`.
- Reine Planungsfunktionen von IO/Git/DB trennen, damit Zustandsübergänge als Unit-/Property-Tests ohne echte Repos prüfbar sind (viele Plan-Funktionen sind bereits fast rein – das ist eine gute Basis).
- Renderer aus `cli/workspace.ex`, `cli/inventory.ex` etc. in eigene `Render`-Module verschieben.

### F-06-03 – `Spec` ist noch keine echte Single Source für Parser, Help und Completion

**Schwere:** Mittel  
**Orte:** `lib/gitspace/cli/spec.ex`, `lib/gitspace/cli/*.ex` (`strict/0`, `help`-Strings), `lib/gitspace/cli.ex` (`command_help`), `man/gitspace.1`, `lib/gitspace/cli/completion.ex`

Die letzten UI-Fixes haben die sichtbarsten Abweichungen beseitigt, aber strukturell existieren weiterhin vier manuell gepflegte Darstellungen derselben Oberfläche:

1. `Spec` (Namen, Subcommands, Usage, Flags),
2. `OptionParser`-`strict`-Listen in jedem Command-Modul,
3. Help-Prosa in `command_help/1` bzw. `help/0` der Module,
4. Completion-Logik und Manpage.

Beispiele für Rest-Risiko: neue Flags müssen an mehreren Stellen ergänzt werden; negative Flags (`--no-*`) werden in `Spec` deklariert, aber im Parser über OptionParser-Negation auf positive Keys abgebildet; Prosa-Help wird nicht aus `Spec` generiert. Ein mechanischer Abgleich fehlt weiterhin.

**Empfehlung:**
- Parser-Optionen aus `Spec` generieren (oder `Spec` aus zentralen Flag-Definitionen mit Typ/Alias/Negation/Kurzbeschreibung ableiten); Help-Usage und Completion daraus rendern.
- Mindestens einen Konsistenztest einführen, der für jeden Befehl/Subcommand prüft: Spec-Flags ↔ akzeptierte Parser-Optionen ↔ in Help/Manpage erwähnte Flags.
- Prosa-Erklärungen dürfen ergänzend bleiben, aber die `USAGE`-Zeilen nur aus einer Quelle erzeugen.

### F-06-04 – Wiederholte Target-/Namens-Helfer in vielen CLI-Modulen

**Schwere:** Mittel  
**Orte:** `lib/gitspace/cli/base.ex:93-108`, `lib/gitspace/cli/push.ex:182`, `lib/gitspace/cli/rebase.ex:326-341`, `lib/gitspace/cli/exec.ex:184-193`, `lib/gitspace/cli/log.ex:116-117`, `lib/gitspace/cli/tasks_command.ex:106-109`

Mehrere Module definieren quasi identische private Helfer (`member_name/1`, `repo_name/1`, `repository/1`, `member_names/1`). Die Auflösung von `checkout.repository` vs. `repository_id` wird kopiert; unterschiedliche Fallbacks (z. B. `Path.basename` vs. Repo-Slug) können zu abweichenden Handles in Ausgaben und Fehlermeldungen führen.

**Empfehlung:**
- Gemeinsame Helfer in `Gitspace.Targets` oder `Gitspace.CLI.Targets` zentralisieren (`member_handle/2`, `repo_alias/1`, `repository_of/1`), inklusive Tests für fehlende/ungeladene Beziehungen.
- `cli/target.ex` als schmale Projektion einführen, die von allen Commands genutzt wird.

### F-06-05 – Globale Prozesszustände und schwer testbare Kopplungen

**Schwere:** Mittel  
**Orte:** `lib/gitspace/cli.ex:48-52`, `lib/gitspace/git.ex:55-57`, `lib/gitspace/env.ex:458`, `lib/gitspace/projects.ex:133`, `lib/gitspace/workspaces.ex:156`, `lib/gitspace/index.ex:140-150`

- `Application.put_env(:gitspace, :verbose, ...)` in `CLI.run/2` und `Application.get_env` in `Git.run/2` koppeln die Git-Ausgabe an globalen BEAM-Zustand; parallele In-Process-Aufrufe würden sich gegenseitig beeinflussen.
- `System.get_env` wird in `Env`, `Config`, `Completion`, `Output` direkt gelesen; Tests müssen globale Env-Variablen setzen/zurücksetzen.
- `File.cwd!` als Default in `Git.run/2`, `Projects.current/2`, `Workspaces.current/2` erschwert Tests mit explizitem Kontext.
- `Index.start_repo/2` startet ein global benanntes Ecto-Repo (`Gitspace.Repo`) mit festem Namen; mehrere Konfigurationen/parallele Aufrufe im selben BEAM sind nicht vorgesehen, obwohl Moduldocs eine Einbettung andeuten.

**Empfehlung:**
- Einen expliziten `Context`/`Runtime`-Struct (cwd, env, verbose, config, data_dir, repo/DB-Handle) durchreichen oder mindestens `verbose`/`cwd` als Funktionsoptionen statt Application-Env/Dateisystem-Defaults verwenden.
- Für Tests/Embedding optionale Repo-Instanzen oder einen konfigurierbaren Repo-Start vorsehen; `System.get_env` in einer kleinen `Gitspace.EnvSource`-Abstraktion kapseln.

### F-06-06 – Inkonsistente Fehlerbehandlung und verstreute Bang-Aufrufe/Rescues

**Schwere:** Mittel  
**Orte:** quer durch `lib/gitspace` (39 `rescue`-Blöcke), Beispiele:
- `lib/gitspace/index.ex:104` (`{:ok, workspace_result} = Workspaces.reindex(config)` – Match-Crash bei Fehler),
- `lib/gitspace/teardown.ex:751` (`_ = File.rm(...)`),
- `lib/gitspace/repos.ex:949-950` (`Repo.delete`/`File.rm_rf!`),
- `lib/gitspace/cli/bundle.ex` (mehrere `rescue` in Dateischreibfunktionen),
- `lib/gitspace/rebase_journal.ex:31-46` (Fehler werden zu `:ok`).

Es mischen sich `{:ok, ...} | {:error, %Error{}}`, rohe `{:error, reason}` und Exceptions (`File.write!`, `File.mkdir_p!`, `raise`). Teilweise werden Fehler in `rescue` in generische `:error`-Codes mit `Exception.message` umgewandelt, wodurch die fachliche Fehlerklasse/Exit-Code verloren geht.

**Empfehlung:**
- Einheitliche Result-Typen für alle Domänenfunktionen; Bang-Funktionen nur in klar gekapselten „write“-Helfern mit sauberem Mapping auf `%Error{}`.
- Keine Fehler still verwerfen (`_ =`), mindestens loggen/als Detail zurückgeben; `match`-Crashes durch `with`/`case` ersetzen.
- Property-/Fault-Tests für die kritischen Schreibpfade (siehe Reviews 02/03).

### F-06-07 – Keine statische Analyse/Coverage im Standard-CI

**Schwere:** Niedrig/Mittel  
**Orte:** `Makefile:lint/ci`, `mix.exs`, Repository-Wurzel (keine `.github`/CI-Konfiguration sichtbar)

`make lint` prüft nur Formatierung und `--warnings-as-errors`; Dialyzer, Credo, Coverage und eine Prüfung auf ungenutzte/dead Code-Pfade fehlen. Bei 274 `@spec`-Angaben und ~410 Funktionsdefinitionen plus vieler Pattern-Matches auf Maps/Structs wäre Dialyzer hilfreich, um Typfehler wie falsche Keyword-/Map-Muster oder unvollständige Rückgaben zu finden.

**Empfehlung:**
- `dialyzer` (PLT gecacht), `credo` (mindestens konservative Checks) und `mix test --cover` optional in `make check`/CI aufnehmen.
- Unbenutzte öffentliche Funktionen (z. B. `hello/0`, `CLI.Reindex`) über Compiler-Warnungen/`mix xref unreachable` prüfen.
- Eine kleine CI-Datei (oder dokumentierter CI-Aufruf) für reproduzierbare Läufe.

### F-06-08 – Namens- und Strukturkognitive Reibungspunkte

**Schwere:** Niedrig  
**Orte:** `lib/gitspace/repo.ex`, `lib/gitspace/repos.ex`, `lib/gitspace/projects.ex`, `lib/gitspace/cli/inventory.ex`, `lib/gitspace/index/workspace.ex`

- `Gitspace.Repo` ist das Ecto-Repo (SQLite), `Gitspace.Repos` ist die Domänenlogik für registrierte Repositories; die Namen sind leicht zu verwechseln.
- `Gitspace.Projects` enthält das Struct `%Gitspace.Projects{}` (Plural) und die Modul-Funktionen; `Workspaces` analog.
- `Gitspace.CLI.Inventory` wird in `CLI.Workspace` als `CoreInventory` aliast, während `Gitspace.Inventory` existiert; das erschwert das Lesen.

**Empfehlung:**
- Optional umbenennen (`Gitspace.EctoRepo`/`Gitspace.DB`, `Gitspace.Project` als Struct, `Gitspace.ProjectStore`), oder mindestens im Moduldoc-Hinweis klarstellen; keine große Umbenennung nötig, wenn Dokumentation/Konventionen es auffangen.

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

# Troubleshooting and diagnosis

Use this runbook for symptoms, safe diagnosis and recovery. Gitspace has no
background daemon and writes no log file: diagnostics go to stderr and stdout,
and git argv is shown with `--verbose`/`-v` on non-list commands or explicitly with `--trace`/`--trace-git` (or `GITSPACE_TRACE`/`GITSPACE_TRACE_GIT`). Start with the read-only checks and
only run repair commands after reviewing their effects.

## Doctor commands

| Command | Writes? | What it does |
|---|---|---|
| `gitspace doctor` / `gitspace doctor check` | no | runs all read-only checks and prints a summary (`ok`, `warn`, `fail`) |
| `gitspace doctor fix` | **yes** | repairs mirrors, paths and keep refs; prunes stale worktree metadata; registers missing mirrors. There is no `--dry-run`; review `doctor check --json` first. |
| `gitspace doctor reindex` | **yes** | walks mirrors and workspace markers, rebuilds the disposable SQLite index and marks missing checkouts; safe to repeat, but can change cached state and issue warnings for invalid markers |
| `gitspace doctor debug` (or `--json`) | no | prints gitspace version, source branch/commit/build time and Elixir/OTP versions for bug reports |
| `gitspace doctor keep ls` / `prune` | `prune` writes | lists/prunes refs under `refs/gitspace/keep/...` in mirrors |

`doctor` reports each check with status:

- `ok` — passed.
- `warn` — suspicious but not blocking (for example a missing mirror metadata
  entry, stale marker, or orphaned state that needs review).
- `fail` — a required condition is broken (for example git missing/too old,
  unwritable data paths, invalid index/schema, missing project path or unhealthy
  mirror). `ready` in `--json` is true only when `summary.fail == 0`.

The checks cover: `git` (available and minimum version), `paths` (data/projects/
repos exist and are writable), `index` (SQLite health/schema), `repositories`
(registered rows, aliases, paths), `mirrors` (bare mirror presence and identity),
`checkouts` (indexed checkouts and worktree paths), `workspaces` (markers vs
index), `keep` (keep refs) and `sync` (file-sync roots).

## Common symptoms and safe recovery

| Symptom | Diagnose | Safe recovery |
|---|---|---|
| `cannot open the index` / `database is locked` | `gitspace doctor check --json`; check for another running gitspace process and `<data>/.gitspace.lock` / `.index-migrate.lock` | wait for the other process; stale locks are detected by dead PID; `gitspace doctor reindex` rebuilds the disposable index if the DB is corrupt |
| `not configured` / invalid config | `gitspace config --json`, inspect `config.toml` | fix schema/file paths; `GITSPACE_CONFIG` selects an alternate file; `gitspace setup` recreates a config |
| missing or renamed checkout/workspace after moving directories | `gitspace doctor check --json`, `gitspace ls --json` | restore paths to their recorded locations, then `gitspace doctor reindex`; external checkouts need `scan`/`link` if unlinked |
| missing mirror / mirror hash mismatch | `gitspace doctor check --json` | restore the mirror from backup; `gitspace doctor fix` registers discoverable mirrors; local repositories may have a bundle under `<data>/trash/repos/` |
| invalid/corrupt marker | `gitspace doctor check --json`; `gitspace marker` errors mention the `.gitspace.json` path | inspect the marker and recover from `<data>/trash/workspaces/...` if available; `doctor reindex` reports invalid markers without inventing data |
| hook/task refused as not trusted | `gitspace hooks ls <workspace>` / `gitspace tasks ls <workspace>` | review the code/path/hash shown by `hooks allow` / `tasks allow`; trust with `--yes` or interactive confirmation; changed content requires re-approval |
| branch occupied / path conflict | error message includes branch and path; `gitspace ls --json` | choose another branch/topic, `--detach`, or remove/move the conflicting worktree; never delete a directory you did not inspect |
| rebase conflict or interrupted rebase | `gitspace status <checkout>`, `gitspace doctor check` | resolve/add files and run `gitspace rebase --continue <target>`, or `gitspace rebase --abort --yes <target>` to restore the recorded pre-rebase head |
| interrupted `workspace rm` | `gitspace doctor check --json`; check `<data>/teardown/` | re-run the same `gitspace workspace rm ...`; the teardown journal resumes pending cleanup idempotently |
| JSON output rejected for shell/env/config export | help for that command | use `exec --json`/`env --values --json` or `--output FILE`; see `docs/json-contract.md` |
| interactive prompt does not appear | `GITSPACE_NO_PROMPT=1` is set or stdin is not a TTY | pass `--yes` or run in a terminal; `--json` never prompts and returns `confirmation_required` (exit 6) |
| stale/unknown status shown (`?`) | `gitspace ls --refresh` or `gitspace status <target> --refresh` | refresh recomputes git status without fetching; `repo fetch` invalidates the cache |

`doctor fix` and `doctor reindex` are writing repairs: back up durable data first
(see `docs/operations.md`). If a repair fails, do not delete markers/mirrors
blindly; collect the diagnostics below.

## Bug report diagnostics

There is no log file. For a report, include:

```sh
gitspace --version
gitspace doctor debug --json
gitspace doctor check --json
uname -a
```

Add the exact command, exit code, stdout/stderr (use `--verbose` or `--trace-git` for git argv),
and any relevant marker/error JSON with secrets redacted (never attach
`.env.secrets`, `.env.local`, or env/secret `--values --json` output). If the BEAM
crashed, include `erl_crash.dump` if present. For lock/teardown/rebase issues
also note whether `<data>/.gitspace.lock`, `<data>/teardown/` or
`<data>/rebase.json` exist.

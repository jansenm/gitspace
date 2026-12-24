# Development and maintainer notes

This file collects architecture notes, build decisions, packaging caveats and benchmarks for
maintainers. User-facing usage, configuration, operations and troubleshooting live in the
README, `man/gitspace.1` and the other `docs/*.md` files.

## Build, test and quality gates

```sh
make compile       # mix compile --warnings-as-errors
make build         # standalone binary (run make clean separately)
make test          # full ExUnit suite (includes :slow and :integration tests)
make test-fast     # fast unit suite (excludes :slow and :integration tags)
make cover         # full test suite with 70% line coverage threshold
make lint          # format check + warnings-as-errors
make ci            # lint, coverage tests, manpage check
make man           # lint/render man/gitspace.1
```

CI runs `make ci` (see `.github/workflows/ci.yml`). PTY/OS-process concurrency tests carry
`:integration`, and the synthetic large-inventory latency regression test carries `:slow`;
`make test-fast` skips both tags for quick local feedback. `make bench-cli` also measures a
configurable synthetic checkout set (`GITSPACE_BENCH_CHECKOUTS`, default 100).

## Decisions

- **Subprocess:** `Exile` (`stderr: :consume`) because it keeps stdout and stderr separate.
  `MuonTrap` cannot capture both simultaneously.
- **Environment:** `env -u …` per invocation, not mutating the VM environment. Exile inherits
  the parent env and cannot unset; `env -u` is the per-call boundary.
- **Mirror refspec:** `+refs/heads/*:refs/remotes/origin/*`. `git clone --bare` writes no
  refspec on git 2.56.
- **Untracked archive:** system `tar` for Linux v1. `:erl_tar.create/3` does not honour
  `{:cwd, …}` for creation.
- **Config:** TOML via `toml_elixir ~> 3.3`.
- **Index:** `ecto_sqlite3` + `exqlite`, pool size 1, WAL, migrations on demand.
- **Recovery:** the SQLite index is disposable; mirrors are rediscovered from
  `<data>/repos/*.git`, `remotes.txt` is rebuilt from the mirrors, projects from
  `<data>/projects.toml`, and workspaces from `<project>/<topic>/.gitspace.json` markers
  (workspace names are `project@topic`).
- **Checkout paths:** the workspace marker is authoritative. Project paths and topic names are
  chosen at creation and never re-derived; alias changes never move an existing checkout.
- **Reindex:** worktree status reads run in parallel and are written in one SQLite
  transaction per repository; vanished checkouts are marked missing with a single batch update.
  `doctor check` inspects repositories concurrently.
- **Status cache:** 1 h TTL. `ls` and the inbox read the cache; `status --refresh` computes.
  The first view refreshes up to `status.initial_refresh_limit` (default 20) checkouts that
  have never been measured; the rest show stale/unknown until `--refresh`.
- **Creation:** ensure-only and marker-first for recovery. Worktrees are created before the
  marker is written; a partial run leaves only successful members, so a re-run completes it.
- **Refs:** local branch → remote branch → tag → commit. Branch identity is per mirror, so
  `main` in one repository never blocks `main` in another.
- **TTY detection:** read the stdin device (`/proc/self/fd/0`) for prompts and stdout
  (`/proc/self/fd/1`) for colour. `:io.columns()` returns `:enotsup` in release-style
  stdin even under a PTY. `GITSPACE_NO_PROMPT=1` forces prompts off without disabling colour.
- **CLI renderers:** text formatting for inventory, workspace and rebase lives in
  `Gitspace.CLI.Render.*`; command modules keep argument parsing, target resolution and
  orchestration. New large CLI commands should follow the same split.
- **Test isolation:** `Gitspace.IndexCase` snapshots the process environment,
  application environment and working directory per test and restores them in
  `on_exit`, even when a test fails. Tests that need a different environment
  or cwd process-locally can use `EnvSource.with/2`.
- **Process context:** the CLI is process-oriented. Git verbose tracing is
  process-local (`Git.with_verbose/2`), environment/cwd lookups go through
  `Gitspace.EnvSource` (overridable per process for tests), and `Index`
  intentionally owns one global `Gitspace.Repo` per BEAM. Multiple isolated
  configurations need separate OS processes.
- **Git floor:** 2.42 (`worktree add --orphan` for local repositories).
- **Packaging:** `mix release` + Burrito 1.5.0 with the host glibc ERTS.

## Startup budget

The CLI is a one-shot BEAM process; startup and completion latency are part of the user
experience.

- `gitspace --version`, `help` and a completion cache hit must not read `config.toml`, start
  the SQLite index or scan repositories. Target: well under 1.0 s including BEAM start on the
  reference machine.
- A full warm `ls` or completion cache miss should stay below ~1.5 s on the reference machine;
  the completion cache is what keeps repeated Tab presses fast.
- `make bench-cli` reports in-process timings for `--version`, `help`, completion cold and
  completion cache hit; `make bench` covers the Git/worktree operations. The existing Burrito
  measurements below provide the cold-start reference (payload extraction is the dominant
  cost).

## Burrito caveats — do not “fix” these casually

1. **Keep `skip_nifs: true`.** Burrito treats every Linux target as a cross-build and
   recompiles NIF deps with `zig cc … -shared`. Exile's `spawner` is an executable and is
   corrupted by `-shared` (entry point `0x0`, segfault on every spawn).
2. **Use the exact running ERTS, not the OTP root.** The host has several `erts-*` versions;
   Burrito picks the first. The target sets:

   ```elixir
   custom_erts:
     System.get_env("GITSPACE_ERTS") ||
       Path.join(to_string(:code.root_dir()), "erts-#{:erlang.system_info(:version)}")
   ```

   This bundles glibc ERTS so `exqlite`'s NIF loads. Burrito's musl ERTS fails with
   `__memmove_chk: symbol not found`. The binary is native-Linux portable, not Alpine/musl
   portable.
3. **Burrito caches the extracted payload by app version.** Replacing the binary while
   keeping `version: "0.1.0"` keeps running the old extracted payload under
   `$XDG_DATA_HOME/.burrito/gitspace_erts-*_<version>`. Bump `version` in `mix.exs` for each
   packaged build, or remove that directory after replacing the binary.

Binary: **7.1 MB**, cold start 1.58 s (payload extraction), warm `ls` 0.60 s, warm `co` 0.64 s,
warm `doctor` 1.37 s.

## Benchmarks

Synthetic (200 files, overhead only): mirror 33 ms, `co` 6.7 ms, `worktree list` 2.7 ms,
status (20) 61.6 ms.

`rust/opencode` (582 MB `.git`, 8,816 tracked files, local-path remote):

| Operation | Time |
|---|---|
| mirror init + fetch | 18.9 s |
| `co` (first worktree) | 1.0 s |
| `co` (second worktree) | 1.2 s |
| `worktree list` (2) | 4.2 ms |
| `status` (2 checkouts) | 480 ms |

`status` is ~240 ms per checkout on that repository, which is why the cache is mandatory.

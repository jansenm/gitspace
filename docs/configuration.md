# Configuration and environment reference

Gitspace reads TOML configuration from `$XDG_CONFIG_HOME/gitspace/config.toml`
(default `~/.config/gitspace/config.toml`) or `$GITSPACE_CONFIG`. Precedence is
environment override > config file > built-in default. `gitspace config --json`
shows effective values and whether each comes from `file`, `env`, `default` or
`unset`; `gitspace config set KEY VALUE` writes the file only and reports when an
environment override still wins.

All files use `schema_version = 1`; unsupported schemas are rejected with an
`invalid_config` / `unsupported schema` error rather than silently migrated.

## Configuration keys

| Key | Type | Default | Meaning / notes |
|---|---|---|---|
| `paths.data` | absolute path | `$XDG_DATA_HOME/gitspace` (fallback `~/.local/share/gitspace`) | durable data: `projects.toml`, mirrors, `trust.json`, trash, journals; env override `GITSPACE_DATA` |
| `projects.root` | absolute path | `~/work` | parent directory for project/workspace directories; env overrides `GITSPACE_PROJECTS_ROOT` (legacy `GITSPACE_CHECKOUTS`); file-sync roots are refused unless forced |
| `branch.template` | string | `feature/{topic}` | branch name template; placeholders `{topic}` and legacy `{work}`; validated with git branch rules |
| `git.minimum_version` | string | `2.42` | minimum git version checked by `doctor` and operations requiring `worktree add --orphan` |
| `status.max_age_seconds` | positive integer | `3600` | status cache TTL; stale rows show `?`/stale until refreshed |
| `status.initial_refresh_limit` | positive integer | `20` | maximum unknown checkouts refreshed on the first inbox/status view; remaining count is shown |
| `log.max_commits` | positive integer | `10` | default per-side limit for `gitspace log`; `--limit N` / `--all` override |
| `fetch.prune` | boolean | `true` | default prune behavior for fetch (also `--prune` / `--no-prune`) |
| `env.inherit_process` | boolean | `true` | whether hooks, tasks, `exec`, `run` and `shell` inherit the process environment as lowest env layer; `false` passes only resolved dotenv/context values (explicit nil overrides remove parent variables). Direnv always inherits the parent shell environment and does not emulate `false`. |
| `direnv.enabled` | boolean | `false` | opt-in: write topic-level generated `.envrc` files by default when creating a workspace; CLI prints the `direnv allow` hint and existing workspaces are refreshed with `gitspace direnv --write` |
| `hooks.auto` | enum `manual`, `trusted-refs`, `always` | `trusted-refs` | automatic setup hook policy |
| `hooks.ref` | enum `head`, `base` | `head` | which ref is checked against `hooks.trusted_refs` for auto-run |
| `hooks.trusted_refs` | comma-separated glob list | `main,release/*` | refs considered trusted for automatic hooks; hooks still need a trusted content hash |
| `hooks.destroy` | enum `manual`, `trusted-refs`, `always` | `manual` | destroy-hook policy; `workspace rm --destroy` runs destroy hooks explicitly |

Boolean keys accept `true`/`false` via `gitspace config set` (case-insensitive);
enum and path/number values are validated before writing.

## Environment variables

### User-facing

| Variable | Meaning |
|---|---|
| `GITSPACE_CONFIG` | alternate `config.toml` path |
| `GITSPACE_DATA` | override `paths.data` |
| `GITSPACE_PROJECTS_ROOT` | override `projects.root` |
| `GITSPACE_CHECKOUTS` | legacy alias for `GITSPACE_PROJECTS_ROOT` (lowest precedence; still shown as env override) |
| `GITSPACE_LOCK_TIMEOUT` | milliseconds to wait for the cross-process mutation lock (default `10000`, `0` fails immediately; negative/non-numeric falls back to default) |
| `GITSPACE_NO_PROMPT` | `1`, `true` or `yes` disables interactive prompts/confirmation and forces non-interactive errors; does not disable colour |
| `GITSPACE_TRACE`, `GITSPACE_TRACE_GIT` | `1`, `true` or `yes` enables git-command tracing on stderr (same as `--trace` / `--trace-git`) |
| `VISUAL`, `EDITOR` | editor for `project env|secret edit` and `workspace env edit`; fallback `vi`; requires a TTY |
| `SHELL` | default shell executable for `gitspace shell`; fallback `/bin/sh` |
| `XDG_CONFIG_HOME`, `XDG_DATA_HOME` | standard XDG base directories for config/data defaults |

### Reserved/context variables set by gitspace

Dotenv files cannot assign `GITSPACE_*` variables. Gitspace injects these into
child environments for resolved targets:

- `GITSPACE_PROJECT`, `GITSPACE_TOPIC`, `GITSPACE_WORKSPACE`, `GITSPACE_MEMBER`,
  `GITSPACE_REPO`, `GITSPACE_BRANCH`, `GITSPACE_PATH`,
  `GITSPACE_PROJECT_PATH`, `GITSPACE_WORKSPACE_PATH`, `GITSPACE_CONFIG_REPO`,
  `GITSPACE_IDENTITY`, `GITSPACE_BASE`, `GITSPACE_ID`, `GITSPACE_LABELS`,
  `GITSPACE_ROLE`
  (`GITSPACE_CONFIG_REPO` is the absolute checkout path of the workspace's
  dedicated config repository; absent when the project has none or for a
  project target; `GITSPACE_LABELS` is the sorted JSON array string and
  `GITSPACE_ROLE` the first sorted `role:<value>` label, both omitted for
  project targets; labels is `[]` for a workspace without labels)
- Hooks add `GITSPACE_HOOK`, `GITSPACE_HOOK_REPO`, `GITSPACE_HOOK_PATH`
- `gitspace exec` adds `GITSPACE_COMMAND`

The value of an existing context variable is available for dotenv interpolation
(`${GITSPACE_PROJECT}` etc.); process interpolation is limited to an allowlisted
set (`PATH`, `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `LANG`, `TERM`, `LC_*`,
`XDG_*`) plus earlier dotenv layers.

### Build/internal variables (not needed for normal use)

| Variable | Used by |
|---|---|
| `__BURRITO` | release wrapper signal: starts the CLI entrypoint from `Gitspace.Application` |
| `GITSPACE_ERTS` | `make build`/`make burrito` build: override the ERTS directory bundled by Burrito |
| `GITSPACE_BENCH_REPO`, `GITSPACE_BENCH_WORKTREES`, `GITSPACE_BENCH_DIR` | `make bench` / `bench/bench.exs` inputs |
| `LC_ALL`, `GIT_TERMINAL_PROMPT`, `GIT_PAGER`, `GIT_OPTIONAL_LOCKS` | set by gitspace when invoking git (scrubbed/controlled per call) |

The canonical `config set` key list is available in `gitspace help config` and
`Gitspace.CLI.Config.keys/0`; completion and tests use the same list.


Projects can name a dedicated `config_repo` (remote key) in `projects.toml`; the CLI manages it
with `gitspace project config-repo`. It is checked out as a workspace member with role
`config` and provides workspace-wide hooks and tasks for the other members.


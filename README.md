# gitspace

A workspace-centric git checkout manager. It manages bare mirrors, project definitions and
on-disk workspaces with owned git worktrees and borrowed checkouts, and covers the full
day-to-day lifecycle: creation, inventory, hooks and tasks, publishing/rebase, explicit
pruning/teardown with archival safety, and recovery from git and workspace markers.

Further documentation:

- `man/gitspace.1` — command reference (installed by `make install`)
- `docs/configuration.md` — configuration keys and environment variables
- `docs/operations.md` — durable data, backup/restore, upgrade and trash retention
- `docs/troubleshooting.md` — diagnosis and safe recovery
- `docs/json-contract.md` — machine-readable `--json` field contract
- `docs/development.md` — build, test, architecture and release notes for maintainers
- `docs/agent-workspaces.md` — future ideas, not a commitment

## What works

| Area | Commands |
|---|---|
| Creation | `checkout` (`co`), `workspace new|add|setup|destroy|label|edit|snooze|unsnooze|rm`, `workspace manifest`, `workspace env edit|ls|path`, `project new|edit|add|remove|rm|ls`, `project env|secret edit|ls|path`, `repo init|import|add` |
| Work and automation | `exec`, `run`, `tasks init|ls|allow|revoke`, `hooks ls|allow|revoke`, `config list|get|set|export|import` |
| Setup and health | `setup`, `doctor check|fix|reindex|debug`, `doctor keep ls|prune` |
| Completion | `completion bash|zsh|fish` |
| Mirrors | `fetch [target...]`, `repo init`, `repo import`, `repo add`, `repo ls`, `repo branches`, `repo fetch <repo\|project>\|--all`, `repo alias`, `repo set-url`, `repo rm` |
| Discovery | `scan` (read-only), `link`, `unlink` |
| Inventory | `gitspace`, `ls`, `show`, `status`, `path`, `env`, `shell`, `direnv`, `log` |
| Publishing | `push`, `rebase`, `base` |
| Recovery | `doctor reindex` — rediscover mirrors from disk, rebuild workspaces from markers; `workspace rm` with trash archives, keep refs and branch safety |
| Machine surface | `--json` envelope on almost every command, exit codes 0–7, `--verbose`/`-v` prints git argv for non-list commands (list views use `-v`/`-vv` for output detail); `--trace`/`--trace-git` explicitly traces git commands; contract in `docs/json-contract.md` |

`--json` emits the standard envelope on every command except `shell`, `env --shell`
(which stream or print shell code; use `exec --json` / `env --values --json`) and
`config export` (which already emits the raw versioned bundle JSON; use `--output FILE`
or redirect stdout). Those exceptions return a usage error (exit 2) when combined with
`--json` and are listed by `gitspace help` and `gitspace help <command>`.

611 checks (607 tests, 4 properties) in ~207 s.

## Commands

The Makefile wraps the common work; `make help` lists everything.

```sh
make compile       # mix compile --warnings-as-errors (dev/test)
make build         # standalone binary (prod Burrito release; run make clean separately)
make test          # test suite
make lint          # format check + warnings-as-errors
make cover         # full test suite with line-coverage threshold (70%)
make ci            # lint, tests with coverage, manpage check
make man           # lint and render man/gitspace.1
make clean         # remove all build results (_build, burrito_out, coverage/docs)
make burrito       # alias for build

make run ARGS=doctor
make bench         # synthetic benchmark
make bench BENCH_REPO=/path/to/repo BENCH_WORKTREES=2 BENCH_DIR=/data/tmp/gitspace-bench

make install       # binary, gsp alias and manpage under ~/.local (PREFIX defaults to $HOME/.local)
make uninstall     # remove the installed binary, alias and manpage
make install-man   # manpage only
make install DESTDIR=/tmp/stage PREFIX=/usr/local
```

`make install` builds the standalone binary automatically when it is missing and installs
under `$(PREFIX)` (default `$(HOME)/.local`), so no root privileges are needed:
`~/.local/bin/gitspace`, `~/.local/bin/gsp` and `~/.local/share/man/man1/gitspace.1`.
`make uninstall` removes those installed files, and leaves configuration, mirrors,
workspaces and trust data untouched. `make install` replaces the binary atomically and both
targets refresh Burrito's extracted payload cache (`scripts/burrito-cache.sh` resolves the
cache via Burrito's `maintenance directory` and atomically replaces it) so the installed
wrapper runs the just-built release rather than an older extracted payload. If a gitspace
process is currently running from that cache (for example `gitspace run install` itself),
cleanup is deferred until it exits. The same four local lifecycle targets are exposed as
Gitspace tasks in `.gitspace/tasks.toml` (`gitspace run build|install|clean|uninstall`).

The full reference is in `man/gitspace.1`; `make install` installs it as `gitspace(1)` under
`$(MANPREFIX)/man1`.

First run:

```sh
gitspace setup --data ~/.local/share/gitspace --projects /data/work
gitspace config
gitspace repo add git@github.com:org/repo.git
gitspace repo ls
gitspace project new api --repo api
gitspace co api@main --topic dev
gitspace co api@main --topic JENKINS-123
gitspace project new webapp --repo api --repo web
gitspace co webapp@main --topic JENKINS-123 --only api,web
gitspace status webapp@JENKINS-123
gitspace scan ~/src
gitspace link ~/src/old-api
gitspace
gitspace ls --repo repo
gitspace status <workspace>
gitspace doctor
gitspace completion bash
```

Configuration is TOML at `$XDG_CONFIG_HOME/gitspace/config.toml` (or `GITSPACE_CONFIG`).
`GITSPACE_DATA` and `GITSPACE_PROJECTS_ROOT` override the paths. The index is
`<data>/index.sqlite3`; mirrors live under `<data>/repos/<sha256>.git`, with the readable
`<data>/repos/remotes.txt` index beside them.

`gitspace config` shows the effective values as a compact `KEY`/`VALUE` table. `-v` adds the
config path, configured state and `SOURCE` column; `-vv` prints one complete record per
setting, and JSON always contains the complete values and sources maps. `config set` rewrites
the file only; an environment override still wins at runtime and is reported after the write.
Fetch pruning is on by default; set `fetch.prune = false` (or `gitspace config set
fetch.prune false`) to keep stale remote-tracking refs.

Hooks, tasks, `exec`, `run` and `shell` inherit the full process environment by default, on
top of the resolved dotenv layers and `GITSPACE_*` context. To stop automatically passing
arbitrary process variables and shell secrets to repository code, set
`env.inherit_process = false` (or `gitspace config set env.inherit_process false`): child
environments then contain only resolved dotenv values, `GITSPACE_*` and hook/command context.
Variables explicitly defined in dotenv files remain available. Direnv always
inherits the parent shell environment; `env.inherit_process = false` is not
emulated by a generated `.envrc` (it applies to commands launched through
`gitspace`).

`gitspace config export [--output FILE]` writes a versioned JSON bundle of **projects and
remote-backed repositories**. Workspaces, checkouts, labels, absolute paths and credentials are
not included; local repositories are skipped. `gitspace config import <FILE|->` only creates
missing repositories and projects. Existing entries are left untouched. A project whose member
was skipped is created without that member and the import is reported as partial. Import is
idempotent and needs `--yes` without a terminal; `--dry-run` and `--no-fetch` are available.
Invalid project names are rejected during planning, and if creating a project fails later,
repositories and projects created earlier in the same import are rolled back (reported via
`details.rolled_back` / `details.rollback_errors`), so the import can simply be retried.

## Projects, topics and workspaces

A **project** is a named set of registered repositories. A **topic** is the piece of work.
Their combination is a **workspace**, and every checkout has exactly one shape:

```text
<projects.root>/<project>/<topic>/<member>
```

```text
/data/work/ferroclass/dev/ferroclass
/data/work/ferroclass/release-2.4/ferroclass
/data/work/vemags/MT4711/api
/data/work/vemags/MT4711/web
```

There is no one-repo path special case: a one-repo project is the normal case, and it can grow
later without moving existing checkouts.

```sh
gitspace project new vemags --repo api --repo web --description "VEMAGS services"
gitspace project add vemags legacy
gitspace show project:vemags
gitspace project ls
gitspace project ls -v           # compact block view with repositories
gitspace project ls -vv          # complete definition with URLs and workspaces
gitspace project remove vemags legacy
```

`project ls` is a compact table (`NAME`, `WORKSPACES`, `PATH`). `-v`/`--verbose` prints
one block per project with a wrapped comma-separated repo list and only set optional fields;
`-vv` prints the complete definition: all fields (unset as `-`), one repo per line with its
clone URL, the config repository with URL, and workspace names. `--json` contains all fields
independent of verbosity.

By default a project lives at `projects.root/<name>`. `--at` names the project directory
itself, used verbatim and required to end with the project name:

```sh
gitspace project new acme-java --at /mnt/customer/acme-java
```

Projects are user intent and live in `<data>/projects.toml`. A project can contain one repo or
many; a repository may belong to more than one project. `repo add --project P` registers and
links in one step.

### Dedicated gitspace config repository

A project can reference one dedicated, versioned config repository. It is checked out
automatically in every workspace as an owned member with role `config`, follows the same
topic branch as the code members, and is not listed as a normal project member:

```sh
gitspace project new vemags --repo api --repo web --config-repo gitspace-config
gitspace project config-repo vemags gitspace-config
gitspace project config-repo vemags --clear
```

`project config-repo` can be changed on an existing project; existing workspaces are not
modified automatically. Add the config repository to an existing workspace explicitly (it gets
the same role, branch coupling and hook/task behavior as on creation):

```sh
gitspace project config-repo vemags gitspace-config
gitspace workspace add vemags@4711 --own gitspace-config
```

Put `.gitspace/hooks/` and `.gitspace/tasks/` in the config repository. They apply to all
non-config members of the workspace and run in the target member's checkout, so setup
hooks and build/deploy tasks can change with the topic branch and merge with the feature.
Config-repo hooks can be scoped to one repository with a subdirectory named after the
member or repository alias:

```text
.gitspace/hooks/setup        # generic config hook for every member
.gitspace/hooks/api/setup    # only for the `api` member
.gitspace/hooks/web/destroy
```

A scoped hook overrides the generic config hook of the same kind for that repository;
other repositories still use the generic hook when present. Local
`.gitspace/hooks/<kind>` or `.gitspace/tasks/<name>` definitions in a member checkout
override both config-repo definitions. In workspace/member environments the absolute
config-checkout path is available as `GITSPACE_CONFIG_REPO`, including
`${GITSPACE_CONFIG_REPO}` in dotenv files. Secrets still belong in project/workspace env
files and `.env.secrets`, never in the config repository.

### `co` and branch modes

`co` always targets a project. If no project exists but a registered repository has that name,
a one-repo project is created implicitly. Naming a repository never expands to a project that
contains it; name the project to check out its other members.

```sh
gitspace co ferroclass@main --topic dev
gitspace co ferroclass@release/2.4
gitspace co vemags@development --topic MT4711
gitspace co vemags@feature/MT4711 --topic MT4711
gitspace co vemags@development --topic MT4711 --only api,web
gitspace co vemags@feature/MT4711 --topic MT4711 --exclude legacy
gitspace co vemags@feature/MT4711 --base origin/main
```

`@<ref>` is the starting point:

| Flags | Result |
|---|---|
| no ref at all | check out the project default ref (or the common default branch) as-is; the topic is derived from it (`main`, or `default` when defaults differ) |
| no `--topic`/`--name` with a ref | check out the ref as-is and use it as the topic (branch, or detached for tag/SHA) |
| `--topic T` with a ref | derive an owned branch from `feature/{topic}`, starting at the ref |
| `--topic T` without a ref | derive an owned branch from `feature/{topic}`, starting at **each repository's default ref** (`main`, `master`, `devel`, …) |
| `--branch B` | create the explicit owned branch `B` from the ref or default |
| `--as-is` | check out the ref (or default) unchanged even with a topic |
| `--detach` | detached checkout at the ref |
| `--base REF` | record the ref the checked-out branch rebases onto; validated in every owned member |

`--base` is useful when checking out an existing feature branch that was created outside
gitspace: without it, `gitspace rebase` falls back to the branch upstream. The ref must resolve
in every owned member; it is rejected for detached checkouts. Re-running `co` with `--base`
updates the base of an existing member.

Re-running the same command resumes an existing owned branch when it is free. An occupied
branch asks for borrow / new branch / detach / cancel on a terminal; with `--json` or no
terminal it is a `branch_occupied` error (exit 4). `--branch`, `--as-is` and `--detach` are
mutually exclusive.

The topic is inserted into the branch template **verbatim**, including `/`: topic
`jenkins/ejb-remoting` with the default template gives `feature/jenkins/ejb-remoting`, matching the
remote ref. Only the workspace directory is slugged (`jenkins-ejb-remoting`). `--branch` uses the
given name verbatim, and `--as-is` checks out the ref unchanged.

`--only M,...` and `--exclude M,...` select the project members for this invocation, and are
mutually exclusive. The default is every member. **A repository that already has a checkout in
the topic workspace is ignored**, even when the requested ref or branch mode differs. Re-running
after adding a project member therefore adds only the missing member; no `--only` is needed.
Exclusions never delete existing members.

`workspace new` creates a workspace; `workspace add` extends an existing one and fails if the
workspace does not exist, so a typo cannot silently create a second workspace:

```sh
gitspace workspace new vemags@4711 --own api@main --own web@main
gitspace workspace new 4711/sub --own api@main      # topic 4711/sub, project inferred
gitspace workspace new vemags@dev --own api --own web --as-is  # each default branch
gitspace workspace new vemags@dev --own api@feature/old --as-is --base origin/main
gitspace workspace new vemags@next --from 4711 --own api --own web  # fork a topic
gitspace workspace add vemags@4711 --own api@main               # add a member
```

`--from <topic>` starts each selected owned member from the matching member's
current branch in that topic of the same project; it requires every selected
owned member to exist there and cannot be combined with explicit
`--own repo@ref` or `--as-is`. It is the way to fork a topic when members are
on different branches. Without `--base`, the source member's recorded rebase
base is inherited when present.

The target is `[<project>@]<topic>`. `@` separates project and topic; topics may contain `/`,
but `@` is reserved in project names, topics and repository aliases. Without a project the
first owned repository's project is used. Owned branches are derived from the topic using the
project template (default `feature/{topic}`); the topic is used verbatim, including `/`, while
only the workspace directory is slugged. `--branch` overrides the name and `--as-is` checks the
ref (or each repository's default branch) out unchanged. Labels, descriptions, `--as repo=name`, `--fetch` and `--dry-run`
work as before.

Creation is ensure-only: matching members are reused, conflicting paths or branches are
errors, and nothing is overwritten. Worktrees are created first; the marker is written after
successful members. A missing ref or failed member yields exit 7, and re-running the same
command completes the workspace. `--fetch` is opt-in and only runs when a requested ref is
missing. Warm mirrors work offline.

The marker lives at `<project.path>/<topic>/.gitspace.json`, outside every member checkout.
Each member record carries `remote_key`, the repository's **immutable identity** — not its
fetch URL. `repo set-url` changes the address in the mirror and the index; it never changes the
identity, the mirror directory or the marker. Markers written before the field was renamed
(spelled `remote`) are healed when they are read, so both spellings are accepted and only
`remote_key` is written.

### Workspace manifest for external tools

`gitspace workspace manifest [TARGET] --json` describes one workspace for
machine consumers such as the coding agent. It uses the normal index/read model
and the same workspace target resolution and errors as `show`, `status` and
`ls`; project targets are rejected with a usage error, as for other workspace
commands. It never mutates workspaces, markers or checkouts.

```sh
gitspace workspace manifest demo@4711 --json
gitspace workspace manifest . --json
```

The data contains workspace, project, topic, path, marker path, labels,
description, members and a deterministic sorted `shape`. Owned member paths are
reported as `rel_path` relative to the workspace root; borrowed members report
their absolute path and `rel_path: null`. `git_dir` and `git_common_dir` are
resolved from each checkout's `.git` file or directory and `commondir`.
Branch, head, labels, role and `remote_key` come from the index; `ref` and the
recorded `base` come from the existing marker and branch config. If the index is
missing or empty, the error points to `gitspace doctor reindex`.

## Repository aliases, mirrors and collisions

A repository's alias is its short name in commands and its default member directory. Auto
aliases use the basename: `.../ferroclass.git` becomes `ferroclass`. When different remotes
share a basename, every auto-aliased member of that group is qualified with its group:
`github.com/acme/config` and `github.com/beta/config` both become `acme-config` and
`beta-config`. If groups still collide across hosts, the host is prefixed
(`github.com-acme-config`); a content hash is the final fallback. Aliases stay globally unique.

Mirrors are named by the repository's **immutable identity**: `<data>/repos/<sha256>.git`.
The identity is assigned once when the repository is registered and written into the mirror as
`gitspace.remote-key`; `remote.origin.url` is only the fallback for mirrors created before that
key was pinned. `<data>/repos/remotes.txt` is a human-readable cache of `hash`, identity, alias
and alias source. `doctor` and `reindex` report disagreements and rebuild the text index.

An explicit name opts a repository out of auto-disambiguation. The bare basename is allowed if
it is free; duplicate explicit aliases are errors.

```sh
gitspace repo add git@github.com:acme/config.git   # auto: acme-config if config collides
gitspace repo add git@github.com:beta/config.git --name config
gitspace repo add git@gitlab.com:beta/config.git --name beta-config
gitspace repo alias acme-config my-config         # permanent alias change
```

`repo add` also accepts an existing clone or worktree instead of a URL:

```sh
gitspace repo add ~/src/ferroclass              # uses its only remote
gitspace repo add ~/src/app --remote upstream   # picks one remote explicitly
```

With one remote, its URL is registered automatically. With several, `repo add` refuses and
lists the candidates until you choose one with `--remote <name>`. A path without a remote is
refused rather than implicitly mirrored; use `gitspace repo import <path>` or pass a remote URL.

### Local repositories

A repository can live in gitspace without any upstream. The mirror is the source of truth and
its worktrees share the object store:

```sh
gitspace repo init demo                        # empty repo, first checkout on main
gitspace repo init demo --branch devel --topic dev
gitspace repo import ~/src/scratch --name scratch   # copy history from a local clone
gitspace repo import ~/src/scratch --no-link        # do not index the source clone
```

`repo init` creates the mirror, an implicit one-repo project and the first checkout; commit in
that checkout and the branch exists immediately, with no push or fetch. `repo import` copies
committed history into a local mirror offline, leaves the source clone untouched, and links it
as an external checkout unless `--no-link`. Both use an identity of `local:<uuid>`; `repo ls`
shows them as `LOCAL`. A local repository keeps the name chosen at import (`--name`, otherwise
the source directory's basename) across reindexing. `repo fetch` is a no-op, and `repo rm`
writes `git bundle --all` under `<data>/trash/repos/` before deleting the mirror, because that
mirror is the only copy.
`repo set-url <repo> <url>` adopts an upstream later without changing the identity.

When fetching is enabled, the mirror is seeded from the checkout with
`git clone --reference <checkout> --dissociate`, so objects already present locally are reused
and the new mirror is then disconnected from the checkout. `--no-fetch` stays fully offline
and does not use the reference clone.

Aliases may change when repositories are added; checkout directories never move. Member
directories are chosen per checkout and recorded in the workspace marker:

```sh
gitspace co api@main --dry-run --description "API work"
gitspace co api@main --as api-main            # single member: bare name works
gitspace co vemags@main --topic dev --as api=v2-api   # multi-member: repo=name
gitspace workspace new vemags@JENKINS-123 --own api --as api=v2-api --own web
```

All owned checkouts remain direct children of the topic workspace:
`<project.path>/<topic>/<member>`. Existing member names are immutable: asking for a different
`--as` name for an existing member is a conflict.

The same remote written in another URL form (`git@…`, `https://…`, with or without `.git`) is
matched by its canonical address and is not duplicated, even after its fetch URL was changed.
Default ports are omitted; other ports remain part of the address. `gitspace repo ls` is compact
by default: slug, projects, remote, state, default branch, checkout count, `DIRTY` (checkouts
with tracked or untracked changes), `BEHIND`, `UNPUSHED` and `UNMERGED`. Projects include both
normal project membership and projects where the repository is the dedicated config repo.
`-v`/`--verbose` prints one block per repository with remote, projects, state, default branch,
checkouts, non-zero changes, stale status and fetch details. `-vv` prints the complete record
including identity/remote key, origin, alias source, all counters, hash, mirror path and
timestamps.

## Browsing branches

`repo branches` shows what a repository can check out before you create a workspace. It lists
local branches, remote branches (plain names, so `co repo@feature/x` works) and, with `--tags`,
tags. The default branch and every branch already checked out in a worktree are marked.

```sh
gitspace repo branches vemags
gitspace repo branches vemags -v                  # block view with subject/commit
gitspace repo branches vemags -vv                 # complete record incl. full ref
gitspace repo branches vemags --match 'feature/*'   # glob: * and ?
gitspace repo branches vemags --regex '^JENKINS-'
gitspace repo branches vemags --tags
```

The default table shows `KIND`, `BRANCH`, `DATE` and `NOTE`; `-v`/`--verbose` prints one
block per branch with kind, short commit, date, subject and note, and `-vv` adds the full ref,
raw default/checked-out fields and complete record. JSON always contains complete branch
records regardless of verbosity. `--match` and `--regex` are mutually exclusive and filter by
branch name. Filters apply to local and remote branches as well as tags.

## Scanning

`gitspace scan [PATH...]` discovers existing clones, worktrees and bare repositories without
changing them. The default table shows `KIND`, `REPO`, `BRANCH`, `INDEXED` and `PATH`; `-v`
prints one block per repository with kind, repository, branch, short head, indexed state and
remote URL, and `-vv` prints the complete record including repo key/slug and full head. JSON
always contains complete entry records.

## Environment and shells

Project and repo environment is plain dotenv. It is loaded explicitly by `env`,
`shell` and `shell -c`; gitspace's own git commands never load it.

```text
<project.path>/.env              project values, exportable
<project.path>/.env.secrets      project secrets, mode 600, keys only in bundles
<checkout.path>/.env             repo values, may be committed
<checkout.path>/.env.local       repo-local secrets, gitignored
<workspace>/.env                 workspace instance values
<workspace>/.env.local           workspace instance overrides and secrets
<workspace>/.envrc.local         optional commands sourced by the generated .envrc
```

Layer order, lowest to highest: process environment, project `.env`, repo `.env`,
workspace `.env`, project `.env.secrets`, repo `.env.local`, workspace `.env.local`,
`GITSPACE_*`. Secrets override same-named non-secrets, files override the process
environment, and `GITSPACE_*` always win. Dotenv files may override `PATH`, but
security-sensitive loader and shell startup variables (`LD_PRELOAD`, `LD_LIBRARY_PATH`,
`LD_AUDIT`, `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`, `PROMPT_COMMAND`, `PS4`) are
rejected. Burrito's internal runtime directories are
removed from the exported `PATH`, so a packaged `gitspace` does not leak its extracted
ERTS into the shell.

```sh
gitspace project env edit               # current project; $VISUAL/$EDITOR, needs a TTY
gitspace project env ls demo            # keys and values
gitspace project env ls demo -v         # path + value blocks per key
gitspace project env path                # print the current project's .env path

gitspace project secret edit demo       # .env.secrets, mode 600
gitspace project secret ls demo         # keys only
gitspace project secret ls demo --values
gitspace project secret path demo

gitspace workspace env edit demo@4711          # <workspace>/.env
gitspace workspace env edit demo@4711 --local  # <workspace>/.env.local, mode 600
gitspace workspace env ls demo@4711
gitspace workspace env path demo@4711 --local

gitspace env demo@4711:api                # keys and sources, no values
gitspace env demo@4711:api --values       # KEY, SOURCE, VALUE
gitspace env demo@4711:api --values --no-source # KEY, VALUE
gitspace env demo@4711:api --shell        # export lines
gitspace shell demo@4711:api            # interactive shell
gitspace shell demo@4711:api -c "mix test"
```

`project env` and `project secret` accept a project name; without one they use the project
containing the current directory, whether that is the project root, a workspace or a checkout.
`workspace env` works the same for a workspace: without a name it uses the workspace containing
the current directory. `--local` selects `<workspace>/.env.local`, which is created with mode
600. `workspace env ls` resolves `${GITSPACE_*}` and allowlisted process variables
(`PATH`, `HOME`, `USER`, `LOGNAME`, `TMPDIR`, `LANG`, `TERM`, `LC_*`, `XDG_*`) plus
earlier dotenv layers; arbitrary parent secrets are not interpolatable.
`project env ls` does the same for the project context. Bundle export keeps the placeholders.

`project env ls`, `workspace env ls` and `project secret ls` print compact KEY/VALUE (or
keys-only secret) tables by default. `-v`/`--verbose` adds the file path header and one value
block per key; `-vv` prints the complete key/value/kind/path record. Verbosity only changes
text rendering and never reveals secret values without `--values`.

**Secrets and JSON:** `--json` is not a redacted view. `project env ls --json` and
`workspace env ls --json` (including `--local`, which reads `.env.local`) return plaintext
values by default. `project secret ls --json` returns keys only unless `--values` is given;
with `--values` the secret values are plaintext in JSON and text. `env --json` omits values
unless `--values` is given; with `--values` it returns resolved values (including interpolated
allowlisted process variables) in plaintext. Do not store JSON logs of env/secret commands in
shared CI artifacts.

Both `project env edit` and `workspace env edit` prepend a generated
`# >>> gitspace env context >>>` block with the currently resolved file-layer and
`GITSPACE_*` values. Secret values are shown as `<hidden>`; the process environment is not
included. The block is only comments and stays in the file; the next edit replaces it, so
copying an env file with a block from another project is safe. GUI editors that return
immediately are fine because there is nothing to remove.

`env` and `shell` use the same resolver; no shell is needed to inspect the
resolved values. `env --values` prints `KEY`, `SOURCE`, `VALUE`; `--no-source`
omits the source column. `${VAR}` interpolation uses the process environment and
the `GITSPACE_*` context. Command substitution is rejected. Interactive shells run
through `script(1)` so job control works; `-c` runs directly and returns the
command's exit status.

`GITSPACE_*` values set for children: `PROJECT`, `TOPIC`, `WORKSPACE`, `MEMBER`,
`REPO`, `BRANCH`, `PATH`, `PROJECT_PATH`, `WORKSPACE_PATH`, `CONFIG_REPO`,
`IDENTITY`, `BASE`, `ID`, `LABELS`, `ROLE`.

`GITSPACE_PROJECT_PATH` and `GITSPACE_WORKSPACE_PATH` are absolute paths. The
workspace path is `<project.path>/<slug(topic)>`, so a topic `feature/x` lives
in `<project.path>/feature-x`. `GITSPACE_PATH` is the path of the resolved
target (a checkout, a workspace or a project). `GITSPACE_CONFIG_REPO` is the
absolute path of the workspace's dedicated config-repository checkout when the
project has one; it is omitted for project targets and for workspaces without a
config-repo member. It can be interpolated in dotenv files as
`${GITSPACE_CONFIG_REPO}` and is available to hooks, tasks, `exec` and shells.

`GITSPACE_BASE` is the ref the workspace was created from, not the feature
branch name. `GITSPACE_ID` is a stable short workspace id. Both are generic
context; gitspace does not interpret them.

`GITSPACE_LABELS` is the workspace label set as a deterministically sorted JSON
array string (for example `["alpha","role:implementation","zeta"]`);
it is `[]` for a workspace without labels and omitted for project targets.
`GITSPACE_ROLE` is derived from the first sorted `role:<value>` label (so with
multiple role labels the lexicographically first label wins) and omitted when
there is no non-empty role label. Both are available to hooks, tasks, `exec`,
`shell` and `${GITSPACE_*}` interpolation.

`config export` includes project `.env` values and secret **keys only**; import
writes `.env` and `.env.secrets.example` for new projects. Repo files are never
part of a bundle.

## fzf

`ls --paths` and `workspace ls --paths` print one path per line, and
`project ls --json` exposes project names and paths. That is enough to build
small navigation helpers. These bash/zsh functions pick a project, workspace
or checkout and either change into it or start a shell with the gitspace
environment loaded:

```sh
# ~/.bashrc or ~/.zshrc
_gs_pick() {
  case ${1:-repo} in
    project)
      gitspace project ls --json |
        jq -r '"project:" + .data.projects[].name' |
        fzf --prompt='project> '
      ;;
    workspace)
      gitspace workspace ls --paths | fzf --prompt='workspace> '
      ;;
    repo)
      gitspace ls --paths | fzf --prompt='checkout> '
      ;;
  esac
}

# change into the selected project, workspace or checkout
gsd() {
  local target dir
  target=$(_gs_pick "${1:-repo}") || return
  [ -n "$target" ] || return
  dir=$(gitspace path "$target") || return
  cd "$dir"
}

# open a shell in the selected project, workspace or checkout
gsh() {
  local target
  target=$(_gs_pick "${1:-repo}") || return
  [ -n "$target" ] || return
  gitspace shell "$target"
}
```

`gsd project`, `gsd workspace` and `gsd repo` change directory; `gsh` takes
the same arguments and opens a shell. An empty fzf selection cancels. The
project branch uses `jq`; any command that prints `project:<name>` lines works
as well. Filters keep long lists manageable:

```sh
gitspace ls --paths --project demo | fzf
gitspace workspace ls --paths --label review | fzf
```

## direnv

`gitspace direnv` writes an `.envrc` that delegates to the validated resolver:

```sh
eval "$(gitspace env . --shell)"
```

The generated file does not parse dotenv layers itself. It watches the
project/workspace/member env files and `.gitspace.json`, and fails closed when
`gitspace` is missing, outdated or the resolver fails. Gitspace's security rules
(blocked keys, reserved `GITSPACE_*`, interpolation allowlist, layer order and
secret precedence) therefore apply identically to direnv and the CLI.

```sh
gitspace direnv demo@4711:api                  # print the .envrc
gitspace direnv demo@4711:api --write          # install in the checkout
gitspace direnv demo@4711 --write --members    # workspace + every checkout
gitspace direnv --write --all                  # projects, workspaces, checkouts
direnv allow /path/to/checkout
```

`.envrc.local` hooks are sourced in deterministic layer order: project, member
checkout, workspace (last wins). A workspace-level `.envrc` sources project and
workspace local hooks; a member `.envrc` also sources its checkout local hook.

Generated files start with a marker and are refreshed by later `--write` runs.
Hand-written `.envrc` files are skipped and reported by default, including in
`--members`/`--all` runs; `--force` replaces them. All targets are preflighted
before writing, and a conflict or read error leaves no partial workspace state.
`--dry-run` only reports paths and skipped files. Refresh explicitly after
marker/label changes with `gitspace direnv <target> --write` (and re-run
`direnv allow` after generating a file).

Direnv always inherits the parent shell environment; `env.inherit_process =
false` is enforced by `gitspace shell`/`exec`/hooks/tasks for their child
processes, but is not emulated by direnv.

Set `direnv.enabled = true` in the config, or run
`gitspace config set direnv.enabled true`, to write a topic-level `.envrc`
automatically when `checkout` or `workspace new` creates a workspace. It stays
opt-in by default; the CLI prints the `direnv allow` hint after creating one.
Existing workspaces are not rewritten automatically; run `gitspace direnv
<workspace> --write` (optionally `--members`) for them. Gitspace does not add
`.envrc` to `.gitignore`; add it to your global ignore if you do not want to
commit it. Repo-specific `.env` files still need `--members`.

## Hooks

A project's dedicated config repository can provide shared hooks; they appear as hooks for
each non-config member and execute in that member's checkout. Place generic config hooks at
`.gitspace/hooks/setup` / `.gitspace/hooks/destroy` in the config checkout, or scope a hook
to one repository at `.gitspace/hooks/<repo>/setup` / `.gitspace/hooks/<repo>/destroy`.
Local member hooks override config-repo hooks of the same kind.

A member checkout may provide executable lifecycle hooks:

```text
<checkout.path>/.gitspace/hooks/setup
<checkout.path>/.gitspace/hooks/destroy
```

They are executable files in any language. Gitspace discovers them, but does
not run them until their directory hash is trusted:

```sh
gitspace hooks ls demo@4711
gitspace hooks allow demo@4711
gitspace hooks revoke demo@4711
```

`hooks ls` is compact by default: member, kind, origin (`local` or `config`), trust state
and policy state; a member target filters to that member's hooks. `-v`/`--verbose` adds
the definition path, an explicit config origin and the reason when policy blocks automatic
execution; `-vv` prints the complete record including identity, checkout/source paths,
directory and full hash. JSON always includes the complete record; verbosity flags only affect
text output.

`hooks allow` shows each hook's kind, path and full directory hash (including a
`changed from …` warning when a previous hash is stored) before asking for
confirmation; the prompt also states that hooks run with your process
environment and all workspace secrets. It then trusts the current hash of every
discovered hook. A changed hook requires another allow. Trust is local and is
never imported from a bundle.

Automatic setup is controlled by the ref policy:

```toml
[hooks]
auto = "trusted-refs"        # manual | trusted-refs | always
ref = "head"                 # head | base
trusted_refs = "main,release/*"
destroy = "manual"           # manual | trusted-refs | always
```

With the default `ref = "head"`, a workspace on `main` or `release/*` runs setup
automatically; a feature or pull-request branch does not. `ref = "base"` uses
the creation base instead and is more convenient but also trusts branches built
on a trusted base. `always` allows every ref on this machine; the hook hash
must still be trusted or explicitly forced. These are explicit risk decisions.

Explicit commands:

```sh
gitspace workspace setup demo@4711
gitspace workspace destroy demo@4711
gitspace checkout ... --setup
gitspace workspace rm demo@4711 --destroy
gitspace workspace rm demo@4711 --no-destroy
```

Hooks run with the resolved workspace environment, secrets, `GITSPACE_*` and
`GITSPACE_HOOK`, `GITSPACE_HOOK_REPO`, `GITSPACE_HOOK_PATH`. Setup hooks run in
their member checkout; destroy hooks run before a full workspace removal. Hook
output goes to stderr so stdout remains a single valid JSON document under `--json`
(stderr is diagnostic and may contain hook output).

Hooks are code. Trusting the hook hash only says the hook itself did not change;
it does not sandbox the build or tests the hook runs. A pull-request branch can
change a POM, Makefile or build script while leaving the hook untouched. That is
why the default `ref = "head"` policy does not auto-run on feature or PR
branches. Use explicit `workspace setup` after review, trust specific refs, or
accept the risk with `always`.

## Tasks and multi-repo commands

Run the same ad-hoc command in every member of a workspace:

```sh
gitspace exec vemags@4711 -- git status --short
gitspace exec vemags@4711 --only api,web -- pwd
gitspace exec vemags@4711 --jobs 4 -- pwd
```

For repeatable work, define a task inside the repository that owns it:

```text
<checkout.path>/.gitspace/tasks/build      # executable, any language
<checkout.path>/.gitspace/tasks.toml       # simple command + dependencies
```

```toml
[tasks.build]
run = "mvn -q install -DskipTests"
wants = ["vemagshub"]          # optional: build it first when present
needs = ["shared-protos"]      # required: fail when absent

[tasks.clean]
run = "mvn clean"
```

A script wins over a `run` command. Both are repository code and must be
trusted before execution:

```sh
gitspace tasks ls vemags@4711
gitspace tasks init vemags@4711:api --dry-run
gitspace tasks allow vemags@4711
gitspace tasks revoke vemags@4711
```

`tasks ls` is compact by default: member, task, source (`script` or `toml`), origin
(`local` or `config`) and trust state; a member target filters to that member's tasks.
`-v`/`--verbose` adds the definition path, an explicit config origin, the effective TOML
command, description and dependencies; `-vv` prints the complete record including identity,
checkout/source paths, script, full hash, raw trust and executability. JSON always includes
the complete record; verbosity flags only affect text output.

`tasks allow` lists each task with member, source (`script` or `toml`), path and
full directory hash (plus a `changed from …` warning for a previous hash)
before asking for confirmation, and notes that tasks run with your process
environment and all workspace secrets.

`tasks init` detects package.json, pom.xml, build.gradle, mix.exs, Cargo.toml,
go.mod and Makefile targets and writes a starter `tasks.toml`; it never runs
anything.

Run a task across the workspace:

```sh
gitspace run build vemags@4711
gitspace run build vemags@4711 --only api
gitspace run build vemags@4711 --exclude legacy
gitspace run build vemags@4711 --jobs 4
gitspace run build vemags@4711 --dry-run
gitspace run build vemags@4711 --json
gitspace run build vemags@4711 -- --skip-tests
```

Task names may contain dots and colons, so npm-style names such as `test:unit`
work. A dependency splits at the first colon: `repo:task` names a different
task; a bare repository name means the same task name. `wants` is optional and is
skipped when the repository is not in the workspace; `needs` is required.
Dependencies are only read from the dependent repository, so `vemags` declares
that it wants `vemagshub`, not the other way around. Cycles and missing
required dependencies are errors.

Tasks are on-demand, not lifecycle hooks. Hooks still run on workspace
creation and destruction; tasks only run when you ask with `gitspace run`.

## Changing remote URLs

`repo set-url` changes the mirror's fetch URL. `--push` changes the push URL instead; on a
local repository the first call adopts an upstream and fetches once (`--no-fetch` opts out).
The identity and mirror directory never change:

```sh
gitspace repo set-url ferroclass git@github.com:jansenm/ferroclass.git
gitspace repo set-url ferroclass git@gitlab.com:jansenm/ferroclass.git
gitspace repo set-url ferroclass git@github.com:jansenm/ferroclass.git --push
```

A repository's identity is immutable, so any host, port or path may change: the mirror
directory, index rows, project members and markers all keep referring to the same repository.
Only an address that already belongs to another repository is refused. A remote with several
fetch or push URLs is also refused instead of guessing which one to replace.

## Labels and descriptions

Labels belong to **workspaces**; a description exists on workspaces and projects. Labels are
free-form, trimmed and unique, and they live in the workspace marker, so they survive a
reindex. There is no editor: everything is explicit parameters, which keeps it usable from
scripts and agents.

```sh
gitspace workspace label add vemags@4711 jira-123 review
gitspace workspace label rm vemags@4711 review
gitspace workspace label set vemags@4711 jira-123     # replace the whole set
gitspace workspace label set vemags@4711              # clear all labels
gitspace workspace label ls vemags@4711
gitspace workspace label ls vemags@4711 -v      # block with labels and description
gitspace workspace label ls vemags@4711 -vv     # complete record incl. marker path

gitspace workspace edit vemags@4711 --description "move the deploy job"
gitspace workspace edit vemags@4711 --clear-description

gitspace project edit vemags --description "VEMAGS services"
gitspace project edit vemags --clear-description
```

`workspace label ls` prints a compact WORKSPACE/LABELS table by default; `-v`/`--verbose`
prints a block with labels and description, and `-vv` adds the workspace marker path. JSON
always contains the workspace, labels, description and marker path. `gitspace ls --label
review` filters by label. `gitspace show <workspace>` displays labels and the description;
`status` deliberately shows only live state.

## Snoozing workspaces

A workspace whose ticket is moving slowly can be snoozed:

```sh
gitspace workspace snooze vemags@4711 --for 7d --reason "waiting for review"
gitspace workspace snooze vemags@4711 --until 2026-12-31
gitspace workspace unsnooze vemags@4711
```

The default duration is seven days. A snoozed workspace leaves the inbox and is
skipped by batch commands such as `rebase` without an explicit target. Explicit
targets still run, and `rebase --continue`/`--abort` always include snoozed
workspaces so a half-finished operation cannot hide.

```sh
gitspace --include-snoozed          # show the SNOOZED section in the inbox
gitspace rebase --all --include-snoozed
gitspace workspace ls --snoozed
```

Cached git statistics are hidden for a snoozed workspace while they are stale,
so an old “3 unpushed” cannot look current. A refresh (`gitspace --refresh`,
`status --refresh`, `ls --refresh`, or `--refresh` on `workspace ls`/`repo ls`)
makes the numbers visible again. Snooze
metadata lives in the workspace marker and survives a reindex.

`gitspace repo fetch` remains repository-level; it is not filtered by workspace
snoozes because a repository can belong to both snoozed and active workspaces.

## Removing workspaces

```sh
gitspace workspace rm vemags@MT4711          # every member, then the workspace
gitspace workspace rm vemags@MT4711:api      # one member
gitspace workspace rm vemags@MT4711 --delete-branch
gitspace workspace rm vemags@MT4711 --delete-branch --force   # anchor local-only commits first
gitspace workspace rm vemags@MT4711 --dry-run
```

- Owned members are removed as git worktrees; borrowed members are unlinked and their
  checkouts stay in place (only the symlink in the workspace is removed).
- Removing the last member tombstones the workspace. Its topic directory is removed when it
  is empty; the workspace-owned `.env`, `.env.local`, `.envrc` and `.envrc.local` files are
  removed first, while any other file keeps the directory. A project directory that holds
  only the gitspace project marker is removed too; the project definition remains.
- Risky owned members (dirty, untracked, or unpushed work) are refused. `--force` anchors
  HEAD and saves the tracked diff plus untracked files under `<data>/trash` before removal.
- Branches are kept by default and reported as `branches kept`, in `--dry-run` and after
  removal, so nothing disappears silently. `--delete-branch` deletes each owned local branch
  whose tip is already reachable from a remote-tracking ref, a tag or another local branch.
  The default branch and branches checked out elsewhere are never deleted. With
  `--force --delete-branch`, a branch with commits that exist only here is anchored under
  `refs/gitspace/keep/branch/…` and then deleted. The remote branch and the push target are
  never touched.
- `--yes` is required without a terminal; `--dry-run` shows the plan without changing anything.

## Shell completion

```sh
# bash
source <(gitspace completion bash)

# zsh
gitspace completion zsh > "${fpath[1]}/_gitspace"

# fish
gitspace completion fish | source
```

Completions cover commands, subcommands, flags, project names, repository aliases,
workspace handles, bare topics, project members and config keys. Compound targets are
completed segment by segment (`project/`, `project/topic/`, `project@topic:`,
`project@topic/member`), so shell scripts, workspace commands and `status` share the same
addressing forms. They call the hidden `gitspace __complete` command, so they follow the
live index rather than a static snapshot.

Starting the BEAM costs more than the lookup, so the generated scripts memoize each
context and `__complete` keeps a snapshot next to the config file
(`config.toml.complete.json`). Mutating commands bump `config.toml.stamp`, which invalidates
both caches. A cache hit answers in a few milliseconds; only the first Tab after a change
pays for a new process.

## Listing

`gitspace ls` is compact by default: project, topic, member, `DIRTY` (tracked plus
untracked changes), `BEHIND`, `UNPUSHED`, `UNMERGED` and age. Branch/ref is shown in the
`-v`/`-vv` blocks along with paths and further details. It intentionally omits paths,
hashes and mirror details so a normal table stays readable. `SNOOZED` and `AHEAD` are not
table columns: snoozed details appear in the block views, and `UNPUSHED` covers
ahead-of-upstream as well as branches without a resolved upstream.

```sh
gitspace ls
gitspace ls -v             # block per checkout: path, branch, non-zero changes/details
gitspace ls -vv            # complete record including counters, hash, mirror, remote URL
gitspace ls --project P    # one project
gitspace ls --topic T      # one topic across projects
gitspace ls --refresh      # recompute git status, no fetch
gitspace ls --json         # full rows, including path and mirror metadata
gitspace ls --all          # include checkouts in snoozed workspaces
gitspace ls --snoozed      # only checkouts in snoozed workspaces
gitspace ls --summary      # one affected-checkout row per workspace
```

`-v`/`--verbose` prints one block per checkout with `path`, `branch`, non-zero `changes`
(`dirty`, `untracked`, `behind`, `unpushed`, `unmerged`), `age`, and optional `snoozed`,
`operation`, `risk` and `stale` lines. `-vv` prints the complete checkout record, including
project/workspace/member/ownership metadata, all counters, hash, mirror and remote URL.
`UNMERGED` is the number of commits since the branch base, matching
`gitspace log <target> --branch`. Zero counts render as `-` instead of `0` so the interesting
numbers stand out; on a terminal non-zero counts are also coloured and unknown/stale values
render as a yellow `?` (disable with `--no-color`). The same counter rendering is used in the
detail blocks and in `status`; `doctor check` colours `ok`/`warn`/`fail` and the inbox marks
risks consistently.
`--summary` groups the selected checkouts by workspace and prints one row per workspace:
`WORKSPACE`, `MEMBERS`, `DIRTY`, `BEHIND`, `UNPUSHED` and `UNMERGED`. Every counter counts
affected selected checkouts, not files or commits (`DIRTY` combines tracked and untracked
changes). `-v`/`--verbose` prints one block per workspace with the member breakdown, non-zero
changes and optional snooze/stale details; `-vv` prints the complete summary record including
all counters, ownership counts and stale/stats-hidden flags. Workspace path, labels and
description are not part of the summary.

Rows are sorted by workspace (project, then topic) and member name; checkouts without a
workspace come last. This keeps every member of a workspace together in text, JSON and
`--paths` output.

`workspace ls` follows the same rule: actively snoozed workspaces are hidden by default,
`--all` includes them and `--snoozed` lists only them.

`workspace ls` is compact by default: name, member count, `DIRTY` (member checkouts with
tracked or untracked changes), `BEHIND`, `UNPUSHED`, `UNMERGED` and labels. `-v`/`--verbose`
prints one block per workspace with path, description, member breakdown, labels, non-zero
changes and optional snooze/stale details; `-vv` prints the complete record including member
details (name, ownership, branch). `workspace ls` and `repo ls` count affected checkouts:
`DIRTY 2` means two affected checkouts, not two dirty files. Zero counts render as `-`; stale
or missing status renders as `?`. `repo ls` counts every checkout of the repository and its
`DIRTY` also combines tracked and untracked changes. The counters use the cached status; add
`--refresh` to either command (or run `gitspace ls --refresh`) to update it before printing.
`show` accepts `--refresh` too for its cached branch/head fields.
`project ls` lists project definitions and workspace counts only; live checkout state belongs
to `gitspace ls`, `workspace ls` and `status`. The first view refreshes up to
`status.initial_refresh_limit` (default 20) checkouts without a status; if more are unknown,
the inbox shows how many were refreshed and how many remain pending.

A `?` in a count means the cached status is missing or older than
`status.max_age_seconds` (default 3600). `gitspace ls --refresh` recomputes the listed
checkouts; `gitspace --refresh` recomputes every indexed checkout before rendering the inbox.
`gitspace fetch` is the target-aware form. It resolves workspaces, members,
checkouts, repos and projects, deduplicates mirrors and skips external checkouts without a
mirror:

```sh
gitspace fetch                          # current workspace, else current project
gitspace fetch vemags@4711 webapp@main  # several targets
gitspace fetch project:vemags repo:api  # project and repo targets
gitspace fetch --all                    # every mirror
```

`repo fetch` remains the repository-level form (`<repo>`, `<project>` or `--all`). On a
terminal both print one progress line per repository (`fetching 1/2 demo ... ok`) as it
completes; `--json`, pipes and redirected files stay free of progress lines. Fetch options:

```sh
gitspace repo fetch --all --prune        # default; remove deleted remote branches
gitspace repo fetch --all --no-prune     # keep stale remote-tracking refs
gitspace repo fetch --all --tags         # fetch every tag
gitspace repo fetch --all --no-tags      # disable tag auto-following
gitspace repo fetch --all --force        # force-update rewritten refs
```

`repo fetch` is not a status refresh: fetching invalidates `last_status_at` and can make more
`?` appear until a `status`/`ls --refresh` runs.

Long local operations report progress inline only when stdout is a terminal:
`gitspace --refresh`, `gitspace ls --refresh`, `gitspace status <target> --refresh`,
`gitspace workspace ls --refresh`, `gitspace repo ls --refresh`,
`gitspace show <target> --refresh`, `gitspace fetch`, `gitspace repo fetch --all`,
`gitspace rebase`, and `gitspace doctor fix`/`doctor reindex`. With `--json` or redirected
stdout (file or pipe), stdout stays free of progress lines and remains a single document in
JSON mode; hook output, `--verbose`/`-v` or `--trace`/`--trace-git` git argv, and diagnostic/warning messages may still
appear on stderr.

`gitspace doctor debug` prints the version, source branch, commit, build timestamp and
runtime versions. Release builds embed this metadata at build time; a source checkout
falls back to git and the compiled beam time.

### show vs status

- `gitspace show <target>` is the identity and definition: project, workspace, repo, branch,
  head, path, membership, and for projects/repos their members and workspaces. The default is
  a compact identity/definition block; `-v`/`--verbose` adds membership tables, URLs and human
  details, and `-vv` prints the complete record including internal fields. JSON is always
  complete, and `project show` renders the same project view as `show project:<name>`.
- `gitspace status <target>` is the live state: dirty and untracked files, ahead/behind,
  unpushed commits, an operation in progress, risk, age, and with `--long`/`--diff` the files
  and patch. Workspace, project and repo targets use the same checkout table
  (`CHECKOUT`, `OWN`, `REF`, `DIRTY`, `AHEAD`, `BEHIND`, `UNPUSHED`, `UNMERGED`, `SNOOZED`,
  `STATE`); a single checkout uses a block with separate `dirty` and `untracked` fields.
  Zero counters render as `-`.
- `gitspace ls` is the plural checkout inventory. `gitspace` is the inbox. There is no
  `status` without a target. Detached checkouts show `(detached <sha>)` so the commit is
  visible without entering the repository; the JSON row includes the full `head_sha`.

Use `gitspace path <target>` or `gitspace show <target>` when the checkout path is what you
need. `gitspace show .` (and `gitspace status .`) resolves the current directory, including
subdirectories, and prints `project`, `workspace` and `repo`; `--json` exposes the same fields.

## History and diffs

`gitspace log <target>` shows both sides of a checkout's divergence:

```sh
gitspace log vemags@JENKINS-123:api                   # outgoing and incoming
gitspace log vemags@JENKINS-123:api --branch-commits  # commits on the branch
gitspace log vemags@JENKINS-123:api --branch          # alias for --branch-commits
gitspace log vemags@JENKINS-123:api --outgoing        # what a push would send
gitspace log vemags@JENKINS-123:api --incoming        # what a rebase would integrate
gitspace log repo:api --fetch --json                  # refresh the mirror first
```

Branch commits run from the recorded `gitspace-base` to `HEAD`; without one they use the
configured upstream (for example `origin/release/2.4`) and only fall back to
`origin/<default>` when no upstream resolves. That keeps them visible after a push and
correct for branches tracking a non-default remote branch. Outgoing commits use the same
range as `unpushed`: `@{u}..HEAD`, or "not on any remote or tag" when no upstream exists.
Incoming uses `HEAD..@{u}`; without an upstream it falls back to `origin/<default>` and
labels that base.
The default limit is `log.max_commits` (10) per direction and member; `--limit N` overrides it
and `--all` shows everything. Counts remain visible when a list is truncated.

`status` can show the working tree for any target. With a workspace, project or repo it
inspects every checkout and omits clean ones from the detail sections:

```sh
gitspace status vemags@JENKINS-123 --long       # files across every member
gitspace status vemags@JENKINS-123 -v           # patches across every member
gitspace status vemags@JENKINS-123:api --long   # one member
gitspace status vemags@JENKINS-123:api -v --diff-lines 0
```

`--long`/`-l` lists file entries; `--diff`/`-v` adds the patch and implies `--long`. Diffs
are capped at 200 lines per side per checkout by default, and `--diff-lines 0` removes the
cap. `status` keeps the git-style `-l`/`-v` meanings; use `--verbose` for global verbose
output (Git argv and stack traces).

## Publishing

```sh
gitspace push vemags@JENKINS-123:api                    # push the checked-out branch
gitspace push vemags@JENKINS-123 --dry-run              # all owned members, no changes
gitspace push vemags@JENKINS-123:api --remote up        # choose the remote
gitspace push vemags@JENKINS-123:api --force-with-lease # after a rebase
gitspace push vemags@4711:api vemags@JENKINS-123:api    # several targets at once
gitspace push project:vemags project:webapp             # all active workspaces of projects
```

Multiple targets are resolved first and then pushed in order. A checkout reached through more
than one target is pushed only once. A project target expands to all members of its active
workspaces. A push targets the same-named remote branch
(`HEAD:refs/heads/<branch>`) and sets that branch
as the upstream. A branch that tracks a differently named upstream is never pushed to that
upstream; the mismatch is reported and the tracking is updated to the pushed branch. The
remote is the configured upstream's remote, otherwise `origin`, otherwise the only remote;
multiple candidates require `--remote`. Borrowed members are skipped, detached checkouts and
checkouts without a remote are refused. A non-fast-forward push is rejected unless
`--force` or `--force-with-lease` is given. After a rebase, prefer
`--force-with-lease`: it only rewrites while the local remote-tracking ref still matches the
remote, so fetch first for a current lease. `--force` skips that check and can overwrite remote
work. The two flags are mutually exclusive; `--dry-run` works with either. After a successful
push the status cache is refreshed.

New owned branches created by `co --topic` or `workspace new` are configured to push to the
same-named remote branch (`branch.<name>.remote`/`merge`) at creation time, so a plain
`git push` works with a normal `push.default` even before that remote branch exists. Until
the first push or fetch, gitspace treats the not-yet-existing upstream as absent, so the
unpushed count still includes every commit that exists nowhere else. Existing branches keep
their tracking; the first `gitspace push` corrects a mismatched upstream.

## Rebasing

```sh
gitspace rebase                        # every managed worktree
gitspace rebase --all                  # the same, explicitly
gitspace rebase --project vemags       # every workspace of one project
gitspace rebase --project vemags --project webapp  # several projects at once
gitspace rebase project:vemags project:webapp      # the same, as targets
gitspace rebase --all --include-snoozed  # batch including snoozed workspaces
gitspace rebase project:vemags         # the same, as a target
gitspace rebase vemags@JENKINS-123     # owned members of one workspace
gitspace rebase vemags@4711 webapp@main  # several workspaces at once
gitspace rebase vemags@JENKINS-123:api --fetch
gitspace rebase --all --no-verify       # skip the pre-rebase hook
gitspace rebase --all --no-ff           # replay all commits, never fast-forward
gitspace rebase --autostash             # stash and restore a dirty tree
gitspace rebase --autosquash            # apply fixup!/squash! commits
gitspace rebase --continue             # every worktree with a rebase in progress
gitspace rebase --abort --yes          # abort and roll back the last batch
gitspace rebase --abort vemags@JENKINS-123:api
```

Without a target, `--all` rebases every managed worktree; `--project NAME` or a project target
limits the batch to that project's active workspaces. `--project` may be repeated, and several
positional targets are combined. A checkout reached through more than one target is rebased only
once. `--all` and `--project` take no target and are mutually exclusive.

Each worktree is rebased independently onto the ref it was derived from. A topic branch
created from `main` therefore rebases onto `origin/main`, not onto its own same-named remote
branch, even after that branch has been pushed. The base is recorded as
`branch.<name>.gitspace-base` when the branch is created; plain checkouts fall back to their
configured upstream. A branch whose push target does not exist yet is reported up to date with
a push hint instead of failing, so a fresh topic branch never blocks a batch.

A failure is reported per worktree and the remaining ones are still attempted. Conflicts are
left in place with the conflicting files and progress (`1/3`): resolve them, `git add`, then
`--continue`, or `--abort`. Starting requires an attached branch and no
merge/rebase/cherry-pick/revert in progress. A dirty tree is refused unless `--autostash` is
given or `rebase.autoStash` is configured. `--fetch` refreshes the mirrors before starting.
`--verify`/`--no-verify`, `--ff`/`--no-ff`, `--autostash`/`--no-autostash` and
`--autosquash`/`--no-autosquash` are passed through to `git rebase`; the defaults are the git
defaults (`--verify`, `--ff`, `--no-autostash`). `--autosquash` uses git's todo machinery
without opening an editor, so `fixup!` and `squash!` commits are applied automatically. These
options cannot be combined with `--continue` or `--abort`. Batch abort requires `--yes`.

`gitspace rebase --all` rebases each matching worktree and prints inline progress per
worktree on a terminal before the summary. `--abort` stops in-progress rebases and also **rolls back completed rebases from the last
batch** (journal at `<data>/rebase.json`). Rollback only happens while the worktree is still
at the recorded post-rebase head and the tree is clean; otherwise that entry is skipped, so
new commits or local changes are never discarded. Before resetting, the pre-rebase head is
anchored under `refs/gitspace/keep/rebase/…`. A targeted abort needs no confirmation.

The base is recorded per branch and can be changed without fetching or rebasing:

```sh
gitspace base vemags@JENKINS-123              # show branch, base and source
gitspace base vemags@JENKINS-123 origin/main
gitspace base vemags@JENKINS-123:api origin/release/2.4
gitspace base repo:vemags origin/develop      # every checkout of that repo
gitspace base vemags@JENKINS-123 --clear      # fall back to the git upstream
```

`base` writes `branch.<name>.gitspace-base` in each owned checkout, so every repository
keeps its own ref. The change applies to the next `gitspace rebase` and to
`gitspace log --incoming`; it does not touch the push target (`branch.<name>.merge`).
If a recorded base no longer resolves (for example after a remote branch was pruned),
`gitspace rebase` refuses instead of silently rebasing onto a different ref; update or
clear the base, or explicitly rebase onto the git upstream with `gitspace rebase --upstream`.
`gitspace log --incoming` reports a stale recorded base as not comparable.

`gitspace status` prints `operation: rebase in progress (2/5) onto …` while a merge, rebase,
`git am`, cherry-pick/revert sequence, sequencer or bisect is in progress. `ls` and the inbox add the operation to the risk
reasons. The state is read from the worktree's git dir, so no index migration is needed.
The temporary anchor used during rollback is removed again after a successful reset.

## Keep refs

Teardown and `doctor fix` anchor commits under `refs/gitspace/keep/…` before removing a
worktree or pruning stale metadata. They are real backups, not garbage, so gitspace never
deletes them silently:

```sh
gitspace doctor keep ls                           # repo, kind, age, redundant/kept
gitspace doctor keep ls -v                        # add the full ref name per anchor
gitspace doctor keep ls demo@main -vv             # filter by target, complete record
gitspace doctor keep ls project:web repo:shared   # combine target filters
gitspace doctor keep prune                        # delete redundant anchors only
gitspace doctor keep prune --older-than 30 --yes  # also orphaned anchors older than 30 days
gitspace doctor keep prune --dry-run              # preview only
```

`keep ls` filters repositories with the usual target selectors: a workspace (`demo@main`),
`workspace:member` (`demo@main:api`), checkout path, repository alias, `repo:<name>` or
`project:<name>`. Multiple targets are combined and deduplicated. The default table shows
`REPO`, `KIND`, `AGE` and `STATE`; `-v`/`--verbose` prints one block per anchor with its ref
name, repo, kind, age and state; `-vv` prints the complete record including mirror path, full
commit hash, created timestamp and raw redundant flag.

A redundant anchor points at a commit that is still reachable from a branch, remote or tag;
deleting it loses nothing. An orphaned anchor is the only remaining reference to removed
work: it is kept unless `--older-than` is explicit, and that asks for confirmation. `doctor`
reports redundant anchors and `--fix` prunes those automatically.

## Development

Maintainer notes — architecture decisions, subprocess/packaging constraints (including the
Burrito caveats), benchmarks and build/test/CI commands — live in
[`docs/development.md`](docs/development.md). User-facing configuration, operations,
troubleshooting and the JSON contract live in `docs/configuration.md`,
`docs/operations.md`, `docs/troubleshooting.md` and `docs/json-contract.md`; the full
command reference is `man/gitspace.1`.

## Known limits

- External checkouts are index-only: `unlink` forgets them and a later reindex cannot
  rediscover them unless you `scan`/`link` again.
- Submodules are checked out as empty directories; LFS pointer files are checked out verbatim.
- `scan` does not follow symlinks.
- Stable checkout IDs survive normal reruns and reindexes, but not deletion of the index;
  workspace identity is recovered from markers.
- `workspace ls` lists active workspaces by default; `--all` includes snoozed workspaces.
  Torn-down workspaces are kept in the index for audit but are not listed as active.
- `doctor fix` prunes worktree metadata and repairs mirrors/paths; use `doctor reindex` to
  reconcile missing checkout rows.
- The occupied-branch dialog has unit and strategy coverage plus a PTY smoke test; a fully
  automated PTY suite is not in place. The non-TTY and `--json` contracts are tested.
- `GITSPACE_NO_PROMPT=1` forces non-interactive behaviour even when stdin is a terminal.
- `--dry-run` does not fetch, even with `--fetch`; it reports what the current mirror can do.
- A partial run with **no** successful member returns the original error and writes no marker.
- Borrowing a checkout that is owned by another workspace is allowed; `workspace rm` refuses
  to remove a checkout that is still referenced by another active workspace.
- `exec` and `run` are intentionally non-interactive; `shell` needs a terminal unless `-c` is
  used.

## Future ideas

Handoff and richer agent/MCP integration are discussed in `docs/agent-workspaces.md` as
non-committal future ideas. Current scope is the local CLI and its machine contract; see
`docs/development.md` for the maintainer design notes and benchmarks.

## License

Mozilla Public License 2.0. See [LICENSE](LICENSE) and [REUSE.toml](REUSE.toml).

# Operations: data, backup, restore and upgrades

This runbook describes which gitspace data is durable, which is disposable, and
how to back up, restore or upgrade safely. All commands assume the configured
project and data roots; check them with `gitspace config --json`.

## Durable vs. disposable data

| Path | Kind | Notes |
|---|---|---|
| `$XDG_CONFIG_HOME/gitspace/config.toml` (or `$GITSPACE_CONFIG`) | durable | main configuration; back up with the data directory |
| `<data>/projects.toml` | durable | project definitions (name, path, members, branch template, default ref) |
| `<data>/repos/<sha256>.git` | durable | bare mirrors; for **local** repositories this may be the only copy, and local mirrors are bundled to `<data>/trash/repos/` before removal |
| `<data>/repos/remotes.txt` | metadata/cache | readable mirror index; rebuilt from mirrors on `doctor reindex` |
| `<data>/trust.json` | durable, machine-local | hook/task trust hashes; never imported from bundles; mode 0600 |
| `<project.path>/<topic>/.gitspace.json` | durable | workspace marker; authoritative for workspace membership and metadata |
| `<project.path>/.gitspace-project.json` | durable | project marker (project name/path) |
| project/workspace `.env`, `.env.secrets`, `.env.local`, `.envrc.local` | durable | user/secret files; not included wholesale in bundles (project env values and secret keys only) |
| owned worktree directories under `<projects.root>` | durable | uncommitted work lives here; borrowed checkouts are symlinks to external directories |
| `<data>/index.sqlite3` (+ `-wal`, `-shm`) | disposable | SQLite cache; rebuild from mirrors and markers with `gitspace doctor reindex` |
| completion cache/stamp under `<data>`/XDG cache | disposable | regenerated on demand; a missing or stale cache only costs latency |
| `<data>/trash/` | archive | backups created by safety paths; grows until you clean it manually (see below) |
| `<data>/rebase.json` | recovery journal | rollback record for the last rebase batch; safe to keep, remove after no longer needed |
| `<data>/teardown/` | recovery journal | in-progress workspace teardown intent; normally removed on completion, keep while recovering an interrupted teardown |
| `refs/gitspace/keep/...` inside mirrors | archive | anchored commits/branches kept before destructive operations; prune with `gitspace doctor keep prune` after review |

The `.env*` files can contain plaintext secrets; back them up only to encrypted,
access-controlled storage and do not paste env/secret JSON output into shared CI logs.

## Consistent backup

1. Prefer quiescing writers: stop running gitspace commands (or take a
   filesystem snapshot) so mirrors, worktrees and markers are consistent.
2. Back up the configuration file, the entire `<data>` directory (including
   `projects.toml`, `repos/`, `trust.json`, `trash/` and journals) and all
   project/workspace directories under `<projects.root>` (including `.env*` and
   `.gitspace.json` / `.gitspace-project.json` files, including untracked files).
3. SQLite runs in WAL mode; either close/quiesce gitspace before copying
   `index.sqlite3` or omit the database files entirely. The index is disposable
   and will be rebuilt on restore, so omitting it is the simplest consistent
   backup.
4. For local repositories, remember that the bare mirror under
   `<data>/repos/<sha256>.git` is part of the backup; copies of only the worktree
   directories are not a complete backup of the repository identity/history.

## Restore

1. Restore the configuration and `<data>` directory (mirrors, `projects.toml`,
   `trust.json`, optionally `trash/` and journals) and the project/workspace
   directories at their original paths. Paths are stored in configuration and
   markers; restoring to different paths requires editing the configuration or
   recreating projects/workspaces.
2. Ensure `<data>` and `<projects.root>` exist and are writable.
3. Run `gitspace doctor reindex` to rebuild the disposable SQLite index from the
   mirrors and workspace markers.
4. Run `gitspace doctor check` and inspect any issues; then verify workspaces with
   `gitspace ls --refresh` and hooks/tasks trust with `gitspace hooks ls` /
   `gitspace tasks ls` (trust is machine-local and must be re-approved on a new
   machine).
5. If a teardown was interrupted, re-run the corresponding `gitspace workspace
   rm ...`; the teardown journal resumes pending membership/branch cleanup
   idempotently. If a rebase was interrupted, use `gitspace rebase --continue`
   (or `--abort --yes` where the journal allows rollback).

## Trash retention and archives

`<data>/trash/workspaces/...` contains archived workspace markers, env files,
`tracked.patch`, `untracked.tar.gz`, `info.json` and keep-ref metadata for risky
removals. `<data>/trash/repos/` contains local-repository bundles and mirror
quarantine directories from `repo rm`. Trash is intentionally never deleted
automatically; review and remove old entries manually or with your normal backup
retention policy. Keep refs under `refs/gitspace/keep/` are listed and pruned
explicitly with `gitspace doctor keep ls` / `gitspace doctor keep prune`.

## Upgrades and schema versions

Configuration (`schema_version = 1`), project files, workspace markers, trust
records and bundles (`config export`, `schema_version = 1`) are versioned. On
load, an unsupported or missing schema produces an `invalid_config` /
`unsupported schema` error instead of guessing; fix the file or keep using the
matching gitspace version. Upgrade procedure:

1. Back up as described above.
2. Install the new binary (`make build && make install`, or `make burrito`); existing data directories are
   used in place. `gitspace doctor reindex` may be run after an upgrade to
   rebuild the cache; index migrations run automatically under a lock on start.
3. For Burrito standalone binaries: the extracted payload is cached by app
   version under `$XDG_DATA_HOME/.burrito/...`. Bump the version for packaged
   builds, or remove the old extracted cache directory after replacing the
   binary; otherwise the old payload can keep running. See
   `docs/development.md` for the maintainer packaging notes.
4. After upgrade, run `gitspace doctor check --json` and a quick `gitspace ls
   --refresh` to verify mirrors and markers.

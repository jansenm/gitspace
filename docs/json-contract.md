# JSON output contract

Every command that accepts `--json` writes one JSON document to stdout (the only
exceptions are documented below). `schema_version` is global; breaking changes
to field names, types or meanings bump it. Additive fields are non-breaking.

## Envelope

Success:

```json
{"schema_version": 1, "ok": true, "data": {}}
```

Failure:

```json
{"schema_version": 1, "ok": false, "error": {"code": "usage", "message": "…", "hint": null, "details": {}}}
```

Partial execution (always exit 7):

```json
{"schema_version": 1, "ok": false, "partial": true, "data": {}, "error": {"code": "conflict", "message": "…", "hint": "…", "details": {}}}
```

`error.code` is one of `error`, `usage`, `not_found`, `ambiguous`, `conflict`,
`branch_occupied`, `refused`, `confirmation_required`, `partial`, `not_configured`,
`invalid_config`. Exit codes are `0` success, `1` unclassified error, `2` usage,
`3` not found/ambiguous, `4` conflict/occupied, `5` refused, `6` confirmation
required, `7` partial/invalid configuration. A partial result always exits `7`;
its `error.code` retains the underlying cause when there is a single one.

## JSON support by command

| Command group | `--json` behavior |
|---|---|
| `gitspace`, `ls`, `show`, `status`, `path`, `env`, `exec`, `run`, `direnv`, `log`, `checkout`/`co`, `fetch`, `push`, `rebase`, `base`, `workspace *`, `project *`, `repo *`, `doctor *`, `scan`, `link`, `unlink`, `setup`, `hooks *`, `tasks *` | standard envelope |
| `config list/get/set/import` | standard envelope; `config export` is an exception below |
| `shell` | rejected with usage error (exit 2); streams shell I/O |
| `env --shell` | rejected with usage error (exit 2); prints shell export lines |
| `config export` | rejected with usage error when `--json` is combined; without `--json` its stdout is the raw versioned bundle JSON |
| `completion bash\|zsh\|fish` | prints a shell completion script, not a JSON envelope |
| `help`, `version`, `__complete` | meta/plumbing output, not a JSON envelope |

JSON output keeps stdout a single document; diagnostics, hook output and
`--verbose`/`--trace`/`--trace-git` git argv may still appear on stderr.

## Field conventions and deprecated aliases

- `workspace` and `work` are both emitted by `checkout`/`co`; **`work` is
  deprecated** and may be removed in a future schema version. Use `workspace`.
- `checkout`/`co` emits both `marker` and `marker_path`; **`marker` is
  deprecated** and may be removed in a future schema version. Use `marker_path`.
- `ls`/`status` checkout objects use `head_sha`, `branch`, `detached`, `path`;
  command summaries such as `co`, `push` and `rebase` use `head` for the same
  commit id when they describe a created/updated worktree.
- `-v`/`--verbose`/`-vv` only change text rendering. JSON always carries
  complete records and never includes renderer metadata such as `verbose` or
  `verbose_level`.
- `json_safe/1` converts known structs (DateTime, NaiveDateTime) and maps/lists/
  tuples; PIDs, references, functions and other unsupported runtime values raise
  instead of silently becoming `null`.
- **Secrets warning:** `--json` is not a redacted view. `project env ls --json`
  and `workspace env ls --json` (including `--local`) return plaintext values by
  default. `project secret ls --json` returns keys only unless `--values` is
  given; with `--values` plaintext secrets are included. Verbosity flags never
  reveal secret values without `--values`. `env --json` omits
  `value` unless `--values` is given; with `--values` it returns resolved
  plaintext values (including allowlisted process-variable interpolation).

## Command data fields

`data` is always an object; lists inside it are stable unless marked optional.

| Command | Top-level `data` fields |
|---|---|
| `gitspace` (inbox) | `counts`, `needs`, `working`, `snoozed`, `include_snoozed`, `refresh` (`mode`, `limit`, `unknown`, `refreshed`, `pending`) |
| `ls` | `checkouts` (or `workspaces` with `--summary`), `paths` |
| `show` | `workspace` / `checkout` / `repo` + `checkouts` / project definition (`name`, `path`, `source`, `description`, `branch_template`, `default_ref`, `config_repo`) + `members` + `workspaces` |
| `status` | `workspace` + `refreshed`, `checkout`, `project` + `checkouts`, or `repo` + `checkouts` |
| `path` | `path`, `kind`, `target`, optional `handle` |
| `env` | `mode`, `path`, `context`, `entries` (`key`, optional `value`, `source`), `files`, `layers`, `envrc_locals`, `watch`, `warnings` |
| `shell` | rejected with `--json` |
| `exec` | `workspace`, `command`, `dry_run`, `results` (`member`, `status`, `reason`, `output`) |
| `run` | `workspace`, `task`, `order`, `ran`, `failed`, `skipped` |
| `direnv` | `targets` / written plans (`target`, `path`, `body`) without `--write`; with `--write`: `dry_run`, `plans` (`target`, `path`), `skipped` (`target`, `path`) |
| `log` | `target`, `directions`, `limit`, `entries` with `branch_commits`, `outgoing`, `incoming` sides |
| `checkout`/`co` | `project`, `topic`, `workspace`, `work` (deprecated), `path`, `marker` (deprecated), `marker_path`, `ref`, `labels`, `description`, `base`, `dry_run`, `created`, `direnv`, `direnv_error`, `setup`, `setup_error`, `members`, `reused` |
| `fetch` | `fetched`, `failed`, `inline`, `prune`, `tags`, `force`, target metadata |
| `push` | `entries` (`handle`, `path`, `repo`, `ownership`, `status`, `remote`, `branch`, `upstream`, `commits`, `reason`, `hint`, `note`, `force`) |
| `rebase` | `mode`, `fetched`, `entries` (`handle`, `path`, `repo`, `ownership`, `status`, `branch`, `upstream`, `old_head`, `new_head`, `commits`, `files`, `hint`) |
| `base` | `entries` (`handle`, `repo`, `path`, `branch`, `base`, `source`) |
| `workspace` | subcommands: create/update result (`marker_path`, `members`, …), `workspaces` with `member_details` (`name`, `repo`, `remote_key`, `ownership`, `role`, `branch`, `detached`, `head_sha`, `path`), `manifest` (`workspace`, `project`, `topic`, `path`, `marker_path`, `labels`, `description`, `members`, `shape`), env entries/path (`kind`, `path`, `values`), labels, lifecycle summaries |
| `project` | `projects` / `project`, `repos`, `workspace_names`, `config_repo`, `branch_template`, `default_ref`, env/secret `entries`, `path`, `kind`, `values` |
| `repo` | `repos` / `repo`, `checkouts`, `branches`, fetch/add/remove summaries |
| `doctor` | check/fix/reindex/debug/keep reports (`ok`, `checks`, `issues`, `applied`, `reindex`, …) |
| `scan` | `entries` (`path`, `kind`, `repo`, `branch`, …) |
| `link` / `unlink` | checkout metadata (`path`, `repo`, `kind`, `source`, …) |
| `setup` | `config`, `created`, `warnings` |
| `hooks` | `workspace`, `hooks` (`identity`, `repo`, `member`, `kind`, `origin`, `checkout`, `source_checkout`, `path`, `dir`, `hash`, `trusted`, `executable`, `policy`, `policy_reason`) |
| `tasks` | `workspace`, `tasks` (`identity`, `repo`, `member`, `name`, `origin`, `source`, `checkout`, `source_checkout`, `path`, `script`, `command`, `description`, `hash`, `trusted`, `executable`, `wants`, `needs`) |
| `config` | `config_path`, `configured`, `values`, `sources`, `key`, `value`, `env_override`, bundle/import summaries |
| `completion` | shell script text (stdout, not JSON envelope) |

`config export` writes the raw bundle (`schema_version`, `app`, `exported_at`,
`projects`, `repos`, `skipped`) and `config import` returns a summary with
`repos`, `projects`, `warnings`, `env_files`, `secret_examples`, `created_repos`.

## Workspace manifest

`gitspace workspace manifest [TARGET] --json` describes one workspace from the
normal index/read model. It uses the same workspace target resolution and
errors as `show`, `status` and `ls` (workspace name, topic, `project/topic`,
path or omitted for the current directory; ambiguity is an error). Project
targets are rejected with a usage error. It does not mutate workspaces,
markers or checkouts. Without a target, the workspace containing the current
directory is used. A missing or empty index reports a normal `not_found` error
with a `gitspace doctor reindex` hint.

`data` fields:

- `workspace`, `project`, `topic`, `path`, `marker_path`, `labels`, `description`
- `members`: list of `name`, `repo`, `remote_key`, `ownership`, `role`,
  `rel_path`, `path`, `branch`, `ref`, `base`, `head_sha`, `git_dir`,
  `git_common_dir`
- `shape`: deterministically sorted list of member shape records

`remote_key` is the repository's immutable identity, not its fetch URL — a
`repo set-url` changes the address in the mirror and the index, never the
identity. The workspace marker used to spell the field `remote`; markers are
healed on read and only `remote_key` is written.

`members` is sorted by name/repo. `labels` is sorted. Owned members carry
`rel_path` relative to the workspace root and their absolute `path`; borrowed
members carry their absolute `path` and `rel_path: null`. Branch, head, labels,
role and `remote_key` come from the index read model; `ref` and the recorded
`base` come from the existing workspace marker and branch config. `git_dir` and
`git_common_dir` are resolved from the checkout's `.git` file or directory and
`commondir`.

`shape` records are `{name, repo_identity, ownership, role, location}` where
`repo_identity` is `remote_key` (falling back to the repository slug) and
`location` is the owned `rel_path` or the normalized absolute borrowed path.
Comparing shapes for move/fork compatibility is the consumer's job; gitspace
only emits the deterministic shape. On `-v`/`--verbose`/`-vv` the command stays
a list-like view and does not turn git tracing on; `--trace`/`--trace-git`
still prints git argv on stderr.

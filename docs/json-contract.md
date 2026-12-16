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

## JSON exceptions

`shell`, `env --shell` and `config export` reject `--json` with a usage error
(exit 2). `config export` already emits the raw versioned bundle JSON.

## Field conventions and deprecated aliases

- `workspace` and `work` are both emitted by `checkout`/`co`; **`work` is
  deprecated** and may be removed in a future schema version. Use `workspace`.
- `checkout`/`co` emits both `marker` and `marker_path`; **`marker` is
  deprecated** and may be removed in a future schema version. Use `marker_path`.
- `ls`/`status` checkout objects use `head_sha`, `branch`, `detached`, `path`;
  command summaries such as `co`, `push` and `rebase` use `head` for the same
  commit id when they describe a created/updated worktree.
- `json_safe/1` converts known structs (DateTime, NaiveDateTime) and maps/lists/
  tuples; PIDs, references, functions and other unsupported runtime values raise
  instead of silently becoming `null`.
- **Secrets warning:** `--json` is not a redacted view. `project env ls --json`
  and `workspace env ls --json` (including `--local`) return plaintext values by
  default. `project secret ls --json` returns keys only unless `--values` is
  given; with `--values` plaintext secrets are included. `env --json` omits
  `value` unless `--values` is given; with `--values` it returns resolved
  plaintext values (including allowlisted process-variable interpolation).

## Command data fields

`data` is always an object; lists inside it are stable unless marked optional.

| Command | Top-level `data` fields |
|---|---|
| `gitspace` (inbox) | `counts`, `needs`, `working`, `snoozed`, `include_snoozed`, `refresh` (`mode`, `limit`, `unknown`, `refreshed`, `pending`) |
| `ls` | `checkouts` (or `workspaces` with `--summary`), `verbose`, `paths` |
| `show` | `workspace` / `checkout` / `project` + `members` + `workspaces` / `repo` + `checkouts` |
| `status` | `workspace` + `refreshed`, `checkout`, `project` + `checkouts`, or `repo` + `checkouts` |
| `path` | `path`, `exists` |
| `env` | `mode`, `path`, `context`, `entries` (`key`, optional `value`, `source`), `files`, `layers`, `watch`, `warnings` |
| `shell` | rejected with `--json` |
| `exec` | `workspace`, `command`, `dry_run`, `results` (`member`, `status`, `reason`, `output`) |
| `run` | `workspace`, `task`, `order`, `ran`, `failed`, `skipped` |
| `direnv` | `targets` / written plans (`target`, `path`, `body`) |
| `log` | `target`, `directions`, `limit`, `entries` with `branch_commits`, `outgoing`, `incoming` sides |
| `checkout`/`co` | `project`, `topic`, `workspace`, `work` (deprecated), `path`, `marker` (deprecated), `marker_path`, `ref`, `labels`, `description`, `base`, `dry_run`, `created`, `direnv`, `direnv_error`, `setup`, `setup_error`, `members`, `reused` |
| `fetch` | `fetched`, `failed`, `inline`, `prune`, `tags`, `force`, target metadata |
| `push` | `entries` (`handle`, `path`, `repo`, `ownership`, `status`, `remote`, `branch`, `upstream`, `commits`, `reason`, `hint`, `note`, `force`) |
| `rebase` | `mode`, `fetched`, `entries` (`handle`, `path`, `repo`, `ownership`, `status`, `branch`, `upstream`, `old_head`, `new_head`, `commits`, `files`, `hint`) |
| `base` | `entries` (`handle`, `repo`, `path`, `branch`, `base`, `source`) |
| `workspace` | subcommands: create/update result (`marker_path`, `members`, …), `workspaces`, env/project entries, labels, lifecycle summaries |
| `project` | `projects` / `project`, env/secret `entries`, `path`, `kind`, `values` |
| `repo` | `repos` / `repo`, `checkouts`, `branches`, fetch/add/remove summaries |
| `doctor` | check/fix/reindex/debug/keep reports (`ok`, `checks`, `issues`, `applied`, `reindex`, …) |
| `scan` | `entries` (`path`, `kind`, `repo`, `branch`, …) |
| `link` / `unlink` | checkout metadata (`path`, `repo`, `kind`, `source`, …) |
| `setup` | `config`, `created`, `warnings` |
| `hooks` | `workspace`, `hooks` (`repo`, `member`, `kind`, `hash`, `trusted`, `executable`, `policy`) |
| `tasks` | `workspace`, `tasks` (`member`, `repo`, `name`, `source`, `trusted`, `executable`, `wants`, `needs`, `path`) |
| `config` | `config_path`, `configured`, `values`, `sources`, `key`, `value`, `env_override`, bundle/import summaries |
| `completion` | shell script text (stdout, not JSON envelope) |

`config export` writes the raw bundle (`schema_version`, `app`, `exported_at`,
`projects`, `repos`, `skipped`) and `config import` returns a summary with
`repos`, `projects`, `warnings`, `env_files`, `secret_examples`, `created_repos`.

defmodule Gitspace.CLI.Spec do
  @moduledoc """
  Single source for the command surface.

  Help, completion and the manpage check derive names, aliases, subcommands and
  flags from this module. Prose help still lives next to the command
  implementation, but the structure must not be duplicated. Tests verify that
  every declared flag appears in help and the manpage, is offered by shell
  completion, and is accepted by the command parser.
  """

  @type flag :: {atom(), :boolean | :string | :integer | :keep}
  @type subcommand :: %{
          name: String.t(),
          aliases: [String.t()],
          summary: String.t(),
          usage: [String.t()],
          flags: [flag()],
          subcommands: [t()],
          hidden: boolean()
        }
  @type t :: %{
          name: String.t(),
          aliases: [String.t()],
          group: atom(),
          summary: String.t(),
          usage: [String.t()],
          flags: [flag()],
          subcommands: [subcommand()],
          hidden: boolean()
        }

  @global_flags ~w(--json --no-color --verbose -v -vv --trace --trace-git --yes --include-snoozed --help --version -h)

  @json_exceptions [
    %{
      command: "shell",
      reason: "streams shell output; use `gitspace exec --json` for structured results"
    },
    %{
      command: "env --shell",
      reason:
        "prints shell export lines; use `gitspace env --values --json` for structured values"
    },
    %{
      command: "config export",
      reason: "emits the raw versioned bundle JSON; use --output FILE or redirect stdout"
    }
  ]

  @flag_aliases %{"c" => "-c"}

  @shorts %{
    "ls" => "ls",
    "show" => "show <target>",
    "status" => "status <target>",
    "path" => "path <target>",
    "log" => "log <target>",
    "env" => "env [target]",
    "shell" => "shell [target] [-c CMD]",
    "direnv" => "direnv [target] [--write]",
    "hooks" => "hooks ls|allow|revoke [target]",
    "checkout" => "checkout <project>[@<ref>]",
    "fetch" => "fetch [target...]",
    "push" => "push <target>...",
    "rebase" => "rebase [target...]",
    "base" => "base <target> [<ref>]",
    "workspace" =>
      "workspace new|add|env|label|manifest|setup|destroy|ls|edit|snooze|unsnooze|rm",
    "project" => "project new|env|secret|ls|edit|add|remove|rm",
    "repo" => "repo init|import|add|ls|branches|fetch|rm|alias|set-url",
    "doctor" => "doctor check|fix|reindex|debug|keep",
    "scan" => "scan [path...]",
    "link" => "link <path>",
    "unlink" => "unlink <path>",
    "setup" => "setup",
    "config" => "config list|get|set|export|import",
    "completion" => "completion bash|zsh|fish"
  }

  @commands [
    %{
      name: "ls",
      aliases: [],
      group: :inspect,
      summary: "indexed checkouts",
      usage: [
        "gitspace ls [--repo R] [--workspace W] [--project P] [--topic T]",
        "            [--label L] [--state S] [--kind K] [--source S]",
        "            [--all] [--snoozed] [--summary] [--refresh] [--verbose|-v|-vv] [--paths]"
      ],
      flags: [
        repo: :string,
        workspace: :string,
        project: :string,
        topic: :string,
        label: :string,
        state: :string,
        kind: :string,
        source: :string,
        all: :boolean,
        snoozed: :boolean,
        summary: :boolean,
        verbose: :boolean,
        paths: :boolean,
        refresh: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "show",
      aliases: [],
      group: :inspect,
      summary: "identity and definition",
      usage: [
        "gitspace show <workspace|workspace:member|checkout|repo|project>",
        "            [--refresh] [--verbose|-v|-vv]"
      ],
      flags: [refresh: :boolean, verbose: :boolean],
      subcommands: [],
      hidden: false
    },
    %{
      name: "status",
      aliases: [],
      group: :inspect,
      summary: "live state, files and diffs",
      usage: [
        "gitspace status <target> [--refresh]",
        "gitspace status <target> --long [--diff] [--diff-lines N]"
      ],
      flags: [refresh: :boolean, long: :boolean, diff: :boolean, diff_lines: :integer],
      subcommands: [],
      hidden: false
    },
    %{
      name: "path",
      aliases: [],
      group: :inspect,
      summary: "print a checkout path",
      usage: ["gitspace path <workspace|workspace:member|checkout|repo|project>"],
      flags: [],
      subcommands: [],
      hidden: false
    },
    %{
      name: "env",
      aliases: [],
      group: :inspect,
      summary: "resolved project and repo environment",
      usage: ["gitspace env [target] [--values|--shell] [--no-source]"],
      flags: [values: :boolean, shell: :boolean, no_source: :boolean],
      subcommands: [],
      hidden: false
    },
    %{
      name: "shell",
      aliases: [],
      group: :work,
      summary: "open a shell or run a command with env",
      usage: [
        "gitspace shell [target]",
        "gitspace shell [target] -c COMMAND",
        "gitspace shell [target] [--shell PATH] [--no-env]"
      ],
      flags: [c: :string, shell: :string, no_env: :boolean],
      subcommands: [],
      hidden: false
    },
    %{
      name: "exec",
      aliases: [],
      group: :work,
      summary: "run a command in every workspace member",
      usage: [
        "gitspace exec [target] -- <command>",
        "gitspace exec [target] [--only M] [--exclude M] [--jobs N] [--keep-going] [--dry-run] [--json] -- <command>"
      ],
      flags: [
        only: :keep,
        exclude: :keep,
        jobs: :integer,
        keep_going: :boolean,
        dry_run: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "run",
      aliases: [],
      group: :work,
      summary: "run a repository task across a workspace",
      usage: [
        "gitspace run <task> [target]",
        "gitspace run <task> [target] [--only M] [--exclude M] [--require-all]",
        "gitspace run <task> [target] [--jobs N] [--no-deps] [--keep-going] [--dry-run] [--json] [-- args...]"
      ],
      flags: [
        only: :keep,
        exclude: :keep,
        jobs: :integer,
        require_all: :boolean,
        no_deps: :boolean,
        keep_going: :boolean,
        dry_run: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "direnv",
      aliases: [],
      group: :work,
      summary: "generate resolver-backed .envrc files for direnv",
      usage: [
        "gitspace direnv [target]",
        "gitspace direnv [target] --write [--force] [--dry-run]",
        "gitspace direnv <workspace> --write --members",
        "gitspace direnv --write --all [--force] [--dry-run]"
      ],
      flags: [
        write: :boolean,
        force: :boolean,
        members: :boolean,
        all: :boolean,
        dry_run: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "log",
      aliases: [],
      group: :inspect,
      summary: "branch, outgoing and incoming commits",
      usage: [
        "gitspace log <workspace|workspace:member|checkout|repo>",
        "            [--branch-commits|--outgoing|--incoming|--both]",
        "            [--limit N|--all] [--fetch]"
      ],
      flags: [
        branch_commits: :boolean,
        branch: :boolean,
        outgoing: :boolean,
        incoming: :boolean,
        both: :boolean,
        limit: :integer,
        all: :boolean,
        fetch: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "checkout",
      aliases: ["co"],
      group: :work,
      summary: "check out a project topic (co = alias)",
      usage: [
        "gitspace checkout <project>[@<ref>] [--topic T] [--only M,...] [--exclude M,...]",
        "                              [--as-is] [--branch B] [--base REF] [--detach]",
        "                              [--as [REPO=]DIR]... [--label L]... [--description D]",
        "                              [--fetch] [--dry-run] [--setup|--no-setup] [--json]"
      ],
      flags: [
        topic: :string,
        only: :keep,
        exclude: :keep,
        as: :keep,
        as_is: :boolean,
        branch: :string,
        base: :string,
        detach: :boolean,
        label: :keep,
        description: :string,
        fetch: :boolean,
        dry_run: :boolean,
        setup: :boolean,
        no_setup: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "fetch",
      aliases: [],
      group: :work,
      summary: "fetch mirrors for targets",
      usage: [
        "gitspace fetch [<workspace|workspace:member|checkout|repo|project>...]",
        "               [--all] [--prune|--no-prune] [--tags|--no-tags] [--force]"
      ],
      flags: [
        all: :boolean,
        prune: :boolean,
        no_prune: :boolean,
        tags: :boolean,
        no_tags: :boolean,
        force: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "push",
      aliases: [],
      group: :work,
      summary: "push the checked-out branch",
      usage: [
        "gitspace push <workspace|workspace:member|checkout|repo|project>...",
        "             [--dry-run] [--remote NAME] [--force|--force-with-lease]"
      ],
      flags: [
        dry_run: :boolean,
        remote: :string,
        force: :boolean,
        force_with_lease: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "rebase",
      aliases: [],
      group: :work,
      summary: "rebase worktrees onto their base",
      usage: [
        "gitspace rebase [<workspace|workspace:member|checkout|repo|project>...] [--fetch]",
        "                [--verify|--no-verify] [--ff|--no-ff]",
        "                [--autostash|--no-autostash] [--autosquash|--no-autosquash]",
        "                [--upstream]",
        "gitspace rebase --all [--fetch] [--verify|--no-verify] [--ff|--no-ff]",
        "                [--autostash|--no-autostash] [--autosquash|--no-autosquash]",
        "                [--upstream]",
        "gitspace rebase --project <name> [--project <name>]... [--fetch]",
        "                [--verify|--no-verify] [--ff|--no-ff]",
        "                [--autostash|--no-autostash] [--autosquash|--no-autosquash]",
        "                [--upstream]",
        "gitspace rebase [<target>...|--all|--project <name>...] --continue",
        "gitspace rebase [<target>...|--all|--project <name>...] --abort [--yes]"
      ],
      flags: [
        fetch: :boolean,
        continue: :boolean,
        abort: :boolean,
        all: :boolean,
        project: :keep,
        verify: :boolean,
        ff: :boolean,
        autostash: :boolean,
        autosquash: :boolean,
        upstream: :boolean
      ],
      subcommands: [],
      hidden: false
    },
    %{
      name: "base",
      aliases: [],
      group: :work,
      summary: "show or change the rebase base",
      usage: [
        "gitspace base <target>",
        "gitspace base <target> <ref>",
        "gitspace base <target> --clear"
      ],
      flags: [clear: :boolean],
      subcommands: [],
      hidden: false
    },
    %{
      name: "workspace",
      aliases: [],
      group: :workspace,
      summary: "workspaces, members and labels",
      usage: ["gitspace workspace <command> [options]"],
      flags: [],
      subcommands: [
        %{
          name: "new",
          aliases: [],
          summary: "create a workspace with explicit members",
          usage: [
            "gitspace workspace new [<project>@]<topic> [--own <repo>[@<ref>]]...",
            "    [--borrow <repo>[@<ref>]]... [--from <workspace>] [--branch B]",
            "    [--base REF] [--as-is] [--label L]... [--description D]",
            "    [--as <repo>=<dir>]... [--fetch] [--dry-run]",
            "    [--setup|--no-setup] [--json]"
          ],
          flags: [
            own: :keep,
            borrow: :keep,
            as: :keep,
            branch: :string,
            base: :string,
            from: :string,
            as_is: :boolean,
            label: :keep,
            description: :string,
            fetch: :boolean,
            dry_run: :boolean,
            setup: :boolean,
            no_setup: :boolean
          ],
          subcommands: [],
          hidden: false
        },
        %{
          name: "add",
          aliases: [],
          summary: "add members to an existing workspace",
          usage: [
            "gitspace workspace add <workspace> [--own <repo>[@<ref>]]...",
            "    [--borrow <repo>[@<ref>]]... [--branch B] [--base REF] [--as-is]",
            "    [--as <repo>=<dir>]... [--fetch] [--dry-run] [--setup|--no-setup] [--json]"
          ],
          flags: [
            own: :keep,
            borrow: :keep,
            as: :keep,
            branch: :string,
            base: :string,
            as_is: :boolean,
            fetch: :boolean,
            dry_run: :boolean,
            setup: :boolean,
            no_setup: :boolean
          ],
          subcommands: [],
          hidden: false
        },
        %{
          name: "setup",
          aliases: [],
          summary: "run setup hooks",
          usage: ["gitspace workspace setup [workspace] [--force]"],
          flags: [force: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "destroy",
          aliases: [],
          summary: "run destroy hooks",
          usage: ["gitspace workspace destroy [workspace] [--force]"],
          flags: [force: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "label",
          aliases: [],
          summary: "manage workspace labels",
          usage: [
            "gitspace workspace label add <workspace> <label>...",
            "gitspace workspace label rm <workspace> <label>...",
            "gitspace workspace label set <workspace> [<label>...]",
            "gitspace workspace label ls <workspace> [--verbose|-v|-vv]"
          ],
          flags: [],
          subcommands: [
            %{
              name: "add",
              aliases: [],
              summary: "add labels",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            },
            %{
              name: "rm",
              aliases: [],
              summary: "remove labels",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            },
            %{
              name: "set",
              aliases: [],
              summary: "replace labels",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            },
            %{
              name: "ls",
              aliases: [],
              summary: "list labels",
              usage: ["gitspace workspace label ls <workspace> [--verbose|-v|-vv]"],
              flags: [verbose: :boolean],
              subcommands: [],
              hidden: false
            }
          ],
          hidden: false
        },
        %{
          name: "ls",
          aliases: [],
          summary: "list workspaces",
          usage: [
            "gitspace workspace ls [--project P] [--label L] [--all] [--snoozed] [--refresh] [--verbose|-v|-vv] [--paths] [--json]"
          ],
          flags: [
            project: :string,
            label: :string,
            all: :boolean,
            snoozed: :boolean,
            paths: :boolean,
            refresh: :boolean,
            verbose: :boolean
          ],
          subcommands: [],
          hidden: false
        },
        %{
          name: "manifest",
          aliases: [],
          summary: "print the indexed workspace manifest",
          usage: ["gitspace workspace manifest [TARGET] [--json]"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "edit",
          aliases: [],
          summary: "change the description",
          usage: [
            "gitspace workspace edit <workspace> [--description D] [--clear-description]"
          ],
          flags: [description: :string, clear_description: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "snooze",
          aliases: [],
          summary: "hide a workspace from attention",
          usage: [
            "gitspace workspace snooze <workspace> [--for 7d|--until DATE] [--reason TEXT]"
          ],
          flags: [for: :string, until: :string, reason: :string],
          subcommands: [],
          hidden: false
        },
        %{
          name: "unsnooze",
          aliases: [],
          summary: "restore a snoozed workspace",
          usage: ["gitspace workspace unsnooze <workspace>"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "env",
          aliases: [],
          summary: "edit or list workspace environment",
          usage: [
            "gitspace workspace env edit [<workspace>] [--local]",
            "gitspace workspace env ls [<workspace>] [--local] [--verbose|-v|-vv] [--json]",
            "gitspace workspace env path [<workspace>] [--local]"
          ],
          flags: [],
          subcommands: [
            %{
              name: "edit",
              aliases: [],
              summary: "edit the env file",
              usage: [],
              flags: [local: :boolean],
              subcommands: [],
              hidden: false
            },
            %{
              name: "ls",
              aliases: [],
              summary: "list env keys and values",
              usage: ["gitspace workspace env ls [<workspace>] [--local] [--verbose|-v|-vv]"],
              flags: [local: :boolean, verbose: :boolean],
              subcommands: [],
              hidden: false
            },
            %{
              name: "path",
              aliases: [],
              summary: "print the env file path",
              usage: [],
              flags: [local: :boolean],
              subcommands: [],
              hidden: false
            }
          ],
          hidden: false
        },
        %{
          name: "rm",
          aliases: [],
          summary: "remove a workspace or member",
          usage: [
            "gitspace workspace rm <workspace>[:<member>] [--force] [--delete-branch]",
            "    [--destroy|--no-destroy] [--dry-run] [--yes] [--json]"
          ],
          flags: [
            force: :boolean,
            delete_branch: :boolean,
            destroy: :boolean,
            no_destroy: :boolean,
            dry_run: :boolean
          ],
          subcommands: [],
          hidden: false
        },
        %{
          name: "status",
          aliases: [],
          summary: "hidden alias for status <workspace>",
          usage: ["gitspace workspace status <workspace> [--refresh] [--json]"],
          flags: [refresh: :boolean, long: :boolean, diff: :boolean, diff_lines: :integer],
          subcommands: [],
          hidden: true
        }
      ],
      hidden: false
    },
    %{
      name: "project",
      aliases: [],
      group: :project,
      summary: "project definitions",
      usage: ["gitspace project <command> [options]"],
      flags: [],
      subcommands: [
        %{
          name: "new",
          aliases: [],
          summary: "create a project",
          usage: [
            "gitspace project new <name> [--repo <alias>]... [--at <path>]",
            "    [--description D] [--branch-template T] [--default-ref REF]",
            "    [--config-repo <repo>]"
          ],
          flags: [
            repo: :keep,
            at: :string,
            description: :string,
            branch_template: :string,
            default_ref: :string,
            config_repo: :string
          ],
          subcommands: [],
          hidden: false
        },
        %{
          name: "ls",
          aliases: [],
          summary: "list projects",
          usage: ["gitspace project ls [-v|-vv|--verbose] [--json]"],
          flags: [verbose: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "edit",
          aliases: [],
          summary: "change the description",
          usage: [
            "gitspace project edit [<name>] [--description D] [--clear-description]"
          ],
          flags: [description: :string, clear_description: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "config-repo",
          aliases: [],
          summary: "set, clear or show the project config repository",
          usage: [
            "gitspace project config-repo [<project>] [--clear]",
            "gitspace project config-repo <project> <repo>"
          ],
          flags: [clear: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "env",
          aliases: [],
          summary: "edit or list project environment",
          usage: [
            "gitspace project env edit [<project>]",
            "gitspace project env ls [<project>] [--verbose|-v|-vv] [--json]",
            "gitspace project env path [<project>]"
          ],
          flags: [],
          subcommands: [
            %{
              name: "edit",
              aliases: [],
              summary: "edit the env file",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            },
            %{
              name: "ls",
              aliases: [],
              summary: "list env keys and values",
              usage: ["gitspace project env ls [<project>] [--verbose|-v|-vv]"],
              flags: [verbose: :boolean],
              subcommands: [],
              hidden: false
            },
            %{
              name: "path",
              aliases: [],
              summary: "print the env file path",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            }
          ],
          hidden: false
        },
        %{
          name: "secret",
          aliases: [],
          summary: "edit or list project secrets",
          usage: [
            "gitspace project secret edit [<project>]",
            "gitspace project secret ls [<project>] [--values] [--verbose|-v|-vv] [--json]",
            "gitspace project secret path [<project>]"
          ],
          flags: [],
          subcommands: [
            %{
              name: "edit",
              aliases: [],
              summary: "edit the secret file",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            },
            %{
              name: "ls",
              aliases: [],
              summary: "list secret keys",
              usage: [
                "gitspace project secret ls [<project>] [--values] [--verbose|-v|-vv]"
              ],
              flags: [values: :boolean, verbose: :boolean],
              subcommands: [],
              hidden: false
            },
            %{
              name: "path",
              aliases: [],
              summary: "print the secret file path",
              usage: [],
              flags: [],
              subcommands: [],
              hidden: false
            }
          ],
          hidden: false
        },
        %{
          name: "add",
          aliases: [],
          summary: "add repositories",
          usage: ["gitspace project add <name> <repo>..."],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "remove",
          aliases: [],
          summary: "remove repositories",
          usage: ["gitspace project remove <name> <repo>..."],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "rm",
          aliases: [],
          summary: "remove the definition",
          usage: ["gitspace project rm <name> [--force] [--keep-directory]"],
          flags: [force: :boolean, keep_directory: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "show",
          aliases: [],
          summary: "hidden alias for show project:<name>",
          usage: [
            "gitspace project show [<name>] [--refresh] [--verbose|-v|-vv] [--json]"
          ],
          flags: [refresh: :boolean, verbose: :boolean],
          subcommands: [],
          hidden: true
        }
      ],
      hidden: false
    },
    %{
      name: "repo",
      aliases: [],
      group: :repo,
      summary: "mirrors and repositories",
      usage: ["gitspace repo <command> [options]"],
      flags: [],
      subcommands: [
        %{
          name: "init",
          aliases: [],
          summary: "create an empty local repository",
          usage: ["gitspace repo init <name> [--branch B] [--topic T] [--path P]"],
          flags: [branch: :string, topic: :string, path: :string],
          subcommands: [],
          hidden: false
        },
        %{
          name: "import",
          aliases: [],
          summary: "adopt a local clone",
          usage: ["gitspace repo import <path> [--name N] [--no-link]"],
          flags: [name: :string, no_link: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "add",
          aliases: [],
          summary: "register a remote-backed repository",
          usage: [
            "gitspace repo add <url-or-path> [--name N] [--remote NAME]",
            "    [--project P] [--no-fetch]"
          ],
          flags: [name: :string, remote: :string, project: :string, no_fetch: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "ls",
          aliases: [],
          summary: "list repositories",
          usage: ["gitspace repo ls [--verbose|-v|-vv] [--refresh]"],
          flags: [refresh: :boolean, verbose: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "branches",
          aliases: [],
          summary: "list branches and tags",
          usage: [
            "gitspace repo branches <repo> [--match GLOB|--regex RE] [--tags]",
            "                          [--verbose|-v|-vv]"
          ],
          flags: [match: :string, regex: :string, tags: :boolean, verbose: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "fetch",
          aliases: [],
          summary: "fetch a mirror, a project or all mirrors",
          usage: [
            "gitspace repo fetch <repo|project>|--all [--prune|--no-prune] [--tags|--no-tags] [--force]"
          ],
          flags: [
            all: :boolean,
            prune: :boolean,
            no_prune: :boolean,
            tags: :boolean,
            no_tags: :boolean,
            force: :boolean
          ],
          subcommands: [],
          hidden: false
        },
        %{
          name: "rm",
          aliases: [],
          summary: "remove a mirror",
          usage: ["gitspace repo rm <repo> [--force] [--dry-run] [--yes]"],
          flags: [force: :boolean, dry_run: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "alias",
          aliases: [],
          summary: "change the alias",
          usage: ["gitspace repo alias <repo> <name>"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "set-url",
          aliases: [],
          summary: "change the fetch or push URL",
          usage: ["gitspace repo set-url <repo> <url> [--push] [--no-fetch]"],
          flags: [push: :boolean, no_fetch: :boolean],
          subcommands: [],
          hidden: false
        }
      ],
      hidden: false
    },
    %{
      name: "doctor",
      aliases: [],
      group: :maintain,
      summary: "health, repair and index maintenance",
      usage: ["gitspace doctor [check|fix|reindex|keep] [options]"],
      flags: [],
      subcommands: [
        %{
          name: "check",
          aliases: [],
          summary: "check health",
          usage: ["gitspace doctor check"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "fix",
          aliases: [],
          summary: "repair problems",
          usage: ["gitspace doctor fix"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "reindex",
          aliases: [],
          summary: "rebuild the index",
          usage: ["gitspace doctor reindex"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "debug",
          aliases: [],
          summary: "version, branch, commit and build time",
          usage: ["gitspace doctor debug"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "keep",
          aliases: [],
          summary: "inspect or prune keep refs",
          usage: [
            "gitspace doctor keep ls [target...] [--verbose|-v|-vv]",
            "gitspace doctor keep prune [--older-than DAYS] [--dry-run] [--gc] [--yes]"
          ],
          flags: [],
          subcommands: [
            %{
              name: "ls",
              aliases: [],
              summary: "list keep refs",
              usage: ["gitspace doctor keep ls [target...] [--verbose|-v|-vv]"],
              flags: [verbose: :boolean],
              subcommands: [],
              hidden: false
            },
            %{
              name: "prune",
              aliases: [],
              summary: "prune keep refs",
              usage: [],
              flags: [older_than: :integer, dry_run: :boolean, gc: :boolean],
              subcommands: [],
              hidden: false
            }
          ],
          hidden: false
        }
      ],
      hidden: false
    },
    %{
      name: "scan",
      aliases: [],
      group: :maintain,
      summary: "discover existing clones and worktrees",
      usage: [
        "gitspace scan [path...] [--max-depth N] [--exclude GLOB]",
        "              [--verbose|-v|-vv]"
      ],
      flags: [max_depth: :integer, exclude: :keep, verbose: :boolean],
      subcommands: [],
      hidden: false
    },
    %{
      name: "link",
      aliases: [],
      group: :maintain,
      summary: "index an external checkout",
      usage: ["gitspace link <path> [--repo NAME]"],
      flags: [repo: :string],
      subcommands: [],
      hidden: false
    },
    %{
      name: "unlink",
      aliases: [],
      group: :maintain,
      summary: "forget an external checkout",
      usage: ["gitspace unlink <path>"],
      flags: [],
      subcommands: [],
      hidden: false
    },
    %{
      name: "setup",
      aliases: [],
      group: :maintain,
      summary: "choose data and projects directories",
      usage: ["gitspace setup [--data DIR] [--projects DIR] [--force]"],
      flags: [data: :string, projects: :string, force: :boolean],
      subcommands: [],
      hidden: false
    },
    %{
      name: "hooks",
      aliases: [],
      group: :maintain,
      summary: "inspect and trust repository hooks",
      usage: [
        "gitspace hooks ls [target] [--verbose|-v|-vv]",
        "gitspace hooks allow [target]",
        "gitspace hooks revoke [target]"
      ],
      flags: [],
      subcommands: [
        %{
          name: "ls",
          aliases: [],
          summary: "list discovered hooks",
          usage: ["gitspace hooks ls [target] [--verbose|-v|-vv]"],
          flags: [verbose: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "allow",
          aliases: [],
          summary: "trust the current hook hash",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "revoke",
          aliases: [],
          summary: "drop hook trust",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        }
      ],
      hidden: false
    },
    %{
      name: "tasks",
      aliases: [],
      group: :maintain,
      summary: "inspect and trust repository tasks",
      usage: [
        "gitspace tasks ls [target] [--verbose|-v|-vv]",
        "gitspace tasks init [target] [--force] [--dry-run]",
        "gitspace tasks allow [target]",
        "gitspace tasks revoke [target]"
      ],
      flags: [],
      subcommands: [
        %{
          name: "ls",
          aliases: [],
          summary: "list discovered tasks",
          usage: ["gitspace tasks ls [target] [--verbose|-v|-vv]"],
          flags: [verbose: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "init",
          aliases: [],
          summary: "suggest tasks from build files",
          usage: ["gitspace tasks init [<target>] [--force] [--dry-run]"],
          flags: [force: :boolean, dry_run: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "allow",
          aliases: [],
          summary: "trust the current task hash",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "revoke",
          aliases: [],
          summary: "drop task trust",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        }
      ],
      hidden: false
    },
    %{
      name: "config",
      aliases: [],
      group: :maintain,
      summary: "settings, projects and repos",
      usage: ["gitspace config <list|get|set|export|import> [options]"],
      flags: [],
      subcommands: [
        %{
          name: "list",
          aliases: [],
          summary: "show effective configuration",
          usage: ["gitspace config list [--verbose|-v|-vv]"],
          flags: [verbose: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "get",
          aliases: [],
          summary: "read one setting",
          usage: ["gitspace config get <key>"],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "set",
          aliases: [],
          summary: "change one setting",
          usage: ["gitspace config set <key> <value> [--force]"],
          flags: [force: :boolean],
          subcommands: [],
          hidden: false
        },
        %{
          name: "export",
          aliases: [],
          summary: "write a project and repo bundle",
          usage: ["gitspace config export [--output FILE]"],
          flags: [output: :string],
          subcommands: [],
          hidden: false
        },
        %{
          name: "import",
          aliases: [],
          summary: "create missing projects and repos",
          usage: ["gitspace config import <file|-> [--dry-run] [--no-fetch] [--yes]"],
          flags: [dry_run: :boolean, no_fetch: :boolean],
          subcommands: [],
          hidden: false
        }
      ],
      hidden: false
    },
    %{
      name: "completion",
      aliases: [],
      group: :maintain,
      summary: "print a shell completion script",
      usage: ["gitspace completion bash|zsh|fish"],
      flags: [],
      subcommands: [
        %{
          name: "bash",
          aliases: [],
          summary: "bash completion",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "zsh",
          aliases: [],
          summary: "zsh completion",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        },
        %{
          name: "fish",
          aliases: [],
          summary: "fish completion",
          usage: [],
          flags: [],
          subcommands: [],
          hidden: false
        }
      ],
      hidden: false
    },
    %{
      name: "help",
      aliases: [],
      group: :meta,
      summary: "show help",
      usage: ["gitspace help [command]"],
      flags: [],
      subcommands: [],
      hidden: true
    }
  ]

  @spec commands() :: [t()]
  def commands, do: @commands

  @spec command_names() :: [String.t()]
  def command_names do
    @commands
    |> Enum.reject(& &1.hidden)
    |> Enum.flat_map(&[&1.name | &1.aliases])
  end

  @spec completion_commands() :: [String.t()]
  def completion_commands, do: command_names() ++ ["help"]

  @spec command(String.t()) :: t() | nil
  def command(name) do
    Enum.find(@commands, fn command ->
      command.name == name or name in command.aliases
    end)
  end

  @spec visible_subcommands(t()) :: [subcommand()]
  def visible_subcommands(%{subcommands: subcommands}),
    do: Enum.reject(subcommands, & &1.hidden)

  @spec subcommand(String.t(), String.t()) :: subcommand() | nil
  def subcommand(command_name, subcommand_name) do
    with %{subcommands: subcommands} <- command(command_name) do
      Enum.find(subcommands, &(&1.name == subcommand_name or subcommand_name in &1.aliases))
    end
  end

  @spec flag_names(String.t(), String.t() | nil) :: [String.t()]
  def flag_names(command_name, subcommand_name \\ nil) do
    command_name
    |> flag_options(subcommand_name)
    |> Enum.map(&elem(&1, 0))
  end

  @doc "Flag options and their value types for a command or subcommand."
  @spec flag_options(String.t(), String.t() | nil) :: [{String.t(), flag()}]
  def flag_options(command_name, subcommand_name \\ nil) do
    case {command(command_name), subcommand_name} do
      {nil, _} ->
        []

      {%{}, nil} ->
        spec_flag_options(command(command_name))

      {%{}, sub} ->
        case subcommand(command_name, sub) do
          nil -> []
          sub_spec -> spec_flag_options(sub_spec)
        end
    end
  end

  @spec subcommand_path(String.t(), [String.t()]) :: [subcommand()]
  def subcommand_path(command_name, tokens) do
    case command(command_name) do
      nil -> []
      spec -> descend_path(spec, tokens)
    end
  end

  defp descend_path(%{subcommands: subcommands}, [token | rest]) do
    child =
      Enum.find(subcommands, fn subcommand ->
        subcommand.name == token or token in subcommand.aliases
      end)

    if child, do: [child | descend_path(child, rest)], else: []
  end

  defp descend_path(_spec, _tokens), do: []

  @spec flag_names_for(String.t(), [String.t()]) :: [String.t()]
  def flag_names_for(command_name, tokens) do
    case command(command_name) do
      nil -> []
      spec -> spec |> descend(tokens) |> spec_flag_options() |> Enum.map(&elem(&1, 0))
    end
  end

  defp descend(%{subcommands: subcommands} = spec, [token | rest]) do
    child =
      Enum.find(subcommands, fn subcommand ->
        subcommand.name == token or token in subcommand.aliases
      end)

    if child, do: descend(child, rest), else: spec
  end

  defp descend(spec, _tokens), do: spec

  defp spec_flag_options(%{flags: flags}) do
    Enum.map(flags, fn {name, type} -> {flag_option({name, type}), type} end)
  end

  @spec value_flags() :: [String.t()]
  def value_flags do
    @commands
    |> Enum.flat_map(&collect_value_flags/1)
    |> Enum.uniq()
  end

  defp collect_value_flags(%{flags: flags, subcommands: subcommands}) do
    own =
      flags
      |> Enum.reject(fn {_name, type} -> type == :boolean end)
      |> Enum.map(&flag_option/1)

    own ++ Enum.flat_map(subcommands, &collect_value_flags/1)
  end

  @spec global_flags() :: [String.t()]
  def global_flags, do: @global_flags

  @doc "Commands and modes that reject --json instead of emitting the envelope."
  @spec json_exceptions() :: [%{command: String.t(), reason: String.t()}]
  def json_exceptions, do: @json_exceptions

  @spec top_help() :: String.t()
  def top_help do
    groups = [
      {:inspect, "INSPECT"},
      {:work, "WORK"},
      {:workspace, "WORKSPACE"},
      {:project, "PROJECT"},
      {:repo, "REPO"},
      {:maintain, "MAINTAIN"},
      {:meta, "META"}
    ]

    sections =
      Enum.map(groups, fn {group, title} ->
        lines =
          @commands
          |> Enum.filter(&(&1.group == group and not &1.hidden))
          |> Enum.map(fn command ->
            short = Map.get(@shorts, command.name, syntax(command))
            gap = String.duplicate(" ", max(34 - String.length(short), 2))
            "  " <> short <> gap <> command.summary
          end)

        if lines == [] do
          ""
        else
          title <> "\n" <> Enum.join(lines, "\n")
        end
      end)

    ([
       "gitspace \u2014 workspaces for git checkouts",
       "",
       "USAGE",
       "  gitspace                     inbox: what needs a decision",
       "  gitspace <command> [options]",
       ""
     ] ++
       Enum.reject(sections, &(&1 == "")) ++
       [
         "",
         "GLOBAL",
         "  " <> Enum.join(@global_flags, " "),
         "",
         "JSON EXCEPTIONS",
         "  " <>
           Enum.map_join(@json_exceptions, "\n  ", fn exception ->
             "#{exception.command} (#{exception.reason})"
           end)
       ])
    |> Enum.join("\n")
  end

  defp syntax(command) do
    case command.usage do
      [first | _] -> String.replace_prefix(first, "gitspace ", "")
      [] -> command.name
    end
  end

  defp flag_option({name, _type}) do
    key = flag_name(name)
    Map.get(@flag_aliases, key, "--" <> key)
  end

  defp flag_name(name), do: name |> Atom.to_string() |> String.replace("_", "-")
end

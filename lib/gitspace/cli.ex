defmodule Gitspace.CLI do
  @moduledoc "Command dispatcher, global flags, help and exit codes."

  alias Gitspace.{EnvSource, Error, Git, Lock}

  alias Gitspace.CLI.{
    Base,
    Completion,
    Config,
    Co,
    DirenvCommand,
    Doctor,
    EnvCommand,
    Exec,
    Fetch,
    HooksCommand,
    Inventory,
    Log,
    Output,
    Project,
    Push,
    Rebase,
    Repo,
    Run,
    Scan,
    TasksCommand,
    Setup,
    ShellCommand,
    Spec,
    Workspace
  }

  def main(args) do
    args = Enum.map(args, &to_string/1)
    Logger.configure(level: :warning)
    global = global(args)
    code = run(args, global)
    System.halt(code)
  end

  @doc "Runs one command and returns its exit code. Used by tests."
  def run(args, global \\ nil) do
    args = Enum.map(args, &to_string/1)
    global = global || global(args)
    verbose = Map.get(global, :trace_git, false) or Map.get(global, :verbose, false)

    Git.with_verbose(verbose, fn ->
      run_with_lock(args, global)
    end)
  end

  defp run_with_lock(args, global) do
    if needs_lock?(args) do
      case Lock.acquire(lock_path(), timeout: lock_timeout()) do
        {:ok, lock} ->
          try do
            execute(args, global)
          after
            Lock.release(lock)
          end

        {:error, error} ->
          Output.emit({:error, error}, global)
      end
    else
      execute(args, global)
    end
  end

  defp execute(args, global) do
    try do
      args
      |> dispatch(global)
      |> Output.emit(global)
    rescue
      error in Error ->
        Output.emit({:error, error}, global)

      error ->
        message =
          if global.verbose do
            Exception.format(:error, error, __STACKTRACE__)
          else
            Exception.message(error)
          end

        Output.emit({:error, Error.new(:error, message)}, global)
    after
      # Completion snapshots are invalidated by mutations only. Reads such as
      # `ls` or `status` must not wake the shell cache.
      unless read_only?(args), do: Completion.touch()
    end
  end

  defp needs_lock?(args) do
    case command_name(args) do
      nil ->
        false

      command when command in ~w(checkout co fetch push rebase base link unlink setup) ->
        true

      "workspace" ->
        subcommand(args) in ~w(new add label env setup destroy edit snooze unsnooze rm)

      "project" ->
        subcommand(args) in ~w(new edit add remove rm env secret)

      "repo" ->
        subcommand(args) not in [nil, "ls", "branches", "help"]

      "doctor" ->
        subcommand(args) not in [nil, "check", "debug", "help"]

      "hooks" ->
        subcommand(args) in ~w(allow revoke)

      "tasks" ->
        subcommand(args) in ~w(init allow revoke)

      "config" ->
        subcommand(args) in ~w(set import)

      "direnv" ->
        "--write" in args

      _ ->
        false
    end
  end

  defp lock_path do
    config_path = Gitspace.Config.config_path()

    if File.exists?(config_path) do
      case Gitspace.Config.load_optional() do
        {:ok, %Gitspace.Config{data_dir: data_dir}} when is_binary(data_dir) ->
          Path.join(data_dir, ".gitspace.lock")

        _ ->
          config_path <> ".lock"
      end
    else
      config_path <> ".lock"
    end
  end

  defp lock_timeout do
    case Integer.parse(EnvSource.get("GITSPACE_LOCK_TIMEOUT") || "10000") do
      {timeout, ""} when timeout >= 0 -> timeout
      _ -> 10_000
    end
  end

  defp read_only?(args) do
    case command_name(args) do
      nil ->
        true

      command
      when command in ~w(ls log status show path env direnv hooks help completion __complete version fetch) ->
        true

      "config" ->
        subcommand(args) in [nil, "list", "get", "export"]

      "doctor" ->
        subcommand(args) in [nil, "check", "debug"]

      "repo" ->
        subcommand(args) in ["ls", "fetch"]

      "workspace" ->
        subcommand(args) == "ls"

      "project" ->
        subcommand(args) == "ls"

      "tasks" ->
        subcommand(args) == "ls"

      _ ->
        false
    end
  end

  defp subcommand(args) do
    args
    |> command_tokens()
    |> List.first()
  end

  defp command_tokens(args) do
    args
    |> Enum.drop_while(&String.starts_with?(&1, "-"))
    |> Enum.drop(1)
    |> Enum.reject(&String.starts_with?(&1, "-"))
  end

  defp dispatch(args, global) do
    cond do
      "--version" in args ->
        version()

      args == [] ->
        Inventory.inbox(global, [])

      true ->
        {before, rest} = Enum.split_while(args, &String.starts_with?(&1, "-"))

        case Enum.reject(before, &(&1 in Spec.global_flags())) do
          [] ->
            dispatch_command(rest, before, global)

          ["--refresh"] when rest == [] ->
            Inventory.inbox(global, before)

          [unknown | _] ->
            {:error, Error.new(:usage, "unknown option: #{unknown}")}
        end
    end
  end

  defp dispatch_command([], before, global) do
    if "--help" in before or "-h" in before do
      help()
    else
      Inventory.inbox(global, before)
    end
  end

  defp dispatch_command([command | command_args], before, global) do
    if "--help" in command_args or "-h" in command_args or "--help" in before do
      help(command, positional_help_args(command_args))
    else
      case command do
        "ls" ->
          Inventory.ls(global, command_args)

        "log" ->
          Log.run(global, command_args)

        "fetch" ->
          Fetch.run(global, command_args)

        "push" ->
          Push.run(global, command_args)

        "rebase" ->
          Rebase.run(global, command_args)

        "base" ->
          Base.run(global, command_args)

        "checkout" ->
          Co.run(global, command_args)

        "co" ->
          Co.run(global, command_args)

        "workspace" ->
          Workspace.run(global, command_args)

        "project" ->
          Project.run(global, command_args)

        "status" ->
          Inventory.status(global, command_args)

        "show" ->
          Inventory.show(global, command_args)

        "env" ->
          EnvCommand.run(global, command_args)

        "shell" ->
          ShellCommand.run(global, command_args)

        "direnv" ->
          DirenvCommand.run(global, command_args)

        "hooks" ->
          HooksCommand.run(global, command_args)

        "exec" ->
          Exec.run(global, command_args)

        "run" ->
          Run.run(global, command_args)

        "tasks" ->
          TasksCommand.run(global, command_args)

        "path" ->
          Inventory.path(global, command_args)

        "repo" ->
          Repo.run(global, command_args)

        "scan" ->
          Scan.scan(global, command_args)

        "link" ->
          Scan.link(global, command_args)

        "unlink" ->
          Scan.unlink(global, command_args)

        "doctor" ->
          Doctor.run(global, command_args)

        "setup" ->
          Setup.run(global, command_args)

        "config" ->
          Config.run(global, command_args)

        "completion" ->
          Completion.run(global, command_args)

        "__complete" ->
          Completion.complete(command_args)

        "help" ->
          help_command(command_args)

        other ->
          {:error, Error.new(:usage, "unknown command: #{other}", hint: "run `gitspace help`")}
      end
    end
  end

  defp global(args) do
    level = verbosity_level(args)
    view? = view_verbose_command?(args)

    %{
      json: "--json" in args,
      no_color: "--no-color" in args,
      verbose: level > 0 and not view?,
      verbose_level: level,
      trace_git: trace_git?(args),
      yes: "--yes" in args,
      include_snoozed: "--include-snoozed" in args
    }
  end

  defp trace_git?(args) do
    args = Enum.take_while(args, &(&1 != "--"))

    "--trace" in args or "--trace-git" in args or
      truthy_env?("GITSPACE_TRACE_GIT") or truthy_env?("GITSPACE_TRACE")
  end

  defp truthy_env?(name) do
    String.downcase(String.trim(EnvSource.get(name) || "")) in ["1", "true", "yes"]
  end

  # List views interpret -v/-vv/--verbose as output detail, not as Git
  # tracing. Keep Git.with_verbose off so git argv does not leak into their
  # output (for example while --refresh computes status).
  defp view_verbose_command?(args) do
    case command_name(args) do
      command when command in ~w(ls show scan) ->
        true

      command when command in ~w(project workspace repo hooks tasks) ->
        subcommand(args) == "ls" or
          case command do
            "workspace" ->
              subcommand(args) == "manifest" or
                match?([parent, "ls" | _] when parent in ["env", "label"], command_tokens(args))

            "project" ->
              subcommand(args) == "show" or
                match?([parent, "ls" | _] when parent in ["env", "secret"], command_tokens(args))

            "repo" ->
              subcommand(args) == "branches"

            _ ->
              false
          end

      "config" ->
        subcommand(args) in [nil, "list"]

      "doctor" ->
        tokens =
          args
          |> Enum.drop_while(&String.starts_with?(&1, "-"))
          |> Enum.drop(1)
          |> Enum.reject(&String.starts_with?(&1, "-"))

        match?(["keep", "ls" | _], tokens)

      _ ->
        false
    end
  end

  defp verbosity_level(args) do
    args = Enum.take_while(args, &(&1 != "--"))
    status? = status_command?(args)

    Enum.reduce(args, 0, fn arg, level ->
      cond do
        arg == "--verbose" ->
          min(level + 1, 2)

        not status? and Regex.match?(~r/^-v+$/, arg) ->
          min(level + String.length(arg) - 1, 2)

        true ->
          level
      end
    end)
  end

  defp status_command?(args) do
    case command_name(args) do
      "status" -> true
      "workspace" -> subcommand(args) == "status"
      _ -> false
    end
  end

  defp command_name(args) do
    args
    |> Enum.drop_while(&String.starts_with?(&1, "-"))
    |> List.first()
  end

  defp version do
    vsn =
      case Application.spec(:gitspace, :vsn) do
        nil -> "0.1.0"
        version -> to_string(version)
      end

    git =
      case Gitspace.Git.run(["version"]) do
        {:ok, %{stdout: out}} -> String.trim(out)
        _ -> "git unavailable"
      end

    {:ok, %{version: vsn, git: git},
     fn data -> IO.puts("gitspace #{data.version} (#{data.git})") end}
  end

  defp help, do: help(nil)

  defp help_command([]), do: help()

  defp help_command([command | rest]) do
    if Spec.command(command) do
      help(command, rest)
    else
      {:error, Error.new(:usage, "unknown command: #{command}", hint: "run `gitspace help`")}
    end
  end

  defp positional_help_args(args) do
    args
    |> Enum.reject(&(&1 in ["--help", "-h"]))
    |> Enum.reject(&String.starts_with?(&1, "-"))
  end

  defp help(nil) do
    {:ok, %{help: top_help()}, &render_help/1}
  end

  defp help(command) do
    {:ok, %{help: command_help(command)}, &render_help/1}
  end

  defp help(command, []), do: help(command)

  defp help(command, path) do
    case Spec.subcommand_path(command, path) do
      [] ->
        help(command)

      subcommands ->
        {:ok, %{help: subcommand_help(command, subcommands)}, &render_help/1}
    end
  end

  defp subcommand_help(command, subcommands) do
    leaf = List.last(subcommands)
    path = subcommands |> Enum.map(& &1.name) |> Enum.join(" ")

    usage =
      case leaf.usage do
        [] -> ["gitspace #{command} #{path}"]
        lines -> lines
      end

    """
    #{leaf.summary}

    USAGE
    #{Enum.map_join(usage, "\n", &("  " <> &1))}

    Run `gitspace help #{command}` for all #{command} commands.
    """
  end

  defp render_help(%{help: help}), do: IO.puts(help)

  defp top_help, do: Spec.top_help()

  defp command_help(command) do
    case command do
      "ls" ->
        """
        USAGE
          gitspace ls [--repo R] [--workspace W] [--project P] [--topic T]
                      [--label L] [--state S] [--kind worktree|clone]
                      [--source managed|external] [--all] [--snoozed]
                      [--summary] [--refresh] [--verbose|-v|-vv] [--paths]

        --all includes checkouts in snoozed workspaces; --snoozed shows only
        those. The default hides snoozed workspaces. --summary prints one
        aggregate row per workspace instead of one row per checkout:
        WORKSPACE, MEMBERS, DIRTY, BEHIND, UNPUSHED and UNMERGED. Counters
        count affected selected checkouts (not files or commits), and DIRTY
        combines tracked and untracked changes. With --summary, -v/-vv print
        one block per workspace with members, changes and optional snooze/stale
        details, or the complete summary record; path/labels/description are
        not part of the summary.
        The default table shows project, topic, member, DIRTY
        (modified + untracked), BEHIND, UNPUSHED, UNMERGED and age; the
        branch/ref is in the -v/-vv blocks.
        -v/--verbose prints one block per checkout with path, branch, non-zero
        status details and optional snooze/operation/risk. -vv prints the
        complete checkout record including counters, hash, mirror and remote
        URL.
        --refresh recomputes the cached git status of the listed checkouts
        (no fetch).
        --paths prints one checkout path per line, for fzf.

        BRANCH shows the branch name, or `(detached <sha>)` when HEAD is
        detached; the JSON row carries the full `head_sha`.
        """

      "status" ->
        """
        USAGE
          gitspace status <target> [--refresh] [--long] [--diff] [--diff-lines N]

        The target may be a workspace, workspace:member, checkout, repo or
        project. The inbox is `gitspace`; use `gitspace --refresh` to recompute
        every indexed checkout before rendering it.

        --long lists the changed and untracked paths. --diff adds the staged and
        unstaged patch and implies --long. -l and -v are short for --long and
        --diff. --verbose is still available for global verbose output.
        With a workspace, project or repo target every checkout is
        inspected; clean checkouts are omitted from the detail sections.

        Detached checkouts show `(detached <sha>)` in the ref column.

        --refresh recomputes the target's git status. It never fetches.

        A checkout with a merge, rebase, cherry-pick or revert in progress
        reports it as `operation:`. `ls` and the inbox include it in the risk
        reasons.
        """

      "rebase" ->
        """
        USAGE
          gitspace rebase [<workspace|workspace:member|checkout|project>...]
                          [--fetch] [--verify|--no-verify] [--ff|--no-ff]
                          [--autostash|--no-autostash]
                          [--autosquash|--no-autosquash] [--upstream]
          gitspace rebase --all [--fetch] [--verify|--no-verify] [--ff|--no-ff]
                          [--autostash|--no-autostash]
                          [--autosquash|--no-autosquash] [--upstream]
          gitspace rebase --project <name> [--project <name>]... [--fetch]
                          [--verify|--no-verify] [--ff|--no-ff]
                          [--autostash|--no-autostash]
                          [--autosquash|--no-autosquash] [--upstream]
          gitspace rebase [<target>...|--all|--project <name>...] --continue
          gitspace rebase [<target>...|--all|--project <name>...] --abort [--yes]

        Multiple targets and repeated --project flags are combined; a checkout
        reached through more than one target is rebased only once. Without a
        target, or with --all, every managed worktree is considered.
        --project <name> selects every active workspace of that project, and a
        project target does the same. Each worktree is rebased onto the ref it
        was derived from (origin/main for a topic branch), falling back to its
        upstream for plain checkouts. A recorded base that no longer resolves
        is refused with a hint to update or clear it; --upstream explicitly
        ignores the recorded base and uses the configured upstream. A branch
        whose push target does not exist yet is reported up to date instead of
        failing. A conflict is reported
        and left in place while the remaining worktrees are still attempted.
        --continue and --abort operate on one target, or on every matching
        worktree when no target, --all or --project is given. Snoozed
        workspaces are skipped by batch targets; --include-snoozed includes
        them. --continue and --abort always include them. --abort also rolls
        back completed rebases from the last batch (recorded in
        <data>/rebase.json), but only while HEAD still matches the rebased head
        and the working tree is clean. --fetch updates the mirrors before
        starting.

        --verify/--no-verify, --ff/--no-ff, --autostash/--no-autostash and
        --autosquash/--no-autosquash are passed through to git rebase when
        starting. --no-verify skips the pre-rebase hook; --no-ff cherry-picks
        all commits even when git would fast-forward; --autostash lets git
        stash a dirty tree and restore it afterwards. Without --autostash,
        gitspace refuses a dirty tree unless rebase.autoStash is configured.
        --autosquash applies fixup!/squash! commits through git's todo
        machinery without opening an editor. The git defaults are --verify,
        --ff and --no-autostash; autosquash is off unless requested. These
        options are rejected together with --continue or --abort.
        """

      "base" ->
        """
        USAGE
          gitspace base <target>
          gitspace base <target> <ref>
          gitspace base <target> --clear

        Shows or changes the ref a checkout rebases onto. Topic branches record
        the ref they were split from as branch.<name>.gitspace-base; plain
        checkouts fall back to their git upstream. The change is written to the
        git config of every owned checkout in the target and takes effect on the
        next `gitspace rebase` and in `gitspace log --incoming`; nothing is
        fetched or rebased. --clear removes the recorded base and falls back to
        the git upstream. Targets: workspace, workspace:member, checkout or
        repo:<alias> (all its checkouts).
        """

      "fetch" ->
        """
        USAGE
          gitspace fetch [<workspace|workspace:member|checkout|repo|project>...]
                         [--all] [--prune|--no-prune] [--tags|--no-tags] [--force]

        Fetches the mirrors needed by the targets. Without a target, the
        current workspace or checkout is used, falling back to the project
        containing the current directory. --all fetches every mirror and takes
        no targets. Multiple targets are deduplicated by mirror.

        External checkouts without a mirror are skipped and reported.
        --prune is the default (configurable with fetch.prune); --no-prune
        keeps stale refs. --tags fetches all tags; --no-tags disables tag
        auto-following. --force updates rewritten refs. Fetching invalidates
        the cached status; it is not a `--refresh`.

        `gitspace repo fetch` remains the repository-level command.
        """

      "push" ->
        """
        USAGE
          gitspace push <workspace|workspace:member|checkout|repo|project>...
                       [--dry-run] [--remote NAME] [--force|--force-with-lease]

        Multiple targets are resolved first and then pushed in order; a
        checkout reached through more than one target is pushed only once.
        A project target pushes every member of its active workspaces.
        Pushes the checked-out branch to the same-named branch on the remote
        (origin, the configured upstream's remote, or --remote). A branch that
        tracks a differently named upstream is never pushed to that upstream;
        the tracking is updated to the pushed branch. Borrowed members are
        skipped; detached checkouts and checkouts without a remote are refused.

        A non-fast-forward push is rejected unless --force or
        --force-with-lease is given. After a rebase, --force-with-lease is the
        safe choice: it only rewrites while the local remote-tracking ref still
        matches the remote. Fetch first for a current lease. --force skips that
        check and can overwrite remote work. The two flags are mutually
        exclusive; --dry-run works with either.
        """

      "env" ->
        """
        USAGE
          gitspace env [target] [--values|--shell] [--no-source]

        Resolve the effective environment for a project, workspace,
        workspace:member, checkout or repo target. The default output lists
        keys and sources without values. --values prints KEY, SOURCE and VALUE;
        --no-source omits the SOURCE column and needs --values. --shell prints
        export lines for evaluation. The shell is not needed to inspect values;
        the same resolver is used by `gitspace shell` and the generated
        `.envrc`. Dotenv files override the process environment, GITSPACE_*
        always win, blocked keys are rejected, and interpolation only sees the
        allowlisted process variables plus earlier layers.
        """

      "shell" ->
        """
        USAGE
          gitspace shell [target] [-c COMMAND] [--shell PATH] [--no-env]

        Open an interactive shell in the target with its project and repo
        environment, or run COMMAND with -c. Without a target the current
        checkout is used. --no-env skips dotenv files but still sets the
        GITSPACE_* context variables. --shell chooses the shell executable.
        Interactive shells use script(1) so job control works. --json is not
        supported because shell output is streamed; use `gitspace exec --json`
        for structured results.
        """

      "hooks" ->
        """
        USAGE
          gitspace hooks ls [target] [--verbose|-v|-vv]
          gitspace hooks allow [target]
          gitspace hooks revoke [target]

        Repository hooks live in .gitspace/hooks/setup and
        .gitspace/hooks/destroy inside a member checkout. Gitspace discovers
        them, but runs them only when their content hash is trusted and the
        configured ref policy allows automatic execution. `hooks ls` is
        compact by default and filters to a member when the target names one;
        -v/--verbose adds the definition path and blocked policy reason, and
        -vv adds the complete record including identity, checkout paths and
        the full hash. `hooks allow` trusts the current hash after you review
        the code. A changed hook requires another allow.
        """

      "exec" ->
        """
        USAGE
          gitspace exec [target] [--only M] [--exclude M] [--jobs N]
                        [--keep-going] [--dry-run] [--json] -- <command>

        Runs the same command in every member checkout of the target's
        workspace. Without a target the current workspace is used. --only and
        --exclude select members by name or repository alias. --jobs runs
        members concurrently and captures each member's output. The command is
        explicit user input and needs no task trust.
        """

      "run" ->
        """
        USAGE
          gitspace run <task> [target] [--only M] [--exclude M] [--jobs N]
                        [--require-all] [--no-deps] [--keep-going] [--dry-run]
                        [--json] [-- args...]

        Runs a repository-defined task in every member that defines it. Tasks
        live in .gitspace/tasks/<name> (an executable script) and
        .gitspace/tasks.toml ([tasks.<name>] run = "..."). Repository tasks are
        executed only when their current content hash is trusted; use
        `gitspace tasks allow`.

        Dependencies are declared in the dependent task:

            [tasks.build]
            run = "mvn install"
            wants = ["vemagshub"]      # optional: run it first when present
            needs = ["shared-protos"]  # required: fail when absent

        A bare repository name means the same task name; repo:task names a
        different task. Dependencies run before their dependent task; cycles
        and missing required dependencies are errors. --jobs runs independent
        tasks of one dependency level concurrently. --json returns structured
        results with each task's captured output.
        """

      "tasks" ->
        TasksCommand.help()

      "direnv" ->
        """
        USAGE
          gitspace direnv [target]
          gitspace direnv [target] --write [--force] [--dry-run]
          gitspace direnv <workspace> --write --members
          gitspace direnv --write --all [--force] [--dry-run]

        Print or write an .envrc for a project, workspace, workspace:member,
        checkout or repo target. The file evaluates `gitspace env . --shell`
        and fails closed when gitspace is missing or the resolver fails, so
        validation, layer order and secrets stay in the one Gitspace resolver.
        Local .envrc.local hooks are sourced project -> member -> workspace.
        --write preflights every target and installs the generated file; existing
        hand-written .envrc files are skipped and reported unless --force is
        given, and errors leave no partial writes. --members also writes each
        member checkout; --all writes every project, workspace and checkout;
        --dry-run only reports. Refresh with --write and run `direnv allow
        <directory>` after writing. direnv inherits the parent shell environment;
        env.inherit_process = false is not emulated by direnv.
        """

      "log" ->
        """
        USAGE
          gitspace log <workspace|workspace:member|checkout|repo>
                      [--branch-commits|--outgoing|--incoming|--both]
                      [--limit N|--all] [--fetch]

        Shows commits on the branch and the two divergence sides. branch
        commits runs from the recorded base, otherwise the configured
        upstream, otherwise origin/<default>, to HEAD and still appears after
        a push; --branch is an alias. outgoing is what a push would send;
        incoming is what a rebase or pull would integrate. Without an
        upstream, outgoing means "not on any remote or tag" and incoming
        compares with origin/<default> when that ref exists.

        The default limit is log.max_commits (10) per direction and member;
        --limit overrides it and --all shows everything. --fetch updates the
        mirror first, so incoming reflects the current upstream.
        """

      command when command in ["co", "checkout"] ->
        """
        USAGE
          gitspace checkout <project>[@<ref>] [--topic T] [--only M,...] [--exclude M,...]
                                      [--as-is] [--branch B] [--base REF] [--detach]
                                      [--as [REPO=]DIR]... [--label L]... [--description D]
                                      [--fetch] [--dry-run] [--setup|--no-setup] [--json]

        @<ref> is the starting point. Without a ref the project default ref
        (or the common default branch across members) is checked out as-is and
        names the topic. Without an explicit --topic/--name, a ref is checked
        out as-is and names the topic too. A topic derives an owned branch from
        the template (default feature/{topic}) starting at the ref or default.
        The topic is used verbatim, including '/'; only the workspace directory
        is slugged. --branch creates that explicit branch instead. --as-is
        checks the ref or default out unchanged; --detach checks it out without
        a branch.

        --base records the ref this branch should rebase onto. It is especially
        useful for an existing feature branch created outside gitspace; without
        it, rebase falls back to the branch upstream. The ref must resolve in
        every owned member and cannot be used with a detached checkout.

        --only and --exclude are mutually exclusive. By default every member
        of the project is checked out. --setup forces the setup hooks after
        creation; --no-setup skips them.

        EXAMPLES
          gitspace checkout ferroclass@main --topic dev
          gitspace checkout vemags@development --topic MT4711
          gitspace checkout vemags@development --topic MT4711 --only api,web
          gitspace checkout vemags@feature/MT4711 --topic MT4711 --exclude legacy
          gitspace checkout vemags@feature/MT4711 --base origin/main
          gitspace checkout vemags@main --as-is --topic main
        """

      "project" ->
        Project.help()

      "workspace" ->
        Workspace.help()

      "show" ->
        """
        USAGE
          gitspace show <workspace|workspace:member|checkout|repo|project>
                       [--refresh] [--verbose|-v|-vv]

        Prints identity and definition without live git statistics. The default
        is a compact block with the target's core identity and definition.
        -v/--verbose adds membership tables, URLs and other human details; -vv
        prints the complete record including implementation fields and unset
        values as `-`. JSON always contains the complete record.
        --refresh recomputes the target's cached git status and branch
        information first. It never fetches.
        """

      "path" ->
        """
        USAGE
          gitspace path <workspace|workspace:member|checkout|repo|path>
        """

      "repo" ->
        """
        USAGE
          gitspace repo init <name> [--branch B] [--topic T] [--path P]
          gitspace repo import <path> [--name N] [--no-link]
          gitspace repo add <url-or-path> [--name N] [--remote NAME] [--project P] [--no-fetch]
          gitspace repo ls [--verbose|-v|-vv] [--refresh]
          gitspace repo fetch [<repo|project>|--all] [--prune|--no-prune]
                              [--tags|--no-tags] [--force]
          gitspace repo rm <repo> [--force] [--dry-run] [--yes]
          gitspace repo alias <repo> <name>
          gitspace repo set-url <repo> <url> [--push] [--no-fetch]

        `repo init` creates an empty local repository with its first checkout;
        `repo import` adopts an existing clone without a remote.
        `repo ls --refresh` recomputes cached checkout status before showing
        the counters (no fetch).
        `repo fetch <project>` fetches every mirror in the project;
        `repo fetch --all` fetches every mirror. Both print one progress line
        per repository as it completes; `--json` stays a single document.
        --prune is the default (configurable with fetch.prune) and removes
        deleted remote branches; --no-prune keeps stale refs. --tags fetches
        all tags; --no-tags disables tag auto-following. --force updates refs
        that would otherwise be rejected.
        `set-url` changes the fetch URL, or the push URL with `--push`; the
        repository keeps its identity and mirror directory.
        """

      "scan" ->
        """
        USAGE
          gitspace scan [path...] [--max-depth N] [--exclude GLOB] [--verbose|-v|-vv]

        Reports existing clones, worktrees and bare repositories without changing
        anything. The default table shows KIND, REPO, BRANCH, INDEXED and PATH.
        -v/--verbose prints one block per repository with kind, repository, branch,
        short head, indexed state and remote URL; -vv prints the complete record.
        JSON always contains the complete entry records.
        """

      "link" ->
        """
        USAGE
          gitspace link <path> [--repo NAME]
        """

      "unlink" ->
        """
        USAGE
          gitspace unlink <path>
        """

      "doctor" ->
        Doctor.help()

      "config" ->
        """
        USAGE
          gitspace config [list]
          gitspace config get <key>
          gitspace config set <key> <value> [--force]
          gitspace config export [--output FILE]
          gitspace config import <FILE|-> [--dry-run] [--no-fetch] [--yes]

        EXPORT AND IMPORT
          A bundle contains projects and their remote-backed repositories only.
          Workspaces, checkouts, labels, absolute paths and credentials are not
          included. Local repositories are skipped. Import creates only missing
          repositories and projects; existing entries are left untouched.

          Project .env values and secret keys are exported. Import writes .env
          and .env.secrets.example for new projects; it never writes secret
          values and never overwrites existing files. `config export --json` is
          not supported because the command already writes the raw versioned
          bundle JSON; use --output FILE or redirect stdout.

        KEYS
          paths.data
          projects.root
          branch.template
          git.minimum_version
          status.max_age_seconds
          status.initial_refresh_limit
          log.max_commits
          fetch.prune
          env.inherit_process
          direnv.enabled
          hooks.auto
          hooks.ref
          hooks.trusted_refs
          hooks.destroy
        """

      "completion" ->
        """
        USAGE
          gitspace completion bash
          gitspace completion zsh
          gitspace completion fish

        Bash:
          source <(gitspace completion bash)

        Zsh:
          gitspace completion zsh > "${fpath[1]}/_gitspace"

        Fish:
          gitspace completion fish | source
        """

      "setup" ->
        """
        USAGE
          gitspace setup [--data DIR] [--projects DIR] [--force]

        --checkouts is accepted as a legacy alias for --projects.
        """

      _ ->
        top_help()
    end
  end
end

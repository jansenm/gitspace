defmodule Gitspace.CLI.TasksCommand do
  @moduledoc false

  alias Gitspace.{Error, Targets, Tasks, Trust}
  alias Gitspace.Tasks.Detect
  alias Gitspace.CLI.{Helpers, Output}

  def run(global, args) do
    case args do
      ["ls" | rest] -> list(global, rest)
      ["init" | rest] -> init(rest)
      ["allow" | rest] -> allow(global, rest)
      ["revoke" | rest] -> revoke(rest)
      ["help"] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [] -> {:error, Error.new(:usage, "usage: gitspace tasks ls|init|allow|revoke [target]")}
      [other | _] -> {:error, Error.new(:usage, "unknown tasks command: #{other}")}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{workspace: workspace, tasks: tasks}} <- Tasks.discover(config, target) do
      level = Helpers.verbosity_level(global, opts)

      {:ok,
       %{
         workspace: workspace.name,
         tasks: Enum.map(tasks, &task_map/1),
         verbose: level > 0,
         verbose_level: level
       }, &render_list/1}
    end
  end

  defp init(args) do
    with {:ok, opts, rest} <- Helpers.parse(args, init_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, {workspace, member}} <- Targets.workspace_context(config, target),
         {:ok, member} <- one_member(workspace, member),
         root = member.checkout.path,
         {:ok, tasks} <- detected(root),
         path = Path.join(root, ".gitspace/tasks.toml"),
         :ok <- ensure_writable(path, opts),
         {:ok, body} <- Detect.to_toml(tasks),
         :ok <- write(path, body, opts) do
      {:ok,
       %{
         workspace: workspace.name,
         member: Targets.member_name(member),
         path: path,
         tasks: tasks,
         body: body,
         dry_run: !!opts[:dry_run],
         written: not (!!opts[:dry_run])
       }, &render_init/1}
    end
  end

  defp init_strict do
    [force: :boolean, dry_run: :boolean] ++ Helpers.global_strict()
  end

  defp one_member(_workspace, member) when not is_nil(member), do: {:ok, member}

  defp one_member(workspace, nil) do
    {:error,
     Error.new(:usage, "tasks init needs one member",
       hint: "use #{workspace.name}:<member> or run it inside a checkout"
     )}
  end

  defp detected(root) do
    case Detect.detect(root) do
      tasks when map_size(tasks) == 0 ->
        {:error,
         Error.new(:not_found, "no known build files in #{root}",
           hint: "create .gitspace/tasks.toml by hand"
         )}

      tasks ->
        {:ok, tasks}
    end
  end

  defp ensure_writable(path, opts) do
    if File.exists?(path) and not (!!opts[:force]) do
      {:error,
       Error.new(:conflict, "#{path} already exists",
         hint: "review it, or re-run with --force to replace it"
       )}
    else
      :ok
    end
  end

  defp write(path, body, opts) do
    if opts[:dry_run] do
      :ok
    else
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, body)
      :ok
    end
  rescue
    error ->
      {:error, Error.new(:error, "cannot write #{path}", hint: Exception.message(error))}
  end

  defp allow(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{workspace: workspace, tasks: tasks}} <- Tasks.discover(config, target) do
      if tasks == [] do
        {:ok, %{tasks: []}, &render_allow/1}
      else
        question = approval_question(tasks, Trust.entries(config))

        with :ok <- Helpers.require_confirmation(global, opts, question),
             {:ok, allowed} <- Tasks.allow(config, target) do
          {:ok, %{workspace: workspace.name, tasks: Enum.map(allowed, &task_map/1)},
           &render_allow/1}
        end
      end
    end
  end

  @doc false
  def approval_question(tasks, trust_entries \\ []) do
    members = tasks |> Enum.map(& &1.member) |> Enum.uniq() |> Enum.sort()

    details =
      Enum.map_join(tasks, "\n", fn task ->
        previous = Trust.previous_hash(trust_entries, task.identity, ".gitspace/tasks", task.hash)

        state =
          cond do
            is_nil(task.hash) -> " (unreadable or symlinked)"
            previous -> " (changed from #{String.slice(previous, 0, 12)})"
            task.trusted -> " (already trusted)"
            true -> " (untrusted)"
          end

        hash = if is_binary(task.hash), do: "sha256:#{task.hash}", else: "-"

        "  #{task.member}:#{task.name} #{task.source} #{task.path} #{hash}#{state}"
      end)

    "trust #{length(tasks)} task(s) from #{Enum.join(members, ", ")}? " <>
      "they execute repository code with your user environment and all workspace secrets.\n" <>
      details
  end

  defp revoke(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, tasks} <- Tasks.revoke(config, target) do
      {:ok, %{tasks: Enum.map(tasks, &task_map/1)}, &render_revoke/1}
    end
  end

  defp target([]), do: {:ok, "."}
  defp target([target]), do: {:ok, target}

  defp target(_rest) do
    {:error, Error.new(:usage, "usage: gitspace tasks ls|allow|revoke [target]")}
  end

  defp task_map(task) do
    %{
      identity: task.identity,
      member: task.member,
      repo: task.repo,
      name: task.name,
      origin: Atom.to_string(task.origin),
      source: Atom.to_string(task.source),
      checkout: task.checkout,
      source_checkout: task.source_checkout,
      path: task.path,
      script: task.script,
      command: task.command,
      description: task.description,
      hash: task.hash,
      trusted: task.trusted,
      executable: task.executable,
      wants: task.wants,
      needs: task.needs
    }
  end

  defp render_list(%{tasks: []}) do
    IO.puts("no tasks")
  end

  defp render_list(%{workspace: workspace, tasks: tasks} = data) do
    IO.puts(workspace)

    case list_level(data) do
      2 ->
        tasks
        |> Enum.map(&task_block(&1, 2))
        |> print_blocks()

      1 ->
        tasks
        |> Enum.map(&task_block(&1, 1))
        |> print_blocks()

      _ ->
        render_list_table(tasks)
    end
  end

  defp list_level(data) do
    cond do
      is_integer(Map.get(data, :verbose_level)) -> Map.get(data, :verbose_level)
      Map.get(data, :verbose) -> 1
      true -> 0
    end
  end

  defp render_list_table(tasks) do
    Output.table(
      ["MEMBER", "TASK", "SOURCE", "ORIGIN", "TRUST"],
      Enum.map(tasks, fn task ->
        [task.member, task.name, task.source, task.origin, trust_label(task)]
      end)
    )
  end

  defp task_block(task, 1) do
    fields =
      [
        {"source", task.source},
        {"path", task.path || "-"},
        {"trust", trust_label(task)}
      ] ++
        optional_field("origin", if(task.origin == "config", do: task.origin)) ++
        optional_field("command", if(task.source == "toml", do: task.command)) ++
        optional_field("description", task.description) ++
        optional_field("wants", deps_label(task.wants)) ++
        optional_field("needs", deps_label(task.needs))

    render_block("#{task.member}:#{task.name}", fields)
  end

  defp task_block(task, 2) do
    fields = [
      {"identity", task.identity || "-"},
      {"repo", task.repo || "-"},
      {"member", task.member || "-"},
      {"task", task.name || "-"},
      {"origin", task.origin || "-"},
      {"source", task.source || "-"},
      {"checkout", task.checkout || "-"},
      {"source checkout", task.source_checkout || "-"},
      {"path", task.path || "-"},
      {"script", task.script || "-"},
      {"command", task.command || "-"},
      {"description", task.description || "-"},
      {"wants", complete_list(task.wants)},
      {"needs", complete_list(task.needs)},
      {"hash", task.hash || "-"},
      {"trusted", yes_no(task.trusted)},
      {"executable", yes_no(task.executable)}
    ]

    render_block("#{task.member}:#{task.name}", fields)
  end

  defp trust_label(%{executable: false}), do: "not executable"
  defp trust_label(%{trusted: true}), do: "trusted"
  defp trust_label(_task), do: "untrusted"

  defp deps_label([]), do: nil
  defp deps_label(deps), do: Enum.join(deps, ", ")

  defp complete_list([]), do: "-"
  defp complete_list(values), do: Enum.join(values, ", ")

  defp yes_no(true), do: "yes"
  defp yes_no(_value), do: "no"

  defp render_block(title, fields) do
    label_width = fields |> Enum.map(fn {label, _value} -> String.length(label) end) |> Enum.max()

    rendered =
      Enum.flat_map(fields, fn {label, value} ->
        render_field(label, label_width, String.split(to_string(value), "\n"))
      end)

    Enum.join([title | rendered], "\n")
  end

  defp render_field(label, label_width, [first | rest]) do
    prefix = "  " <> String.pad_trailing(label <> ":", label_width + 1) <> " "
    continuation = String.duplicate(" ", label_width + 4)
    [prefix <> first | Enum.map(rest, &(continuation <> &1))]
  end

  defp print_blocks([]), do: IO.puts("(none)")
  defp print_blocks(blocks), do: IO.puts(Enum.join(blocks, "\n\n"))

  defp optional_field(_label, nil), do: []
  defp optional_field(_label, ""), do: []
  defp optional_field(label, value), do: [{label, value}]

  defp render_init(data) do
    action = if data.dry_run, do: "would write", else: "wrote"
    IO.puts("#{action} #{data.path}")

    Enum.each(data.tasks, fn {name, command} ->
      IO.puts("  #{name}: #{command}")
    end)

    if data.dry_run do
      IO.puts("")
      IO.write(data.body)
    else
      IO.puts("")
      IO.puts("review the tasks, then trust them with:")
      IO.puts("  gitspace tasks allow #{data.workspace}")
    end
  end

  defp render_allow(%{tasks: []}) do
    IO.puts("no tasks to trust")
  end

  defp render_allow(%{tasks: tasks}) do
    tasks
    |> Enum.uniq_by(& &1.member)
    |> Enum.each(fn task -> IO.puts("trusted #{task.member} #{task.path}") end)
  end

  defp render_revoke(%{tasks: []}) do
    IO.puts("no tasks to revoke")
  end

  defp render_revoke(%{tasks: tasks}) do
    tasks
    |> Enum.map(& &1.member)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn member -> IO.puts("revoked #{member}") end)
  end

  def help do
    """
    USAGE
      gitspace tasks ls [target] [--verbose|-v|-vv]
      gitspace tasks init [target] [--force] [--dry-run]
      gitspace tasks allow [target]
      gitspace tasks revoke [target]

    REPOSITORY TASKS
      A checkout may define tasks in .gitspace/tasks/<name> (an executable
      script) and .gitspace/tasks.toml ([tasks.<name>] run = "...").

      `tasks ls` is compact by default: member, task, source (script or toml),
      origin (local or config) and trust state. A member target filters the
      list to that member's tasks. -v/--verbose adds the definition path,
      explicit config origin, effective TOML command, description and
      dependencies; -vv adds identity, repo, checkout/source paths, script,
      hash, raw trust and executability.

      Both are repository code. Gitspace discovers them but runs a task only
      when the current task directory hash is trusted. `tasks allow` prints
      each task's source, path and directory hash before asking for
      confirmation, then trusts the current hash; a changed task requires
      another allow. Tasks run with your process environment and all workspace
      secrets.

      `tasks init` suggests a starter tasks.toml from package.json, pom.xml,
      build.gradle, mix.exs, Cargo.toml, go.mod or a Makefile. It never runs
      anything; review the file, then trust it with `tasks allow`.

      Dependencies live in the dependent task:

          [tasks.build]
          run = "mvn install"
          wants = ["vemagshub"]      # optional: run it first when present
          needs = ["shared-protos"]  # required: fail when absent

      A bare repository name means the same task name; repo:task names a
      different task. Task names may contain dots and colons (for example
      test:unit); a dependency splits at the first colon.
    """
  end
end

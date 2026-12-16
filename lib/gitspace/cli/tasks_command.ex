defmodule Gitspace.CLI.TasksCommand do
  @moduledoc false

  alias Gitspace.{Error, Targets, Tasks, Trust}
  alias Gitspace.Tasks.Detect
  alias Gitspace.CLI.{Helpers, Output}

  def run(global, args) do
    case args do
      ["ls" | rest] -> list(rest)
      ["init" | rest] -> init(rest)
      ["allow" | rest] -> allow(global, rest)
      ["revoke" | rest] -> revoke(rest)
      ["help"] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [] -> {:error, Error.new(:usage, "usage: gitspace tasks ls|init|allow|revoke [target]")}
      [other | _] -> {:error, Error.new(:usage, "unknown tasks command: #{other}")}
    end
  end

  defp list(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{workspace: workspace, tasks: tasks}} <- Tasks.discover(config, target) do
      {:ok, %{workspace: workspace.name, tasks: Enum.map(tasks, &task_map/1)}, &render_list/1}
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
         member: member_name(member),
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

  defp member_name(member) do
    member.name || (member.checkout.repository && member.checkout.repository.slug) ||
      Path.basename(member.checkout.path)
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
      member: task.member,
      repo: task.repo,
      name: task.name,
      source: Atom.to_string(task.source),
      trusted: task.trusted and task.executable,
      executable: task.executable,
      wants: task.wants,
      needs: task.needs,
      path: task.path
    }
  end

  defp render_list(%{tasks: []}) do
    IO.puts("no tasks")
  end

  defp render_list(%{workspace: workspace, tasks: tasks}) do
    IO.puts(workspace)

    Output.table(
      ["MEMBER", "TASK", "SOURCE", "TRUST", "WANTS", "NEEDS", "PATH"],
      Enum.map(tasks, fn task ->
        trust =
          cond do
            not task.executable -> "not executable"
            task.trusted -> "trusted"
            true -> "untrusted"
          end

        [
          task.member,
          task.name,
          task.source,
          trust,
          Enum.join(task.wants, ","),
          Enum.join(task.needs, ","),
          task.path
        ]
      end)
    )
  end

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
      gitspace tasks ls [target]
      gitspace tasks init [target] [--force] [--dry-run]
      gitspace tasks allow [target]
      gitspace tasks revoke [target]

    REPOSITORY TASKS
      A checkout may define tasks in .gitspace/tasks/<name> (an executable
      script) and .gitspace/tasks.toml ([tasks.<name>] run = "...").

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

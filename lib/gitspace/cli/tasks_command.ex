defmodule Gitspace.CLI.TasksCommand do
  @moduledoc false

  alias Gitspace.{Error, Tasks}
  alias Gitspace.CLI.{Helpers, Output}

  def run(global, args) do
    case args do
      ["ls" | rest] -> list(rest)
      ["allow" | rest] -> allow(global, rest)
      ["revoke" | rest] -> revoke(rest)
      ["help"] -> {:ok, %{help: help()}, &IO.puts/1}
      [] -> {:error, Error.new(:usage, "usage: gitspace tasks ls|allow|revoke [target]")}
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

  defp allow(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{workspace: workspace, tasks: tasks}} <- Tasks.discover(config, target) do
      if tasks == [] do
        {:ok, %{tasks: []}, &render_allow/1}
      else
        repos = tasks |> Enum.map(& &1.member) |> Enum.uniq() |> Enum.sort()

        question =
          "trust tasks from #{Enum.join(repos, ", ")}? they execute code from the repository"

        with :ok <- Helpers.require_confirmation(global, opts, question),
             {:ok, allowed} <- Tasks.allow(config, target) do
          {:ok, %{workspace: workspace.name, tasks: Enum.map(allowed, &task_map/1)},
           &render_allow/1}
        end
      end
    end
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
      gitspace tasks allow [target]
      gitspace tasks revoke [target]

    REPOSITORY TASKS
      A checkout may define tasks in .gitspace/tasks/<name> (an executable
      script) and .gitspace/tasks.toml ([tasks.<name>] run = "...").

      Both are repository code. Gitspace discovers them but runs a task only
      when the current task directory hash is trusted. `tasks allow` trusts the
      current hash; a changed task requires another allow.

      Dependencies live in the dependent task:

          [tasks.build]
          run = "mvn install"
          wants = ["vemagshub"]      # optional: run it first when present
          needs = ["shared-protos"]  # required: fail when absent

      A bare repository name means the same task name; repo:task names a
      different task.
    """
  end
end

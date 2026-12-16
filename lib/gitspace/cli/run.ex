defmodule Gitspace.CLI.Run do
  @moduledoc false

  alias Gitspace.{Error, Tasks}
  alias Gitspace.CLI.Helpers

  def run(global, args) do
    with {before, command_args} <- split_args(args),
         {:ok, opts, rest} <- Helpers.parse(before, strict()),
         opts = filter_opts(opts),
         {:ok, jobs} <- jobs(opts[:jobs]),
         {:ok, task, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, plan} <- Tasks.plan(config, target, task, opts) do
      if opts[:dry_run] do
        {:result, plan_data(plan), &render_plan/1, 0}
      else
        capture? = global.json or jobs > 1

        result =
          Tasks.run(config, plan,
            args: command_args,
            keep_going: !!opts[:keep_going],
            jobs: jobs,
            output: if(capture?, do: :capture, else: :stream),
            print: not global.json
          )

        code = if result.failed == [], do: 0, else: 7
        {:result, result_data(plan, result), &render_result/1, code}
      end
    end
  end

  defp plan_data(plan) do
    %{
      workspace: plan.workspace.name,
      task: plan.task,
      order: Enum.map(plan.order, fn key -> task_map(Map.fetch!(plan.nodes, key)) end),
      skipped: plan.skipped
    }
  end

  defp result_data(plan, result) do
    %{
      workspace: plan.workspace.name,
      task: plan.task,
      ran: result.ran,
      failed: result.failed,
      skipped: result.skipped
    }
  end

  defp task_map(task) do
    %{
      member: task.member,
      task: task.name,
      source: Atom.to_string(task.source),
      trusted: task.trusted,
      executable: task.executable,
      path: task.path
    }
  end

  defp render_plan(data) do
    IO.puts("plan #{data.workspace}:#{data.task}")

    Enum.each(data.order, fn task ->
      notes = []

      notes = if task.trusted, do: notes, else: ["untrusted" | notes]
      notes = if task.executable, do: notes, else: ["not executable" | notes]
      suffix = if notes == [], do: "", else: " (" <> Enum.join(Enum.reverse(notes), ", ") <> ")"

      IO.puts("  #{task.member}:#{task.task}  #{task.source} #{task.path}#{suffix}")
    end)

    Enum.each(data.skipped, fn skip ->
      IO.puts("  skip #{skip.member}:#{skip.task} -> #{skip.dependency} (#{skip.reason})")
    end)
  end

  defp render_result(data) do
    Enum.each(data.skipped, fn skip ->
      IO.puts("skip #{skip.member}:#{skip.task} -> #{skip.dependency} (#{skip.reason})")
    end)

    Enum.each(data.failed, fn failure ->
      IO.puts(:stderr, "failed #{failure.member}:#{failure.task}: #{failure.reason}")
    end)

    if data.failed == [] do
      IO.puts("run #{length(data.ran)} task(s)")
    else
      IO.puts(:stderr, "run #{length(data.ran)} task(s), #{length(data.failed)} failed")
    end
  end

  defp split_args(args) do
    case Enum.split_while(args, &(&1 != "--")) do
      {before, ["--" | rest]} -> {before, rest}
      {before, []} -> {before, []}
    end
  end

  defp target([task]) when task != "", do: {:ok, task, "."}

  defp target([task, target]) when task != "" and target != "",
    do: {:ok, task, target}

  defp target(_rest) do
    {:error, Error.new(:usage, "usage: gitspace run <task> [target] [-- args...]")}
  end

  defp jobs(nil), do: {:ok, 1}
  defp jobs(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp jobs(_value) do
    {:error, Error.new(:usage, "--jobs must be a positive integer")}
  end

  defp filter_opts(opts) do
    opts
    |> Keyword.put(:only, Keyword.get_values(opts, :only))
    |> Keyword.put(:exclude, Keyword.get_values(opts, :exclude))
  end

  defp strict do
    [
      only: :keep,
      exclude: :keep,
      jobs: :integer,
      keep_going: :boolean,
      dry_run: :boolean,
      require_all: :boolean,
      no_deps: :boolean
    ] ++ Helpers.global_strict()
  end
end

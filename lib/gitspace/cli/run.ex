defmodule Gitspace.CLI.Run do
  @moduledoc false

  alias Gitspace.{Error, Tasks}
  alias Gitspace.CLI.Helpers

  def run(global, args) do
    with :ok <- reject_json(global),
         {before, command_args} <- split_args(args),
         {:ok, opts, rest} <- Helpers.parse(before, strict()),
         {:ok, task, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, plan} <- Tasks.plan(config, target, task, opts) do
      if opts[:dry_run] do
        render_plan(plan)
        {:exit, 0}
      else
        result = Tasks.run(config, plan, args: command_args, keep_going: !!opts[:keep_going])
        render_result(result)
      end
    end
  end

  defp render_plan(plan) do
    IO.puts("plan #{plan.workspace.name}:#{plan.task}")

    Enum.each(plan.order, fn key ->
      task = Map.fetch!(plan.nodes, key)
      source = if task.source == :script, do: "script", else: "toml"
      notes = []

      notes = if task.trusted, do: notes, else: ["untrusted" | notes]
      notes = if task.executable, do: notes, else: ["not executable" | notes]
      suffix = if notes == [], do: "", else: " (" <> Enum.join(Enum.reverse(notes), ", ") <> ")"

      IO.puts("  #{task.member}:#{task.name}  #{source} #{task.path}#{suffix}")
    end)

    Enum.each(plan.skipped, fn skip ->
      IO.puts("  skip #{skip.member}:#{skip.task} -> #{skip.dependency} (#{skip.reason})")
    end)
  end

  defp render_result(result) do
    Enum.each(result.skipped, fn skip ->
      IO.puts("skip #{skip.member}:#{skip.task} -> #{skip.dependency} (#{skip.reason})")
    end)

    Enum.each(result.failed, fn failure ->
      IO.puts(:stderr, "failed #{failure.task.member}:#{failure.task.name}: #{failure.reason}")
    end)

    if result.failed == [] do
      IO.puts("run #{length(result.ran)} task(s)")
      {:exit, 0}
    else
      IO.puts(:stderr, "run #{length(result.ran)} task(s), #{length(result.failed)} failed")
      {:exit, 1}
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

  defp strict do
    [
      only: :string,
      exclude: :string,
      keep_going: :boolean,
      dry_run: :boolean,
      require_all: :boolean,
      no_deps: :boolean
    ] ++ Helpers.global_strict()
  end

  defp reject_json(%{json: true}) do
    {:error, Error.new(:usage, "--json is not supported for run")}
  end

  defp reject_json(_global), do: :ok
end

defmodule Gitspace.CLI.Label do
  @moduledoc false

  alias Gitspace.{Error, Targets, Workspaces}
  alias Gitspace.CLI.{Helpers, Output}
  alias Gitspace.CLI.Render.Common

  def run(global, args) do
    case args do
      ["add" | rest] -> change(:add, rest)
      ["rm" | rest] -> change(:remove, rest)
      ["set" | rest] -> change(:set, rest)
      ["ls" | rest] -> list(global, rest)
      [] -> {:ok, %{help: help()}, &render_help/1}
      ["help"] -> {:ok, %{help: help()}, &render_help/1}
      [other | _] -> {:error, Error.new(:usage, "unknown label command: #{other}")}
    end
  end

  defp change(action, args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace, labels} <- target_and_labels(config, rest, action),
         {:ok, result} <- Workspaces.label(config, workspace.name, action, labels) do
      {:ok, result, &render_labels/1}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- one_arg(rest, "gitspace workspace label ls <workspace>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <- Targets.resolve_workspace(config, target) do
      labels = Enum.map(workspace.labels, & &1.label)
      level = Helpers.verbosity_level(global, opts)

      {:ok,
       %{
         workspace: workspace.name,
         labels: labels,
         description: workspace.description,
         marker_path: workspace.marker_path
       }, &render_list(&1, level)}
    end
  end

  defp target_and_labels(config, [target | labels], :set) when target != "" do
    if Enum.any?(labels, &(&1 == "")) do
      {:error, Error.new(:usage, "labels cannot be empty")}
    else
      with {:ok, workspace} <- Targets.resolve_workspace(config, target) do
        {:ok, workspace, labels}
      end
    end
  end

  defp target_and_labels(config, [target | labels], _action)
       when target != "" and labels != [] do
    if Enum.any?(labels, &(&1 == "")) do
      {:error, Error.new(:usage, "labels cannot be empty")}
    else
      with {:ok, workspace} <- Targets.resolve_workspace(config, target) do
        {:ok, workspace, labels}
      end
    end
  end

  defp target_and_labels(_config, _rest, _action) do
    {:error,
     Error.new(:usage, "usage: gitspace workspace label add|rm <workspace> <label>...",
       details: %{}
     )}
  end

  defp one_arg([arg], _usage) when arg != "", do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp render_labels(data) do
    IO.puts("labels #{data.workspace}")

    if data.labels == [] do
      IO.puts("  (none)")
    else
      Enum.each(data.labels, &IO.puts("  #{&1}"))
    end
  end

  defp render_list(data, level) do
    Output.render_list(level, [data],
      table: fn [data] ->
        Output.table(
          ["WORKSPACE", "LABELS"],
          [[data.workspace, Common.labels_label(data.labels)]]
        )
      end,
      overview: fn data ->
        fields =
          [{"labels", Common.labels_label(data.labels)}] ++
            Output.optional_field("description", data.description)

        Output.block(data.workspace, fields)
      end,
      complete: fn data ->
        Output.block(data.workspace, [
          {"workspace", data.workspace},
          {"labels", Common.labels_label(data.labels)},
          {"description", data.description || "-"},
          {"marker", data.marker_path || "-"}
        ])
      end
    )
  end

  defp render_help(%{help: help}), do: IO.puts(help)

  @doc false
  def help do
    """
    USAGE
      gitspace workspace label add <workspace> <label>...
      gitspace workspace label rm <workspace> <label>...
      gitspace workspace label set <workspace> [<label>...]
      gitspace workspace label ls <workspace> [--verbose|-v|-vv]

    Labels belong to workspaces; <workspace> accepts workspace targets (names,
    topic suffixes, project/topic, paths and `.` inside the workspace including a
    member checkout). `add` is a union, `rm` removes individual labels, `set`
    replaces the whole set (without labels it clears them).
    The workspace marker is written first, so labels survive an index rebuild.
    `label ls` prints a compact WORKSPACE/LABELS table by default; -v/--verbose
    prints a block with labels and description, and -vv adds the marker path.

    EXAMPLES
      gitspace workspace label add vemags@4711 jira-123 review
      gitspace workspace label rm vemags@4711 review
      gitspace workspace label set vemags@4711 jira-123
      gitspace workspace label set vemags@4711
    """
  end
end

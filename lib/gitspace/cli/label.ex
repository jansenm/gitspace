defmodule Gitspace.CLI.Label do
  @moduledoc false

  alias Gitspace.{Error, Workspaces}
  alias Gitspace.CLI.{Helpers, Output}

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
         {:ok, workspace, labels} <- target_and_labels(rest, action),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, result} <- Workspaces.label(config, workspace, action, labels) do
      {:ok, result, &render_labels/1}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, workspace} <- one_arg(rest, "gitspace workspace label ls <workspace>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <- Workspaces.get(config, workspace) do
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

  defp target_and_labels([workspace | labels], :set) when workspace != "" do
    if Enum.any?(labels, &(&1 == "")) do
      {:error, Error.new(:usage, "labels cannot be empty")}
    else
      {:ok, workspace, labels}
    end
  end

  defp target_and_labels([workspace | labels], _action)
       when workspace != "" and labels != [] do
    if Enum.any?(labels, &(&1 == "")) do
      {:error, Error.new(:usage, "labels cannot be empty")}
    else
      {:ok, workspace, labels}
    end
  end

  defp target_and_labels(_rest, _action) do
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
    case level do
      2 ->
        IO.puts(
          render_block(data.workspace, [
            {"workspace", data.workspace},
            {"labels", labels_label(data.labels)},
            {"description", data.description || "-"},
            {"marker", data.marker_path || "-"}
          ])
        )

      1 ->
        fields =
          [{"labels", labels_label(data.labels)}] ++
            optional_field("description", data.description)

        IO.puts(render_block(data.workspace, fields))

      _ ->
        Output.table(
          ["WORKSPACE", "LABELS"],
          [[data.workspace, labels_label(data.labels)]]
        )
    end
  end

  defp labels_label([]), do: "-"
  defp labels_label(labels), do: Enum.join(labels, ", ")

  defp optional_field(_label, nil), do: []
  defp optional_field(_label, ""), do: []
  defp optional_field(label, value), do: [{label, value}]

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

  defp render_help(%{help: help}), do: IO.puts(help)

  @doc false
  def help do
    """
    USAGE
      gitspace workspace label add <workspace> <label>...
      gitspace workspace label rm <workspace> <label>...
      gitspace workspace label set <workspace> [<label>...]
      gitspace workspace label ls <workspace> [--verbose|-v|-vv]

    Labels belong to workspaces. `add` is a union, `rm` removes individual
    labels, `set` replaces the whole set (without labels it clears them).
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

defmodule Gitspace.CLI.EnvFile do
  @moduledoc false

  alias Gitspace.EnvSource
  alias Gitspace.{Env, Error}
  alias Gitspace.CLI.{Output, Terminal}

  @context_start "# >>> gitspace env context >>>"
  @context_end "# <<< gitspace env context <<<"

  @spec edit(Path.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def edit(path, opts \\ []) do
    with :ok <- ensure_tty(path),
         :ok <- ensure_file(path, opts[:mode]),
         :ok <- prepare_context(path, opts[:context]),
         {:ok, status} <- run_editor(path),
         :ok <- editor_status(status),
         {:ok, entries} <- Env.file_entries(path, opts[:context_vars]) do
      {:ok, entries}
    end
  end

  @doc false
  def context_block(entries) when is_list(entries) and entries != [] do
    lines =
      entries
      |> Enum.sort_by(&{&1.source, &1.key})
      |> Enum.map_join("\n", fn entry ->
        "# [#{entry.source}] #{entry.key}=#{comment_value(entry.value)}"
      end)

    @context_start <> "\n" <> lines <> "\n" <> @context_end <> "\n"
  end

  def context_block(_entries), do: nil

  @doc false
  def strip_context(body) when is_binary(body) do
    lines = String.split(body, "\n", trim: false)

    with start when is_integer(start) <- Enum.find_index(lines, &(&1 == @context_start)),
         tail = Enum.drop(lines, start + 1),
         offset when is_integer(offset) <- Enum.find_index(tail, &(&1 == @context_end)) do
      end_index = start + 1 + offset
      {before, _rest} = Enum.split(lines, start)
      {_through_end, after_end} = Enum.split(lines, end_index + 1)
      Enum.join(before ++ after_end, "\n")
    else
      _ -> body
    end
  end

  def render_file(data) do
    IO.puts("#{data.kind} #{data.path}")

    if data.entries == [] do
      IO.puts("  (empty)")
    else
      values = Map.get(data, :values, false)
      headers = if values, do: ["KEY", "VALUE"], else: ["KEY"]

      rows =
        Enum.map(data.entries, fn entry ->
          if values, do: [entry.key, entry.value], else: [entry.key]
        end)

      Output.table(headers, rows)
    end
  end

  def render_list(data, level \\ 0) do
    if level > 0, do: IO.puts("#{data.kind} #{data.path}")

    case level do
      2 ->
        data.entries
        |> Enum.map(&entry_block(&1, data, 2))
        |> print_blocks()

      1 ->
        data.entries
        |> Enum.map(&entry_block(&1, data, 1))
        |> print_blocks()

      _ ->
        render_list_table(data)
    end
  end

  defp render_list_table(%{entries: entries, values: values}) do
    headers = if values, do: ["KEY", "VALUE"], else: ["KEY"]

    rows =
      Enum.map(entries, fn entry ->
        if values, do: [entry.key, Map.get(entry, :value, "")], else: [entry.key]
      end)

    Output.table(headers, rows)
  end

  defp entry_block(entry, data, 1) do
    fields = optional_field("value", display_value(entry, data, 1))
    render_block(entry.key, fields)
  end

  defp entry_block(entry, data, 2) do
    fields = [
      {"key", entry.key},
      {"value", display_value(entry, data, 2) || "-"},
      {"kind", data.kind},
      {"path", data.path}
    ]

    render_block(entry.key, fields)
  end

  defp display_value(_entry, %{values: false}, _level), do: "<hidden>"

  defp display_value(entry, %{values: true}, level) do
    case Map.get(entry, :value) do
      nil -> nil
      "" when level == 1 -> nil
      "" -> "-"
      value -> value
    end
  end

  defp render_block(title, fields) do
    if fields == [] do
      title
    else
      label_width =
        fields |> Enum.map(fn {label, _value} -> String.length(label) end) |> Enum.max()

      rendered =
        Enum.flat_map(fields, fn {label, value} ->
          render_field(label, label_width, String.split(to_string(value), "\n"))
        end)

      Enum.join([title | rendered], "\n")
    end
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

  def render_path(%{path: path}), do: IO.puts(path)

  @doc false
  def prepare_context(path, entries) do
    case context_block(entries) do
      nil ->
        strip_context_file(path)

      block ->
        with {:ok, original} <- File.read(path),
             :ok <- File.write(path, block <> strip_context(original)) do
          :ok
        end
    end
  end

  defp strip_context_file(path) do
    case File.read(path) do
      {:ok, body} ->
        stripped = strip_context(body)
        if stripped == body, do: :ok, else: File.write(path, stripped)

      {:error, _} ->
        :ok
    end
  end

  defp comment_value(value) do
    value
    |> to_string()
    |> String.replace("\r\n", "\\n")
    |> String.replace("\n", "\\n")
    |> String.replace("\r", "\\r")
  end

  defp ensure_tty(path) do
    if Output.tty?() do
      :ok
    else
      {:error,
       Error.new(:refused, "cannot open an editor without a terminal",
         hint: "edit #{path} with your editor"
       )}
    end
  end

  defp ensure_file(path, mode) do
    File.mkdir_p!(Path.dirname(path))
    _ = File.write(path, "", [:append])

    if is_integer(mode) do
      File.chmod!(path, mode)
    end

    :ok
  rescue
    error ->
      {:error, Error.new(:error, "cannot create #{path}", hint: Exception.message(error))}
  end

  defp run_editor(path) do
    editor =
      [EnvSource.get("VISUAL"), EnvSource.get("EDITOR"), "vi"]
      |> Enum.find(fn value -> is_binary(value) and String.trim(value) != "" end)
      |> String.trim()

    [executable | args] = OptionParser.split(editor)

    case Terminal.run(executable, args ++ [path], cd: Path.dirname(path)) do
      {:ok, status} ->
        {:ok, status}

      {:error, {:not_found, executable}} ->
        {:error, Error.new(:error, "editor not found: #{executable}")}

      {:error, error} ->
        {:error, Error.new(:error, "cannot start editor", hint: inspect(error))}
    end
  end

  defp editor_status(0), do: :ok

  defp editor_status(status) do
    {:error, Error.new(:error, "editor exited with status #{status}")}
  end
end

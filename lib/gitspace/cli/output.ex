defmodule Gitspace.CLI.Output do
  @moduledoc "Text tables, JSON envelopes and terminal detection."

  alias Gitspace.{EnvSource, Error}

  @schema_version 1
  @ansi ~r/\e\[[0-9;]*m/

  @spec emit(
          {:ok, term(), fun()}
          | {:result, term(), fun(), non_neg_integer()}
          | {:error, Error.t()}
          | {:partial, term(), fun(), Error.t()}
          | {:exit, non_neg_integer()},
          map()
        ) :: non_neg_integer()
  def emit({:exit, code}, _global), do: code

  def emit({:result, data, _renderer, code}, %{json: true}) do
    IO.puts(
      Jason.encode!(%{
        schema_version: @schema_version,
        ok: code == 0,
        data: json_safe(data)
      })
    )

    code
  end

  def emit({:result, data, renderer, code}, _global) do
    renderer.(data)
    code
  end

  def emit({:ok, data, _renderer}, %{json: true}) do
    IO.puts(
      Jason.encode!(%{
        schema_version: @schema_version,
        ok: true,
        data: json_safe(data)
      })
    )

    0
  end

  def emit({:ok, data, renderer}, _global) do
    renderer.(data)
    0
  end

  def emit({:error, %Error{} = error}, %{json: true}) do
    IO.puts(
      Jason.encode!(%{
        schema_version: @schema_version,
        ok: false,
        error: error_map(error)
      })
    )

    error.exit_code
  end

  def emit({:error, %Error{} = error}, _global) do
    IO.puts(:stderr, "error: #{error.message}")
    if error.hint, do: IO.puts(:stderr, "hint: #{error.hint}")
    error.exit_code
  end

  def emit({:partial, data, _renderer, %Error{} = error}, %{json: true}) do
    IO.puts(
      Jason.encode!(%{
        schema_version: @schema_version,
        ok: false,
        partial: true,
        data: json_safe(data),
        error: error_map(error)
      })
    )

    partial_exit_code()
  end

  def emit({:partial, data, renderer, %Error{} = error}, _global) do
    renderer.(data)
    IO.puts(:stderr, "error: #{error.message}")
    if error.hint, do: IO.puts(:stderr, "hint: #{error.hint}")
    partial_exit_code()
  end

  # Every partial result exits 7 so callers can detect partial execution
  # without inspecting the data. error.code keeps the underlying cause.
  defp partial_exit_code, do: 7

  defp error_map(%Error{} = error) do
    %{
      code: Atom.to_string(error.code),
      message: error.message,
      hint: error.hint,
      details: json_safe(error.details)
    }
  end

  @doc "Wraps a table cell in an ANSI colour when enabled."
  @spec colorize(String.t(), :muted | :warning | :danger | :success, boolean()) :: String.t()
  def colorize(value, _color, false), do: value
  def colorize(value, :muted, true), do: IO.ANSI.light_black() <> value <> IO.ANSI.reset()
  def colorize(value, :warning, true), do: IO.ANSI.yellow() <> value <> IO.ANSI.reset()
  def colorize(value, :danger, true), do: IO.ANSI.red() <> value <> IO.ANSI.reset()
  def colorize(value, :success, true), do: IO.ANSI.green() <> value <> IO.ANSI.reset()

  @doc """
  Formats a summary count as a muted dash when it is zero.

  Non-zero values are coloured with `tone`.
  """
  @spec stat_cell(term(), :muted | :warning | :danger, boolean(), boolean()) :: String.t()
  def stat_cell(value, tone, color, stale \\ false)

  def stat_cell(_value, _tone, color, true), do: colorize("?", :warning, color)
  def stat_cell(nil, _tone, color, false), do: colorize("?", :warning, color)
  def stat_cell(0, _tone, color, false), do: colorize("-", :muted, color)

  def stat_cell(value, tone, color, false) do
    colorize(to_string(value), tone, color)
  end

  @doc "Semantic tone for a checkout, workspace or repository counter."
  @spec stat_tone(atom()) :: :warning | :danger
  def stat_tone(field) do
    if field in [:dirty, :untracked, :unpushed, :branch_commits],
      do: :danger,
      else: :warning
  end

  @doc """
  Formats a live counter value using the shared rendering for tables and blocks.

  Zero counts use a muted dash, unknown/stale values a warning question mark,
  and known values the field's semantic tone.
  """
  @spec stat_value(term(), atom(), boolean(), keyword()) :: String.t()
  def stat_value(value, field, color, opts \\ []) do
    stale = Keyword.get(opts, :stale, false)
    stats_hidden = Keyword.get(opts, :stats_hidden, false)

    cond do
      stale and stats_hidden -> stat_cell(0, :muted, color)
      stale or is_nil(value) -> stat_cell("?", :warning, color)
      value in [0, "0"] -> stat_cell(0, :muted, color)
      true -> stat_cell(value, stat_tone(field), color)
    end
  end

  @doc "Formats a counter field from a row using the shared semantic rendering."
  @spec stat_field(map() | struct(), atom(), boolean()) :: String.t()
  def stat_field(row, field, color \\ false) do
    stat_value(Map.get(row, field), field, color,
      stale: Map.get(row, :stale, false),
      stats_hidden: Map.get(row, :stats_hidden, false)
    )
  end

  @doc "Formats a status word using the shared semantic colors."
  @spec status_cell(String.t(), boolean()) :: String.t()
  def status_cell("ok", true), do: colorize("ok", :success, true)
  def status_cell("warn", true), do: colorize("warn", :warning, true)
  def status_cell("fail", true), do: colorize("fail", :danger, true)
  def status_cell(status, _color), do: status

  @doc "Formats a risk/reason summary using the shared warning color."
  @spec risk_cell(String.t(), boolean()) :: String.t()
  def risk_cell(value, true), do: colorize(value, :warning, true)
  def risk_cell(value, _color), do: value

  @doc "Terminal width for wrapping human output."
  @spec columns(pos_integer()) :: pos_integer()
  def columns(default \\ 80) do
    case Integer.parse(EnvSource.get("COLUMNS") || "") do
      {columns, _} when columns > 0 ->
        columns

      _ ->
        case :io.columns() do
          {:ok, columns} when is_integer(columns) and columns > 0 -> columns
          _ -> default
        end
    end
  end

  @spec tty?() :: boolean()
  def tty? do
    if EnvSource.get("GITSPACE_NO_PROMPT") in ["1", "true", "yes"] do
      false
    else
      terminal?()
    end
  end

  @doc "Whether stdout is a terminal, independent of prompt settings."
  @spec stdout_tty?() :: boolean()
  def stdout_tty? do
    case File.read_link("/proc/self/fd/1") do
      {:ok, target} -> tty_path?(target)
      {:error, _} -> match?({:ok, _}, :io.columns())
    end
  end

  @doc "Whether text output should use ANSI colours for this invocation."
  @spec color_enabled?(map()) :: boolean()
  def color_enabled?(global) do
    not Map.get(global, :no_color, false) and not Map.get(global, :json, false) and
      stdout_tty?()
  end

  defp terminal? do
    case File.read_link("/proc/self/fd/0") do
      {:ok, target} -> tty_path?(target)
      {:error, _} -> match?({:ok, _}, :io.columns())
    end
  end

  defp tty_path?(target) do
    String.starts_with?(target, ["/dev/pts/", "/dev/tty"]) or target == "/dev/console"
  end

  @spec confirm?(String.t()) :: boolean()
  def confirm?(question) do
    case IO.gets(question <> " [y/N]: ") do
      :eof -> false
      {:error, _} -> false
      input -> String.downcase(String.trim(input)) in ["y", "yes"]
    end
  end

  @spec table([String.t()], [[term()]]) :: :ok
  def table(headers, rows) do
    formatted = Enum.map(rows, fn row -> Enum.map(row, &format_value/1) end)

    widths =
      [headers | formatted]
      |> Enum.zip_with(fn column -> column |> Enum.map(&display_width/1) |> Enum.max() end)

    header_line =
      headers
      |> Enum.zip(widths)
      |> Enum.map_join("  ", fn {value, width} -> pad(value, width) end)

    divider = Enum.map_join(widths, "  ", &String.duplicate("-", &1))

    IO.puts(header_line)
    IO.puts(divider)

    if formatted == [] do
      IO.puts("(none)")
    else
      Enum.each(formatted, fn row ->
        IO.puts(
          row
          |> Enum.zip(widths)
          |> Enum.map_join("  ", fn {value, width} -> pad(value, width) end)
        )
      end)
    end

    :ok
  end

  @doc """
  Formats a labelled block of fields.

  Fields are rendered as aligned `label: value` lines under `title`. Multi-line
  values are indented to align with the first line. Field values may also be
  `{:nested, lines}` for an indented sub-section or `{:wrap, tokens}` for a
  comma-separated list wrapped to the remaining terminal width.
  """
  @spec block(String.t(), [{String.t(), term()}], keyword()) :: String.t()
  def block(title, fields, opts \\ [])

  def block(title, [], _opts), do: title

  def block(title, fields, opts) do
    label_width =
      fields
      |> Enum.map(fn {label, _value} -> String.length(label) end)
      |> Enum.max()

    max_columns = Keyword.get(opts, :columns)

    rendered =
      Enum.flat_map(fields, fn {label, value} ->
        render_block_value(label, label_width, value, max_columns)
      end)

    Enum.join([title | rendered], "\n")
  end

  @doc "Prints rendered blocks separated by blank lines, or `(none)` when empty."
  @spec print_blocks([String.t()]) :: :ok
  def print_blocks([]), do: IO.puts("(none)")
  def print_blocks(blocks), do: IO.puts(Enum.join(blocks, "\n\n"))

  @doc """
  Renders a list according to the verbosity level.

  Level 0 calls `:table`, level 1 maps `:overview` into blocks, and level 2
  maps `:complete` (falling back to `:overview`) into blocks.
  """
  @spec render_list(non_neg_integer(), [term()], keyword()) :: term()
  def render_list(level, items, opts) do
    overview = Keyword.fetch!(opts, :overview)
    complete = Keyword.get(opts, :complete, overview)
    table = Keyword.fetch!(opts, :table)

    cond do
      level >= 2 -> items |> Enum.map(complete) |> print_blocks()
      level == 1 -> items |> Enum.map(overview) |> print_blocks()
      true -> table.(items)
    end
  end

  @doc "Returns a field entry unless the value is unset."
  @spec optional_field(String.t(), term()) :: [{String.t(), term()}]
  def optional_field(_label, nil), do: []
  def optional_field(_label, ""), do: []
  def optional_field(label, value), do: [{label, value}]

  @spec format_value(term()) :: String.t()
  def format_value(nil), do: "-"
  def format_value(true), do: "yes"
  def format_value(false), do: "no"
  def format_value(value) when is_binary(value), do: value
  def format_value(value) when is_integer(value), do: Integer.to_string(value)
  def format_value(value) when is_atom(value), do: Atom.to_string(value)
  def format_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def format_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def format_value(value) when is_list(value), do: Enum.map_join(value, ", ", &format_value/1)

  def format_value(value) when is_map(value) do
    value
    |> Enum.sort_by(fn {key, _} -> to_string(key) end)
    |> Enum.map_join(" ", fn {key, val} -> "#{key}=#{format_value(val)}" end)
  end

  def format_value(value), do: inspect(value)

  @spec json_safe(term()) :: term()
  def json_safe(%DateTime{} = value), do: DateTime.to_iso8601(value)
  def json_safe(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  def json_safe(%Ecto.Association.NotLoaded{}), do: nil

  def json_safe(%_{} = struct) do
    struct
    |> Map.from_struct()
    |> json_safe()
  end

  def json_safe(%{} = map) do
    Map.new(map, fn {key, value} -> {key, json_safe(value)} end)
  end

  def json_safe(list) when is_list(list), do: Enum.map(list, &json_safe/1)
  def json_safe(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> json_safe()

  def json_safe(value)
      when is_binary(value) or is_number(value) or is_boolean(value) or is_nil(value) or
             is_atom(value),
      do: value

  def json_safe(value) do
    raise ArgumentError, "unsupported value in JSON output: #{inspect(value)}"
  end

  defp render_block_value(label, _label_width, {:nested, lines}, _max_columns) do
    ["  #{label}:"] ++ Enum.map(lines, fn line -> "    " <> line end)
  end

  defp render_block_value(label, label_width, {:wrap, tokens}, max_columns) do
    width = max((max_columns || columns()) - (label_width + 4), 10)
    render_field(label, label_width, wrap_tokens(tokens, width))
  end

  defp render_block_value(label, label_width, value, _max_columns) do
    render_field(label, label_width, String.split(to_string(value), "\n"))
  end

  defp render_field(label, label_width, [first | rest]) do
    prefix = "  " <> String.pad_trailing(label <> ":", label_width + 1) <> " "
    continuation = String.duplicate(" ", label_width + 4)
    [prefix <> first | Enum.map(rest, &(continuation <> &1))]
  end

  defp wrap_tokens(tokens, width) do
    {lines, current} =
      Enum.reduce(tokens, {[], nil}, fn token, {lines, current} ->
        cond do
          is_nil(current) ->
            {lines, token}

          String.length(current) + 1 + String.length(token) <= width ->
            {lines, current <> " " <> token}

          true ->
            {[current | lines], token}
        end
      end)

    Enum.reverse([current | lines])
    |> Enum.reject(&is_nil/1)
  end

  defp display_width(value) do
    value
    |> String.replace(@ansi, "")
    |> String.length()
  end

  defp pad(value, width) do
    value <> String.duplicate(" ", max(width - display_width(value), 0))
  end
end

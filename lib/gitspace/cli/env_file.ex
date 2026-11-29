defmodule Gitspace.CLI.EnvFile do
  @moduledoc false

  alias Gitspace.{Env, Error}
  alias Gitspace.CLI.{Output, Terminal}

  @spec edit(Path.t(), keyword()) :: {:ok, [map()]} | {:error, Error.t()}
  def edit(path, opts \\ []) do
    with :ok <- ensure_tty(path),
         :ok <- ensure_file(path, opts[:mode]),
         {:ok, status} <- run_editor(path),
         :ok <- editor_status(status),
         {:ok, entries} <- Env.file_entries(path) do
      {:ok, entries}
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

  def render_path(%{path: path}), do: IO.puts(path)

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
      [System.get_env("VISUAL"), System.get_env("EDITOR"), "vi"]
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

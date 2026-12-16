defmodule Gitspace.RebaseJournal do
  @moduledoc """
  Remembers the last rebase batch so completed rebases can be rolled back.

  The journal lives at `<data>/rebase.json`. Each entry records the branch, the
  head before the rebase, and the head after it. `--abort` uses it to restore
  worktrees whose rebase already finished, but only while they are still at the
  recorded post-rebase head and their working tree is clean.
  """

  alias Gitspace.{AtomicFile, Config, Error}

  @schema_version 1

  @spec path(Config.t()) :: Path.t()
  def path(%Config{} = config), do: Path.join(config.data_dir, "rebase.json")

  @spec load(Config.t()) :: map() | nil
  def load(%Config{} = config) do
    with {:ok, body} <- File.read(path(config)),
         {:ok, %{} = data} <- Jason.decode(body),
         {:ok, normalized} <- normalize(data) do
      normalized
    else
      _ -> nil
    end
  end

  @spec save(Config.t(), map()) :: :ok | {:error, Error.t()}
  def save(%Config{} = config, data) when is_map(data) do
    data = Map.put(data, "schema_version", @schema_version)
    target = path(config)

    case AtomicFile.write(target, Jason.encode!(data)) do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot write rebase journal #{target}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  rescue
    error ->
      {:error,
       Error.new(:error, "cannot write rebase journal #{path(config)}",
         hint: Exception.message(error)
       )}
  end

  @spec entry(map() | nil, String.t()) :: map() | nil
  def entry(nil, _path), do: nil

  def entry(journal, path) do
    journal
    |> Map.get("entries", [])
    |> Enum.find(&(&1["path"] == path))
  end

  @spec record(Config.t(), String.t(), map()) :: :ok | {:error, Error.t()}
  def record(%Config{} = config, path, attrs) do
    journal = load(config) || %{"entries" => []}
    entries = Map.get(journal, "entries", [])
    existing = Enum.find(entries, &(&1["path"] == path))
    merged = Map.merge(existing || %{"path" => path}, attrs)

    entries =
      if existing do
        Enum.map(entries, fn entry -> if entry["path"] == path, do: merged, else: entry end)
      else
        entries ++ [merged]
      end

    save(config, Map.put(journal, "entries", entries))
  end

  defp normalize(data) when is_map(data) do
    version = Map.get(data, "schema_version", @schema_version)
    entries = Map.get(data, "entries", [])

    cond do
      version != @schema_version ->
        {:error, :unsupported_schema}

      not is_list(entries) ->
        {:error, :invalid_entries}

      not Enum.all?(entries, &valid_entry?/1) ->
        {:error, :invalid_entries}

      true ->
        {:ok, data |> Map.put("schema_version", @schema_version) |> Map.put("entries", entries)}
    end
  end

  defp valid_entry?(%{"path" => path} = entry) when is_binary(path) do
    Enum.all?(Map.take(entry, ["old_head", "new_head", "branch", "status", "repo"]), fn
      {_key, value} -> is_binary(value) or is_nil(value)
    end)
  end

  defp valid_entry?(_entry), do: false
end

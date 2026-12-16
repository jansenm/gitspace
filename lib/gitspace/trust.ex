defmodule Gitspace.Trust do
  @moduledoc """
  Local trust records for repository hooks.

  Trust is keyed by repository identity, hook directory and content hash. It is
  intentionally machine-local and never part of a project bundle.
  """

  alias Gitspace.{AtomicFile, Config, Error}

  @schema_version 1

  @spec path(Config.t()) :: Path.t()
  def path(%Config{data_dir: data_dir}), do: Path.join(data_dir, "trust.json")

  @spec entries(Config.t()) :: [map()]
  def entries(%Config{} = config) do
    case File.read(path(config)) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"hooks" => hooks}} when is_list(hooks) -> hooks
          _ -> []
        end

      {:error, _} ->
        []
    end
  end

  @spec trusted?(Config.t(), String.t(), String.t(), String.t()) :: boolean()
  def trusted?(%Config{} = config, repo, path, hash) do
    Enum.any?(entries(config), fn entry ->
      entry["repo"] == repo and entry["path"] == path and entry["hash"] == hash
    end)
  end

  @doc "The previously recorded hash for a trust slot when it differs from current."
  @spec previous_hash([map()], String.t(), String.t(), String.t() | nil) :: String.t() | nil
  def previous_hash(entries, repo, path, current_hash) do
    case Enum.find(entries, &(&1["repo"] == repo and &1["path"] == path)) do
      %{"hash" => old} when is_binary(old) and old != current_hash -> old
      _ -> nil
    end
  end

  @spec allow(Config.t(), String.t(), String.t(), String.t()) :: :ok | {:error, Error.t()}
  def allow(%Config{} = config, repo, path, hash) do
    entry = %{
      "repo" => repo,
      "path" => path,
      "hash" => hash,
      "allowed_at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }

    entries =
      entries(config)
      |> Enum.reject(&(&1["repo"] == repo and &1["path"] == path))
      |> Kernel.++([entry])

    save(config, entries)
  end

  @spec revoke(Config.t(), String.t(), String.t() | nil) :: :ok | {:error, Error.t()}
  def revoke(%Config{} = config, repo, path \\ nil) do
    entries =
      Enum.reject(entries(config), fn entry ->
        entry["repo"] == repo and (is_nil(path) or entry["path"] == path)
      end)

    save(config, entries)
  end

  defp save(%Config{} = config, entries) do
    body = %{"schema_version" => @schema_version, "hooks" => entries}
    path = path(config)

    with :ok <- AtomicFile.write(path, Jason.encode!(body, pretty: true) <> "\n", mode: 0o600) do
      :ok
    else
      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot write #{path}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  end
end

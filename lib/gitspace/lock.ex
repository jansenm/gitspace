defmodule Gitspace.Lock do
  @moduledoc """
  Simple cross-process mutation lock based on atomic directory creation.

  The lock directory contains an owner file with the OS process id and a random
  token. Locks whose owner pid is no longer alive are treated as stale and
  removed.
  """

  alias Gitspace.Error

  @default_timeout 10_000
  @poll_interval 50
  @stale_owner_ms 60_000

  @type lock :: %{path: Path.t(), token: String.t()}

  @spec acquire(Path.t(), keyword()) :: {:ok, lock()} | {:error, Error.t()}
  def acquire(path, opts \\ []) do
    path = Path.expand(path)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    token = Base.url_encode64(:crypto.strong_rand_bytes(9), padding: false)
    deadline = System.monotonic_time(:millisecond) + timeout

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- try_acquire(path, token, deadline) do
      {:ok, %{path: path, token: token}}
    end
  end

  @spec release(lock()) :: :ok
  def release(%{path: path, token: token}) do
    case File.read(owner_path(path)) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"token" => ^token}} -> _ = File.rm_rf(path)
          _ -> :ok
        end

      {:error, _} ->
        :ok
    end

    :ok
  end

  @spec held?(Path.t()) :: boolean()
  def held?(path), do: File.dir?(Path.expand(path))

  defp try_acquire(path, token, deadline) do
    case File.mkdir(path) do
      :ok ->
        write_owner(path, token)

      {:error, :eexist} ->
        cond do
          stale?(path) ->
            _ = File.rm_rf(path)
            try_acquire(path, token, deadline)

          System.monotonic_time(:millisecond) >= deadline ->
            {:error,
             Error.new(:refused, "another gitspace process is mutating this data directory",
               hint: "wait for it to finish, or remove #{path} if no gitspace process is running",
               details: %{lock: path}
             )}

          true ->
            Process.sleep(@poll_interval)
            try_acquire(path, token, deadline)
        end

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot create mutation lock #{path}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  end

  defp write_owner(path, token) do
    body = Jason.encode!(%{"pid" => System.pid(), "token" => token, "time" => DateTime.utc_now()})

    case File.write(owner_path(path), body, [:sync]) do
      :ok ->
        :ok

      {:error, reason} ->
        _ = File.rm_rf(path)

        {:error,
         Error.new(:error, "cannot write mutation lock #{path}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  end

  defp stale?(path) do
    case File.read(owner_path(path)) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok, %{"pid" => pid}} when is_binary(pid) ->
            not process_alive?(pid)

          _ ->
            lock_age_ms(path) > @stale_owner_ms
        end

      {:error, :enoent} ->
        lock_age_ms(path) > @stale_owner_ms

      {:error, _} ->
        false
    end
  end

  defp process_alive?(pid), do: File.exists?(Path.join("/proc", pid))

  defp lock_age_ms(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> max(System.os_time(:second) - mtime, 0) * 1000
      _ -> 0
    end
  end

  defp owner_path(path), do: Path.join(path, "owner")
end

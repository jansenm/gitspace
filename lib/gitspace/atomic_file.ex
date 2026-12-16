defmodule Gitspace.AtomicFile do
  @moduledoc """
  Writes files atomically with unique temporary names.

  Data is written and synced to a temporary file in the same directory, then
  renamed over the destination. Unique temporary names keep concurrent writers
  from clobbering each other's staging files.
  """

  import Bitwise, only: [band: 2]

  @spec write(Path.t(), iodata(), keyword()) :: :ok | {:error, term()}
  def write(path, data, opts \\ []) do
    path = Path.expand(path)
    mode = Keyword.get(opts, :mode) || existing_mode(path)
    tmp = tmp_path(path)

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- write_and_sync(tmp, data),
         :ok <- maybe_chmod(tmp, mode),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, reason}
    end
  end

  @spec write!(Path.t(), iodata(), keyword()) :: :ok
  def write!(path, data, opts \\ []) do
    case write(path, data, opts) do
      :ok ->
        :ok

      {:error, reason} ->
        raise "cannot write #{path}: #{:file.format_error(reason)}"
    end
  end

  defp tmp_path(path) do
    suffix =
      System.pid() <>
        "-" <>
        Integer.to_string(System.unique_integer([:positive])) <>
        "-" <>
        Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)

    path <> ".tmp-" <> suffix
  end

  defp write_and_sync(path, data) do
    case :file.open(String.to_charlist(path), [:write, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- :file.write(fd, data),
               :ok <- :file.sync(fd) do
            :ok
          end
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp maybe_chmod(_path, nil), do: :ok
  defp maybe_chmod(path, mode), do: File.chmod(path, mode)

  defp existing_mode(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> band(mode, 0o777)
      _ -> nil
    end
  end
end

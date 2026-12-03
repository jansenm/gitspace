defmodule Gitspace.Prune do
  @moduledoc """
  Removes workspace-owned files and now-empty directories after removals.

  A workspace owns its environment files in the topic directory. They are
  removed only when the workspace itself is torn down; a directory that still
  contains anything else is kept. Parent directories are pruned upwards but a
  project directory is always the stopping point.
  """

  @workspace_files ~w(.env .env.local .envrc .envrc.local)

  @doc "The files a workspace owns in its topic directory."
  @spec workspace_files() :: [String.t()]
  def workspace_files, do: @workspace_files

  @doc """
  Deletes the workspace-owned files from `dir` and returns the removed paths.

  Only regular files and symlinks with a known name are touched. Anything else
  in the directory is left alone.
  """
  @spec remove_workspace_files(Path.t()) :: [Path.t()]
  def remove_workspace_files(dir) do
    dir = Path.expand(dir)

    Enum.flat_map(@workspace_files, fn name ->
      path = Path.join(dir, name)

      case File.lstat(path) do
        {:ok, %File.Stat{type: type}} when type in [:regular, :symlink] ->
          case File.rm(path) do
            :ok -> [path]
            {:error, _} -> []
          end

        _ ->
          []
      end
    end)
  end

  @doc """
  Removes `dir` and then its parents while they are empty, stopping before
  `stop`. `stop` itself is never removed.

  Returns the removed directories, deepest first.
  """
  @spec empty_parents(Path.t(), Path.t()) :: [Path.t()]
  def empty_parents(dir, stop) do
    dir = Path.expand(dir)
    stop = Path.expand(stop)

    prune(dir, stop, [])
  end

  defp prune(dir, stop, removed) do
    cond do
      dir == stop ->
        Enum.reverse(removed)

      not within?(dir, stop) ->
        Enum.reverse(removed)

      not File.dir?(dir) ->
        Enum.reverse(removed)

      not empty_dir?(dir) ->
        Enum.reverse(removed)

      true ->
        case File.rmdir(dir) do
          :ok -> prune(Path.dirname(dir), stop, [dir | removed])
          {:error, _} -> Enum.reverse(removed)
        end
    end
  end

  defp empty_dir?(dir) do
    case File.ls(dir) do
      {:ok, []} -> true
      _ -> false
    end
  end

  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")
end

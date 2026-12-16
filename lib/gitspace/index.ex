defmodule Gitspace.Index do
  @moduledoc """
  Owns the SQLite index lifecycle.

  The CLI starts the repo on demand; there is no daemon. Migrations run on every
  start (a no-op when current). The index is disposable: `doctor reindex`
  rebuilds it from git and the workspace markers.
  """

  import Ecto.Query

  alias Gitspace.{Config, Error, Lock, Projects, Repo, Repos, Workspaces}
  alias Gitspace.Index.{Checkout, Repository}

  @busy_retries 6
  @busy_timeout 15_000

  @spec ensure_started(Config.t(), keyword()) :: :ok
  def ensure_started(%Config{} = config, opts \\ []) do
    db_path = Config.db_path(config)
    File.mkdir_p!(Path.dirname(db_path))

    retry_busy(fn ->
      start_repo(db_path, opts)
      configure_connection()
      migrate_db(db_path)
    end)

    :ok
  end

  @spec started?() :: boolean()
  def started?, do: is_pid(Process.whereis(Repo))

  @spec stop() :: :ok
  def stop do
    if started?() do
      try do
        Repo.stop()
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  @spec migrate() :: :ok
  def migrate do
    migrate_db(database_path())
  end

  defp migrate_db(db_path) do
    lock_path = Path.join(Path.dirname(db_path), ".index-migrate.lock")

    if migrated?() do
      :ok
    else
      case Lock.acquire(lock_path, timeout: 30_000) do
        {:ok, lock} ->
          try do
            unless migrated?() do
              Ecto.Migrator.run(Repo, migrations_path(), :up, all: true, log: false)
            end

            :ok
          after
            Lock.release(lock)
          end

        {:error, error} ->
          raise error
      end
    end
  end

  defp database_path do
    %{rows: rows} = Ecto.Adapters.SQL.query!(Repo, "PRAGMA database_list", [])

    Enum.find_value(rows, fn [_seq, name, file] ->
      if name == "main" and is_binary(file) and file != "", do: file
    end)
  end

  @doc "Rebuilds the cache from git and the workspace markers."
  @spec reindex(Config.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def reindex(%Config{} = config, opts \\ []) do
    ensure_started(config)
    discovered = Repos.discover(config)
    progress = opts[:on_progress]

    repos = Repo.all(Repository)
    total = length(repos)

    repo_results =
      repos
      |> Enum.with_index(1)
      |> Enum.map(fn {repo, index} ->
        notify(progress, {:start, index, total, repo.slug})

        result =
          cond do
            is_nil(repo.bare_path) ->
              {:external, repo.slug}

            not File.dir?(repo.bare_path) ->
              {:missing_mirror, repo.slug}

            true ->
              case Repos.sync(config, repo) do
                {:ok, summary} -> {:ok, summary}
                {:error, error} -> {:error, repo.slug, error}
              end
          end

        case result do
          {:ok, _summary} ->
            notify(progress, {:ok, index, total, repo.slug})

          {:external, _slug} ->
            notify(progress, {:ok, index, total, repo.slug})

          {:missing_mirror, slug} ->
            notify(progress, {:error, index, total, slug, "mirror missing"})

          {:error, slug, error} ->
            notify(progress, {:error, index, total, slug, error.message})
        end

        result
      end)

    with {:ok, workspace_result} <- Workspaces.reindex(config) do
      missing = mark_missing_checkouts()

      imported =
        repo_results
        |> Enum.flat_map(fn
          {:ok, summary} -> [summary]
          _ -> []
        end)
        |> Enum.map(& &1.imported)
        |> Enum.sum()

      issues =
        discovered.issues ++
          Enum.flat_map(repo_results, fn
            {:error, slug, error} -> [%{kind: :repository, repo: slug, reason: error.message}]
            {:missing_mirror, slug} -> [%{kind: :missing_mirror, repo: slug}]
            _ -> []
          end)

      {:ok,
       %{
         projects: length(Projects.list(config)),
         repositories: length(repo_results),
         discovered_repositories: discovered.discovered,
         imported_checkouts: imported,
         missing_checkouts: missing,
         workspaces: workspace_result.workspaces,
         workspace_members: workspace_result.members,
         issues: issues ++ workspace_result.issues,
         orphaned_workspaces: workspace_result.orphaned
       }}
    end
  end

  @spec migrations_path() :: Path.t()
  def migrations_path do
    Application.app_dir(:gitspace, "priv/repo/migrations")
  end

  defp notify(nil, _event), do: :ok
  defp notify(callback, event) when is_function(callback, 1), do: callback.(event)

  defp start_repo(db_path, opts) do
    case Process.whereis(Repo) do
      nil ->
        {:ok, _pid} =
          Repo.start_link(
            database: db_path,
            pool_size: Keyword.get(opts, :pool_size, 1),
            busy_timeout: @busy_timeout,
            log: false,
            stacktrace: false
          )

        :ok

      _pid ->
        :ok
    end
  end

  defp retry_busy(fun, attempt \\ 0) do
    try do
      fun.()
    rescue
      error ->
        if busy_error?(error) and attempt < @busy_retries do
          Process.sleep(100 * (attempt + 1))
          retry_busy(fun, attempt + 1)
        else
          reraise error, __STACKTRACE__
        end
    end
  end

  defp busy_error?(error) do
    message = Exception.message(error) |> String.downcase()
    String.contains?(message, "busy") or String.contains?(message, "locked")
  rescue
    _ -> false
  end

  defp migrated? do
    applied =
      Ecto.Adapters.SQL.query!(Repo, "SELECT version FROM schema_migrations", [])
      |> Map.fetch!(:rows)
      |> List.flatten()
      |> Enum.map(&to_string/1)
      |> MapSet.new()

    expected =
      migrations_path()
      |> Path.join("*.exs")
      |> Path.wildcard()
      |> Enum.map(fn file ->
        file
        |> Path.basename()
        |> String.split("_")
        |> hd()
      end)
      |> MapSet.new()

    MapSet.subset?(expected, applied)
  rescue
    _ -> false
  end

  defp configure_connection do
    Ecto.Adapters.SQL.query!(Repo, "PRAGMA journal_mode=WAL", [])
    Ecto.Adapters.SQL.query!(Repo, "PRAGMA foreign_keys=ON", [])
    Ecto.Adapters.SQL.query!(Repo, "PRAGMA busy_timeout=#{@busy_timeout}", [])
    :ok
  end

  defp mark_missing_checkouts do
    now = DateTime.utc_now()

    missing =
      Repo.all(Checkout)
      |> Enum.filter(&(not File.dir?(&1.path) and &1.state != "missing"))
      |> Enum.map(& &1.id)

    if missing == [] do
      0
    else
      {count, _} =
        from(c in Checkout, where: c.id in ^missing)
        |> Repo.update_all(
          set: [
            state: "missing",
            dirty: nil,
            ahead: nil,
            behind: nil,
            untracked: nil,
            unpushed: nil,
            branch_commits: nil,
            last_status_at: nil,
            last_seen_at: now
          ]
        )

      count
    end
  end
end

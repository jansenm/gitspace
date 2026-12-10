defmodule Gitspace.CLI.Fetch do
  @moduledoc false

  alias Gitspace.{Error, Projects, Repos, Targets}
  alias Gitspace.CLI.{Helpers, Progress}
  alias Gitspace.Index.{Checkout, Repository}

  @options [all: :boolean, prune: :boolean, tags: :boolean, force: :boolean] ++
             Helpers.global_strict()

  def run(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, @options),
         {:ok, selection} <- selection(opts, rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, repos, skipped} <- repositories(config, selection) do
      execute(
        global,
        opts,
        config,
        fn progress, fetch_opts ->
          Repos.fetch_repos(config, repos, Keyword.put(fetch_opts, :on_progress, progress))
        end,
        %{
          targets: rest,
          all: selection == :all,
          skipped: skipped,
          inline: length(repos) > 1
        }
      )
    end
  end

  def run_repo(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, @options),
         {:ok, selector} <- selector(opts, rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, target, inline?} <- repo_target(config, selector) do
      execute(
        global,
        opts,
        config,
        fn progress, fetch_opts ->
          repo_fetch(config, target, progress, fetch_opts)
        end,
        %{inline: inline?}
      )
    end
  end

  defp execute(global, opts, config, fetch_fun, meta) do
    progress = Progress.callback(global, "fetching")
    inline = !!meta[:inline] and not is_nil(progress)
    prune = prune?(opts, config)
    tags = tags?(opts)
    force = !!opts[:force]
    fetch_opts = [prune: prune, tags: tags, force: force]

    case fetch_fun.(progress, fetch_opts) do
      {:ok, repos} ->
        data =
          meta
          |> Map.merge(%{
            fetched: Enum.map(repos, & &1.slug),
            failed: [],
            inline: inline,
            prune: prune,
            tags: tags,
            force: force
          })

        {:ok, data, &render/1}

      {:partial, ok, errors} ->
        data =
          meta
          |> Map.merge(%{
            fetched: Enum.map(ok, & &1.slug),
            failed: Enum.map(errors, fn {slug, error} -> %{repo: slug, error: error.message} end),
            inline: inline,
            prune: prune,
            tags: tags,
            force: force
          })

        {:error,
         Error.new(:partial, "fetch failed for #{length(errors)} repository(ies)",
           hint: "failed: #{Enum.map_join(errors, ", ", fn {slug, _} -> slug end)}",
           details: data
         )}

      {:error, error} ->
        {:error, error}
    end
  end

  defp selection(opts, []) do
    if opts[:all], do: {:ok, :all}, else: {:ok, :current}
  end

  defp selection(opts, targets) do
    if opts[:all] do
      {:error, Error.new(:usage, "--all does not take a target")}
    else
      {:ok, targets}
    end
  end

  defp repositories(config, :all) do
    config
    |> Repos.list()
    |> Enum.map(& &1.repo)
    |> split_repositories()
  end

  defp repositories(config, :current) do
    with {:ok, resolved} <- current_resolved(config) do
      resolved
      |> Enum.map(&repositories_for(config, &1))
      |> combine_repositories()
    end
  end

  defp repositories(config, targets) when is_list(targets) do
    targets
    |> Enum.map(&target_repositories(config, &1))
    |> combine_repositories()
  end

  defp current_resolved(config) do
    case Targets.resolve(config, ".") do
      {:ok, {:workspace, _} = resolved} ->
        {:ok, [resolved]}

      {:ok, {:member, _, _} = resolved} ->
        {:ok, [resolved]}

      {:ok, {:checkout, _} = resolved} ->
        {:ok, [resolved]}

      _ ->
        case Projects.current(config) do
          {:ok, project} -> {:ok, [{:project, project}]}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp target_repositories(config, target) do
    with {:ok, resolved} <- Targets.resolve(config, target),
         {:ok, repos} <- repositories_for(config, resolved) do
      {:ok, repos}
    end
  end

  defp repositories_for(_config, {:workspace, workspace}) do
    workspace.members
    |> Enum.map(&repository_for_checkout(&1.checkout))
    |> collect_repositories()
  end

  defp repositories_for(_config, {:member, _workspace, member}) do
    [repository_for_checkout(member.checkout)]
    |> collect_repositories()
  end

  defp repositories_for(_config, {:checkout, checkout}) do
    [repository_for_checkout(checkout)]
    |> collect_repositories()
  end

  defp repositories_for(_config, {:repo, repo}), do: {:ok, [repo]}

  defp repositories_for(config, {:project, project}) do
    Projects.resolve_members(config, project)
  end

  defp repositories_for(_config, _resolved) do
    {:error,
     Error.new(:usage, "fetch needs a workspace, workspace:member, checkout, repo or project")}
  end

  defp repository_for_checkout(%Checkout{repository: %Repository{} = repo}), do: repo

  defp repository_for_checkout(%Checkout{repository_id: id}) when is_binary(id) do
    Gitspace.Repo.get(Repository, id)
  end

  defp repository_for_checkout(_checkout), do: nil

  defp collect_repositories(repos) do
    repos = Enum.reject(repos, &is_nil/1)
    {:ok, repos}
  end

  defp combine_repositories(results) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, repos}, {:ok, acc} -> {:cont, {:ok, acc ++ repos}}
      {:error, error}, _acc -> {:halt, {:error, error}}
    end)
    |> case do
      {:ok, repos} -> split_repositories(repos)
      {:error, error} -> {:error, error}
    end
  end

  defp split_repositories(repos) do
    {repos, skipped} =
      repos
      |> Enum.uniq_by(& &1.id)
      |> Enum.split_with(&is_binary(&1.bare_path))

    case repos do
      [] ->
        {:error,
         Error.new(:refused, "the selected targets have no fetchable mirrors",
           hint:
             "external checkouts have no mirror; register their remote with `gitspace repo add`"
         )}

      repos ->
        skipped =
          Enum.map(skipped, fn repo ->
            %{repo: repo.slug, reason: "external checkout has no mirror"}
          end)

        {:ok, repos, skipped}
    end
  end

  defp selector(opts, []) do
    if opts[:all],
      do: {:ok, :all},
      else: {:error, Error.new(:usage, "usage: gitspace repo fetch <repo|project>|--all")}
  end

  defp selector(opts, [selector]) do
    if opts[:all] do
      {:error, Error.new(:usage, "--all does not take a target")}
    else
      {:ok, selector}
    end
  end

  defp selector(_opts, _rest) do
    {:error, Error.new(:usage, "usage: gitspace repo fetch <repo|project>|--all")}
  end

  defp repo_target(_config, :all), do: {:ok, :all, true}

  defp repo_target(config, "project:" <> name) do
    with {:ok, project} <- Projects.get(config, name) do
      {:ok, {:project, project}, true}
    end
  end

  defp repo_target(config, selector) do
    case Repos.get(config, selector) do
      {:ok, _repo} ->
        {:ok, selector, false}

      {:error, _} ->
        case Projects.get(config, selector) do
          {:ok, project} -> {:ok, {:project, project}, true}
          {:error, _} -> {:ok, selector, false}
        end
    end
  end

  defp repo_fetch(config, :all, progress, opts),
    do: Repos.fetch_selector(config, :all, Keyword.put(opts, :on_progress, progress))

  defp repo_fetch(config, {:project, project}, progress, opts),
    do: Repos.fetch_project(config, project, Keyword.put(opts, :on_progress, progress))

  defp repo_fetch(config, selector, progress, opts),
    do: Repos.fetch_selector(config, selector, Keyword.put(opts, :on_progress, progress))

  defp prune?(opts, config) do
    case opts[:prune] do
      true -> true
      false -> false
      _ -> config.fetch_prune
    end
  end

  defp tags?(opts) do
    case opts[:tags] do
      true -> true
      false -> false
      _ -> nil
    end
  end

  defp render(%{inline: true, fetched: fetched} = data) do
    IO.puts("fetched #{length(fetched)} repositories")
    render_skipped(data)
  end

  defp render(%{fetched: fetched} = data) do
    Enum.each(fetched, &IO.puts("fetched #{&1}"))

    Enum.each(Map.get(data, :failed, []), fn failure ->
      IO.puts(:stderr, "failed #{failure.repo}: #{failure.error}")
    end)

    render_skipped(data)
  end

  defp render_skipped(data) do
    Enum.each(Map.get(data, :skipped, []), fn skipped ->
      IO.puts(:stderr, "skipped #{skipped.repo}: #{skipped.reason}")
    end)
  end
end

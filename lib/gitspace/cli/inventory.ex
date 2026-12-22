defmodule Gitspace.CLI.Inventory do
  @moduledoc """
  CLI adapter and renderer for inbox, `ls`, `status` and `show`.

  The read-model queries live in `Gitspace.Inventory`; this module parses
  options, resolves targets, emits progress and formats/emits the results.
  Other CLI modules that need the adapter alias it explicitly as
  `CoreInventory` to distinguish it from the domain module.
  """

  alias Gitspace.{Error, Inventory, Repo, Targets, Workspaces}
  alias Gitspace.Index.Repository
  alias Gitspace.CLI.{Helpers, Output, Progress, Render}
  alias Gitspace.Git.Changes

  def inbox(global, args) do
    with {:ok, opts, rest} <-
           Helpers.parse(
             args,
             [refresh: :boolean] ++ Helpers.global_strict()
           ),
         :ok <- Helpers.no_extra_args(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      progress = Progress.callback(global, "refreshing")

      {:ok,
       Inventory.inbox(config,
         refresh: !!opts[:refresh],
         include_snoozed: !!opts[:include_snoozed],
         progress: progress
       ), &Render.Inventory.render_inbox/1}
    end
  end

  def ls(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, ls_strict()),
         :ok <- Helpers.no_extra_args(rest),
         :ok <- validate_ls_options(opts),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      progress = if opts[:refresh], do: Progress.callback(global, "refreshing"), else: nil

      rows =
        Inventory.ls(config,
          refresh: opts[:refresh],
          progress: progress,
          repo: opts[:repo],
          workspace: opts[:workspace],
          project: opts[:project],
          topic: opts[:topic],
          label: opts[:label],
          state: opts[:state],
          kind: opts[:kind],
          source: opts[:source],
          all: !!opts[:all],
          snoozed: !!opts[:snoozed]
        )

      level = Helpers.verbosity_level(global, opts)
      color = !global.no_color and Output.stdout_tty?()

      if opts[:summary] do
        {:ok, %{workspaces: summarize_workspaces(config, rows)},
         &Render.Inventory.render_ls_summary(&1, color, level)}
      else
        {:ok, %{checkouts: rows, paths: !!opts[:paths]},
         &Render.Inventory.render_ls(&1, color, level)}
      end
    end
  end

  def status(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, status_strict(), l: :long, v: :diff),
         :ok <- validate_status_options(opts),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      progress = if opts[:refresh], do: Progress.callback(global, "refreshing"), else: nil

      case rest do
        [target] ->
          status_target(config, target, opts, progress)

        _ ->
          {:error,
           Error.new(:usage, "usage: gitspace status <target>",
             hint: "use `gitspace` for the inbox"
           )}
      end
    end
  end

  defp detail?(opts), do: !!opts[:long] or !!opts[:diff]

  defp validate_status_options(opts) do
    case opts[:diff_lines] do
      nil -> :ok
      lines when is_integer(lines) and lines >= 0 -> :ok
      _ -> {:error, Error.new(:usage, "--diff-lines must be a non-negative integer")}
    end
  end

  def show(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [refresh: :boolean] ++ Helpers.global_strict()),
         {:ok, target} <- one_arg(rest, "gitspace show <target>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, resolved} <- Targets.resolve(config, target) do
      refresh = opts[:refresh]
      progress = if refresh, do: Progress.callback(global, "refreshing"), else: nil

      case resolved do
        {:workspace, workspace} ->
          case Inventory.show_workspace(config, workspace.name,
                 refresh: refresh,
                 progress: progress
               ) do
            {:ok, row} ->
              {:ok, %{workspace: static_workspace(row)},
               &Render.Inventory.render_show_workspace/1}

            {:error, error} ->
              {:error, error}
          end

        {:member, _workspace, member} ->
          checkout =
            config
            |> Inventory.show_checkout(member.checkout, refresh: refresh)
            |> static_checkout()

          {:ok, %{checkout: checkout}, &Render.Inventory.render_show_checkout/1}

        {:checkout, checkout} ->
          checkout =
            config
            |> Inventory.show_checkout(checkout, refresh: refresh)
            |> static_checkout()

          {:ok, %{checkout: checkout}, &Render.Inventory.render_show_checkout/1}

        {:project, project} ->
          members =
            Enum.map(project.members, fn key ->
              case Repo.get_by(Repository, remote_key: key) do
                %Repository{slug: slug} -> slug
                nil -> key
              end
            end)

          workspaces = project_workspaces(config, project)

          if refresh do
            checkouts =
              Enum.flat_map(workspaces, fn workspace ->
                workspace.members
                |> Enum.map(& &1.checkout)
                |> Enum.reject(&is_nil/1)
              end)

            Inventory.refresh_checkouts(config, checkouts, progress: progress)
          end

          {:ok,
           %{
             project: project,
             members: members,
             workspaces: workspaces
           }, &Render.Inventory.render_show_project/1}

        {:repo, repo} ->
          checkouts =
            Inventory.ls(config, repo: repo.slug, refresh: refresh, progress: progress)
            |> Enum.map(&static_checkout/1)

          {:ok,
           %{
             repo: repo_map(repo),
             checkouts: checkouts
           }, &Render.Inventory.render_show_repo/1}
      end
    end
  end

  def path(_global, args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- one_arg(rest, "gitspace path <target>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, result} <- Targets.path_for(config, target) do
      {:ok, result, &Render.Inventory.render_path/1}
    end
  end

  defp status_target(config, target, opts, progress) do
    with {:ok, resolved} <- Targets.resolve(config, target) do
      resolved_status(config, resolved, opts, progress)
    end
  end

  defp resolved_status(config, resolved, opts, progress) do
    case resolved do
      {:workspace, workspace} ->
        case Inventory.workspace_status(config, workspace.name,
               refresh: opts[:refresh],
               progress: progress
             ) do
          {:ok, row} ->
            row = with_member_details(row, opts)

            {:ok, %{workspace: row, refreshed: !!opts[:refresh]},
             &Render.Inventory.render_workspace_status/1}

          {:error, error} ->
            {:error, error}
        end

      {:member, _workspace, member} ->
        row = Inventory.checkout_status(config, member.checkout, refresh: opts[:refresh])
        {:ok, checkout_data(row, opts), &Render.Inventory.render_checkout_status/1}

      {:checkout, checkout} ->
        row = Inventory.checkout_status(config, checkout, refresh: opts[:refresh])
        {:ok, checkout_data(row, opts), &Render.Inventory.render_checkout_status/1}

      {:project, project} ->
        checkouts =
          Inventory.ls(config,
            project: project.name,
            refresh: opts[:refresh],
            progress: progress
          )
          |> with_checkout_details(opts)

        {:ok, %{project: project, checkouts: checkouts},
         &Render.Inventory.render_project_status/1}

      {:repo, repo} ->
        checkouts =
          Inventory.ls(config,
            repo: repo.slug,
            refresh: opts[:refresh],
            progress: progress
          )
          |> with_checkout_details(opts)

        {:ok, %{repo: repo.slug, checkouts: checkouts}, &Render.Inventory.render_repo_status/1}
    end
  end

  defp with_member_details(row, opts) do
    if detail?(opts) do
      Map.update!(row, :members, fn members ->
        Enum.map(members, fn member -> Map.merge(member, details(member.path, opts)) end)
      end)
    else
      row
    end
  end

  defp with_checkout_details(rows, opts) do
    if detail?(opts) do
      Enum.map(rows, fn row -> Map.merge(row, details(row.path, opts)) end)
    else
      rows
    end
  end

  defp checkout_data(row, opts) do
    data = %{checkout: row, refreshed: !!opts[:refresh]}

    if detail?(opts) do
      Map.merge(data, details(row.path, opts))
    else
      data
    end
  end

  defp details(path, opts) do
    details =
      case Changes.entries(path) do
        {:ok, entries} -> %{changes: entries}
        {:error, reason} -> %{changes_error: error_text(reason)}
      end

    if opts[:diff] do
      case Changes.diff(path, max_lines: opts[:diff_lines] || 200) do
        {:ok, diff} -> Map.put(details, :diff, diff)
        {:error, reason} -> Map.put(details, :diff_error, error_text(reason))
      end
    else
      details
    end
  end

  defp error_text(%{stderr: stderr}) when is_binary(stderr) and stderr != "",
    do: String.trim(stderr)

  defp error_text(other), do: inspect(other)

  defp ls_strict do
    [
      repo: :string,
      workspace: :string,
      project: :string,
      topic: :string,
      label: :string,
      state: :string,
      kind: :string,
      source: :string,
      all: :boolean,
      snoozed: :boolean,
      summary: :boolean,
      paths: :boolean,
      refresh: :boolean
    ] ++ Helpers.global_strict()
  end

  defp status_strict do
    [refresh: :boolean, long: :boolean, diff: :boolean, diff_lines: :integer] ++
      Helpers.global_strict()
  end

  defp one_arg([arg], _usage), do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp repo_map(repo) do
    %{
      id: repo.id,
      slug: repo.slug,
      remote_url: repo.remote_url,
      origin_kind: repo.origin_kind,
      bare_path: repo.bare_path,
      default_branch: repo.default_branch,
      state: repo.state,
      last_fetched_at: repo.last_fetched_at,
      last_fetch_error: repo.last_fetch_error
    }
  end

  defp validate_ls_options(opts) do
    if !!opts[:paths] and !!opts[:summary] do
      {:error, Error.new(:usage, "--paths and --summary are mutually exclusive")}
    else
      :ok
    end
  end

  defp summarize_workspaces(config, rows) do
    rows
    |> Enum.filter(& &1.workspace)
    |> Enum.group_by(& &1.workspace)
    |> Enum.map(fn {workspace, members} ->
      first = hd(members)

      counts =
        members
        |> Inventory.affected_counts(max_age: config.status_max_age)
        |> Map.put(
          :dirty,
          Enum.count(members, fn row ->
            (row.dirty || 0) > 0 or (row.untracked || 0) > 0
          end)
        )

      %{
        workspace: workspace,
        project: first.project,
        topic: first.topic,
        members: length(members),
        owned: Enum.count(members, &(&1.ownership == "owned")),
        borrowed: Enum.count(members, &(&1.ownership == "borrowed")),
        snoozed: Enum.any?(members, & &1.snoozed),
        snoozed_until: Enum.find_value(members, & &1.snoozed_until),
        snooze_reason: Enum.find_value(members, & &1.snooze_reason),
        stats_hidden: Enum.any?(members, & &1.stats_hidden)
      }
      |> Map.merge(counts)
    end)
    |> Enum.sort_by(&{&1.project || "", &1.topic || "", &1.workspace})
  end

  defp static_checkout(row) do
    Map.drop(row, [
      :state,
      :dirty,
      :ahead,
      :behind,
      :unpushed,
      :untracked,
      :branch_commits,
      :stale,
      :stats_hidden,
      :operation,
      :risk,
      :age,
      :last_status_at,
      :last_seen_at
    ])
  end

  defp static_workspace(row) do
    row
    |> Map.drop([
      :unpushed,
      :dirty,
      :ahead,
      :behind,
      :untracked,
      :branch_commits,
      :missing,
      :at_risk,
      :reasons,
      :stats_hidden,
      :last_activity
    ])
    |> Map.update(:members, [], fn members -> Enum.map(members, &static_checkout/1) end)
  end

  defp project_workspaces(config, project) do
    Workspaces.list(config)
    |> Enum.filter(fn workspace ->
      workspace.name == project.name or String.starts_with?(workspace.name, project.name <> "@")
    end)
  end
end

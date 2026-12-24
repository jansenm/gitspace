defmodule Gitspace.CLI.Inventory do
  @moduledoc """
  CLI adapter and renderer for inbox, `ls`, `status` and `show`.

  The read-model queries live in `Gitspace.Inventory`; this module parses
  options, resolves targets, emits progress and formats/emits the results.
  Other CLI modules that need the adapter alias it explicitly as
  `CoreInventory` to distinguish it from the domain module.
  """

  alias Gitspace.{Error, Inventory, Targets}
  alias Gitspace.CLI.{Helpers, Output, Progress, Render}
  alias Gitspace.CLI.Render.Common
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
       ), &Render.Inventory.render_inbox(&1, Output.color_enabled?(global))}
    end
  end

  def ls(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, ls_strict()),
         :ok <- Helpers.no_extra_args(rest),
         :ok <- validate_ls_options(opts),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, opts} <- resolve_ls_filters(config, opts) do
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
      color = Output.color_enabled?(global)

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
    do_status(
      global,
      args,
      "gitspace status <target>",
      "use `gitspace` for the inbox",
      &Targets.resolve/2
    )
  end

  def workspace_status(global, args) do
    resolver = fn config, target ->
      with {:ok, workspace} <- Targets.resolve_workspace(config, target) do
        {:ok, {:workspace, workspace}}
      end
    end

    do_status(global, args, "gitspace workspace status <workspace>", nil, resolver)
  end

  defp do_status(global, args, usage, hint, resolver) do
    with {:ok, opts, rest} <- Helpers.parse(args, status_strict(), l: :long, v: :diff),
         :ok <- validate_status_options(opts),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      progress = if opts[:refresh], do: Progress.callback(global, "refreshing"), else: nil
      color = Output.color_enabled?(global)

      case rest do
        [target] ->
          status_target(config, target, opts, progress, color, resolver)

        _ ->
          {:error, Error.new(:usage, "usage: #{usage}", hint: hint)}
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
    with {:ok, opts, rest} <-
           Helpers.parse(args, [refresh: :boolean, verbose: :boolean] ++ Helpers.global_strict()),
         {:ok, target} <- one_arg(rest, "gitspace show <target>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, resolved} <- Targets.resolve(config, target) do
      refresh = opts[:refresh]
      progress = if refresh, do: Progress.callback(global, "refreshing"), else: nil
      level = Helpers.verbosity_level(global, opts)

      case resolved do
        {:workspace, workspace} ->
          case Inventory.show_workspace(config, workspace.name,
                 refresh: refresh,
                 progress: progress
               ) do
            {:ok, row} ->
              {:ok, %{workspace: static_workspace(row)},
               &Render.Inventory.render_show_workspace(&1, level)}

            {:error, error} ->
              {:error, error}
          end

        {:member, _workspace, member} ->
          checkout =
            config
            |> Inventory.show_checkout(member.checkout, refresh: refresh)
            |> static_checkout()

          {:ok, %{checkout: checkout}, &Render.Inventory.render_show_checkout(&1, level)}

        {:checkout, checkout} ->
          checkout =
            config
            |> Inventory.show_checkout(checkout, refresh: refresh)
            |> static_checkout()

          {:ok, %{checkout: checkout}, &Render.Inventory.render_show_checkout(&1, level)}

        {:project, project} ->
          {:ok, Inventory.show_project(config, project, refresh: refresh, progress: progress),
           &Render.Inventory.render_show_project(&1, level)}

        {:repo, repo} ->
          checkouts =
            Inventory.ls(config, repo: repo.slug, refresh: refresh, progress: progress)
            |> Enum.map(&static_checkout/1)

          {:ok,
           %{
             repo: Common.repo_view(repo),
             checkouts: checkouts
           }, &Render.Inventory.render_show_repo(&1, level)}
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

  defp status_target(config, target, opts, progress, color, resolver) do
    with {:ok, resolved} <- resolver.(config, target) do
      resolved_status(config, resolved, opts, progress, color)
    end
  end

  defp resolved_status(config, resolved, opts, progress, color) do
    case resolved do
      {:workspace, workspace} ->
        case Inventory.workspace_status(config, workspace.name,
               refresh: opts[:refresh],
               progress: progress
             ) do
          {:ok, row} ->
            row = with_member_details(row, opts)

            {:ok, %{workspace: row, refreshed: !!opts[:refresh]},
             &Render.Inventory.render_workspace_status(&1, color)}

          {:error, error} ->
            {:error, error}
        end

      {:member, _workspace, member} ->
        row = Inventory.checkout_status(config, member.checkout, refresh: opts[:refresh])
        {:ok, checkout_data(row, opts), &Render.Inventory.render_checkout_status(&1, color)}

      {:checkout, checkout} ->
        row = Inventory.checkout_status(config, checkout, refresh: opts[:refresh])
        {:ok, checkout_data(row, opts), &Render.Inventory.render_checkout_status(&1, color)}

      {:project, project} ->
        checkouts =
          Inventory.ls(config,
            project: project.name,
            refresh: opts[:refresh],
            progress: progress
          )
          |> with_checkout_details(opts)

        {:ok, %{project: project, checkouts: checkouts},
         &Render.Inventory.render_project_status(&1, color)}

      {:repo, repo} ->
        checkouts =
          Inventory.ls(config,
            repo: repo.slug,
            refresh: opts[:refresh],
            progress: progress
          )
          |> with_checkout_details(opts)

        {:ok, %{repo: repo.slug, checkouts: checkouts},
         &Render.Inventory.render_repo_status(&1, color)}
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

  defp resolve_ls_filters(config, opts) do
    with {:ok, opts} <- resolve_workspace_filter(config, opts),
         {:ok, opts} <- resolve_project_filter(config, opts) do
      {:ok, opts}
    end
  end

  defp resolve_workspace_filter(config, opts) do
    case opts[:workspace] do
      nil ->
        {:ok, opts}

      target ->
        case Targets.resolve_workspace(config, target) do
          {:ok, workspace} -> {:ok, Keyword.put(opts, :workspace, workspace.name)}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp resolve_project_filter(config, opts) do
    case opts[:project] do
      nil ->
        {:ok, opts}

      target ->
        case Targets.resolve_project(config, target) do
          {:ok, project} -> {:ok, Keyword.put(opts, :project, project.name)}
          {:error, error} -> {:error, error}
        end
    end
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
end

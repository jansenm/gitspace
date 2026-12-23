defmodule Gitspace.Inventory do
  @moduledoc "Read models for the inbox, `ls`, `status` and `show`."

  import Ecto.Query

  alias Gitspace.{Checkouts, Config, Error, Projects, Repo, Workspaces}
  alias Gitspace.Git.Operation
  alias Gitspace.Index.{Checkout, WorkspaceMember}

  @spec inbox(Config.t(), keyword()) :: map()
  def inbox(%Config{} = config, opts \\ []) do
    workspaces = Workspaces.list(config)

    all_workspace_checkouts =
      workspaces
      |> Enum.flat_map(& &1.members)
      |> Enum.map(& &1.checkout)

    external = Checkouts.list(config, source: "external", unassigned: true)
    orphans = Checkouts.list(config, source: "managed", unassigned: true)

    all = all_workspace_checkouts ++ external ++ orphans

    snoozed_ids =
      for workspace <- workspaces, Workspaces.snoozed?(workspace) do
        workspace.members |> Enum.map(& &1.checkout_id)
      end
      |> List.flatten()
      |> MapSet.new()

    refresh_targets =
      if opts[:include_snoozed] do
        all
      else
        Enum.reject(all, &MapSet.member?(snoozed_ids, &1.id))
      end

    refreshed =
      if opts[:refresh] do
        refresh_all(config, refresh_targets, opts[:progress])
      else
        refresh_unknown(config, refresh_targets, opts[:progress])
      end

    refresh =
      if opts[:refresh] do
        %{
          mode: "all",
          limit: config.initial_refresh_limit,
          unknown: length(refresh_targets),
          refreshed: length(refresh_targets),
          pending: 0
        }
      else
        unique = Enum.uniq_by(refresh_targets, & &1.id)
        unknown = Enum.count(unique, &unknown_checkout?/1)

        attempted =
          unique
          |> Enum.take(config.initial_refresh_limit)
          |> Enum.count(&unknown_checkout?/1)

        %{
          mode: "limited",
          limit: config.initial_refresh_limit,
          unknown: unknown,
          refreshed: attempted,
          pending: max(unknown - attempted, 0)
        }
      end

    workspace_rows = Enum.map(workspaces, &workspace_row(config, &1, refreshed))
    external_rows = Enum.map(external, &checkout_row(config, &1, nil, refreshed))
    orphan_rows = Enum.map(orphans, &checkout_row(config, &1, nil, refreshed))

    {snoozed_rows, active_workspace_rows} =
      Enum.split_with(workspace_rows, & &1.snoozed)

    needs =
      (active_workspace_rows ++ external_rows ++ orphan_rows)
      |> Enum.filter(&at_risk?/1)
      |> sort_needs()

    working =
      (active_workspace_rows ++ orphan_rows)
      |> Enum.reject(&at_risk?/1)
      |> Enum.sort_by(&activity_sort_key/1, :desc)
      |> Enum.take(6)

    %{
      counts: %{
        repositories: Repo.aggregate(Gitspace.Index.Repository, :count),
        checkouts: Repo.aggregate(Checkout, :count),
        workspaces: length(workspaces),
        needs: length(needs),
        snoozed: length(snoozed_rows)
      },
      needs: needs,
      working: working,
      snoozed: snoozed_rows,
      include_snoozed: !!opts[:include_snoozed],
      refresh: refresh,
      running: []
    }
  end

  @spec workspace_row(Config.t(), map(), map()) :: map()
  def workspace_row(%Config{} = config, workspace, refreshed \\ %{}) do
    members =
      Enum.map(workspace.members, fn member ->
        checkout = Map.get(refreshed, member.checkout_id, member.checkout)
        member_row(config, workspace, member, checkout)
      end)

    reasons =
      members
      |> Enum.flat_map(& &1.risk.reasons)
      |> Enum.uniq()
      |> maybe_add_workspace_missing(workspace)

    {project, topic} = Workspaces.parts(workspace)
    snoozed = Workspaces.snoozed?(workspace)

    %{
      kind: :workspace,
      name: workspace.name,
      project: project,
      topic: topic,
      description: workspace.description,
      labels: Enum.map(workspace.labels, & &1.label),
      members: members,
      owned: Enum.count(members, &(&1.ownership == "owned")),
      borrowed: Enum.count(members, &(&1.ownership == "borrowed")),
      unpushed: members |> Enum.map(&(&1.unpushed || 0)) |> Enum.sum(),
      dirty: members |> Enum.map(&(&1.dirty || 0)) |> Enum.sum(),
      ahead: members |> Enum.map(&(&1.ahead || 0)) |> Enum.sum(),
      behind: members |> Enum.map(&(&1.behind || 0)) |> Enum.sum(),
      untracked: members |> Enum.map(&(&1.untracked || 0)) |> Enum.sum(),
      branch_commits: members |> Enum.map(&(&1.branch_commits || 0)) |> Enum.sum(),
      missing: Enum.count(members, &(&1.state in ["missing", "broken"])),
      at_risk: reasons != [],
      reasons: reasons,
      snoozed: snoozed,
      snoozed_until: workspace.snoozed_until,
      snooze_reason: workspace.snooze_reason,
      stats_hidden: snoozed and Enum.all?(members, & &1.stats_hidden),
      last_activity:
        members
        |> Enum.map(& &1.last_seen_at)
        |> Enum.reject(&is_nil/1)
        |> Enum.max_by(&DateTime.to_unix/1, fn -> nil end)
    }
  end

  # A workspace directory can vanish without gitspace (rm -rf); warn in the
  # inbox even while the cached checkout status still looks healthy.
  defp maybe_add_workspace_missing(reasons, workspace) do
    case Map.get(workspace, :marker_path) do
      marker when is_binary(marker) and marker != "" ->
        if File.dir?(Path.dirname(marker)) do
          reasons
        else
          Enum.uniq(reasons ++ ["workspace directory missing"])
        end

      _ ->
        reasons
    end
  end

  @spec checkout_row(Config.t(), Checkout.t(), map() | nil, map()) :: map()
  def checkout_row(%Config{} = config, %Checkout{} = checkout, membership, refreshed \\ %{}) do
    checkout = Map.get(refreshed, checkout.id, checkout)

    repo =
      case checkout.repository do
        %Gitspace.Index.Repository{} = repo -> repo
        _ -> Repo.get!(Gitspace.Index.Repository, checkout.repository_id)
      end

    {project, topic} = membership_parts(membership)
    operation = Operation.read(checkout.path)
    stale = not Checkouts.fresh?(checkout, config.status_max_age)
    workspace = membership && Map.get(membership, :workspace)
    snoozed = workspace && Workspaces.snoozed?(workspace)
    stats_hidden = !!(snoozed && stale)

    risk =
      if stats_hidden do
        reasons = if operation, do: [Operation.describe(operation)], else: []
        %{at_risk: reasons != [], reasons: reasons, unknown: true}
      else
        operation_risk(Checkouts.risk(checkout), operation)
      end

    %{
      kind: :checkout,
      id: checkout.id,
      repo: repo.slug,
      workspace: membership && membership.workspace.name,
      project: project,
      topic: topic,
      member: membership && (Map.get(membership, :name) || repo.slug),
      ownership: membership && membership.ownership,
      path: checkout.path,
      branch: checkout.branch,
      head_sha: checkout.head_sha,
      detached: checkout.detached,
      state: checkout.state,
      source: checkout.source,
      kind_name: checkout.kind,
      hash: mirror_hash(repo.bare_path),
      mirror: repo.bare_path,
      remote_url: repo.remote_url,
      dirty: if(stats_hidden, do: nil, else: checkout.dirty),
      ahead: if(stats_hidden, do: nil, else: checkout.ahead),
      behind: if(stats_hidden, do: nil, else: checkout.behind),
      unpushed: if(stats_hidden, do: nil, else: checkout.unpushed),
      untracked: if(stats_hidden, do: nil, else: checkout.untracked),
      branch_commits: if(stats_hidden, do: nil, else: checkout.branch_commits),
      stale: stale,
      snoozed: !!snoozed,
      snoozed_until: workspace && workspace.snoozed_until,
      snooze_reason: workspace && workspace.snooze_reason,
      stats_hidden: stats_hidden,
      operation: operation,
      risk: risk,
      age: human_age(checkout.last_seen_at || checkout.updated_at),
      last_seen_at: checkout.last_seen_at,
      last_status_at: checkout.last_status_at
    }
  end

  @spec ls(Config.t(), keyword()) :: [map()]
  def ls(%Config{} = config, filters \\ []) do
    query_filters = Keyword.put(filters, :filter_snoozed, true)

    checkouts =
      Checkouts.list(config, query_filters)
      |> then(fn checkouts ->
        if filters[:refresh] do
          Checkouts.refresh_many(config, checkouts, on_progress: filters[:progress])
        else
          checkouts
        end
      end)

    memberships = memberships_by_checkout(Enum.map(checkouts, & &1.id))

    checkouts
    |> Enum.map(fn checkout ->
      checkout_row(config, checkout, Map.get(memberships, checkout.id))
    end)
    |> sort_rows()
  end

  @doc "Refreshes the given checkouts and returns them keyed by checkout id."
  @spec refresh_checkouts(Config.t(), [Checkout.t()], keyword()) :: %{String.t() => Checkout.t()}
  def refresh_checkouts(%Config{} = config, checkouts, opts \\ []) do
    checkouts =
      checkouts
      |> List.wrap()
      |> List.flatten()
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.id)

    config
    |> Checkouts.refresh_many(checkouts, on_progress: opts[:progress])
    |> Map.new(&{&1.id, &1})
  end

  @doc """
  Counts how many checkouts are affected per statistic.

  Unlike the workspace totals in `workspace_row/3`, these are counts of
  checkouts, not sums of their values: `dirty: 2` means two dirty checkouts.
  Rows are checkout structs or checkout rows from `ls/2`.
  """
  @spec affected_counts(Enumerable.t(), keyword()) :: %{
          dirty: non_neg_integer(),
          ahead: non_neg_integer(),
          behind: non_neg_integer(),
          untracked: non_neg_integer(),
          unpushed: non_neg_integer(),
          branch_commits: non_neg_integer(),
          stale: boolean()
        }
  def affected_counts(rows, opts \\ []) do
    rows = Enum.to_list(rows)
    max_age = Keyword.get(opts, :max_age)

    counts =
      for field <- [:dirty, :ahead, :behind, :untracked, :unpushed, :branch_commits],
          into: %{},
          do: {field, Enum.count(rows, &positive?(Map.get(&1, field)))}

    Map.put(counts, :stale, Enum.any?(rows, &stale?(&1, max_age)))
  end

  defp stale?(%{stale: stale}, _max_age) when is_boolean(stale), do: stale

  defp stale?(row, max_age) do
    Map.get(row, :state) in ["missing", "broken", "unavailable"] or
      not fresh?(row, max_age)
  end

  defp fresh?(%{last_status_at: nil}, _max_age), do: false

  defp fresh?(%{last_status_at: %DateTime{} = at}, max_age) when is_integer(max_age) do
    DateTime.diff(DateTime.utc_now(), at, :second) <= max_age
  end

  defp fresh?(_row, _max_age), do: false

  defp positive?(value) when is_integer(value), do: value > 0
  defp positive?(_value), do: false

  defp sort_rows(rows) do
    Enum.sort_by(rows, fn row ->
      {
        if(row.workspace, do: 0, else: 1),
        row.project || "",
        row.topic || "",
        row.member || row.repo || "",
        row.path || ""
      }
    end)
  end

  defp membership_parts(nil), do: {nil, nil}

  defp membership_parts(membership) do
    Workspaces.parts(membership.workspace)
  end

  @spec workspace_status(Config.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def workspace_status(config, name, opts \\ []) do
    with {:ok, workspace} <- Workspaces.get(config, name) do
      members = Enum.map(workspace.members, & &1.checkout)

      refreshed =
        if opts[:refresh] do
          refresh_all(config, members, opts[:progress])
        else
          refresh_unknown(config, members, opts[:progress])
        end

      {:ok, workspace_row(config, workspace, refreshed)}
    end
  end

  @spec checkout_status(Config.t(), Checkout.t(), keyword()) :: map()
  def checkout_status(config, checkout, opts \\ []) do
    checkout =
      if opts[:refresh] do
        case Checkouts.refresh(config, checkout) do
          {:ok, refreshed} -> refreshed
          {:error, _} -> checkout
        end
      else
        Map.get(refresh_unknown(config, [checkout], nil), checkout.id, checkout)
      end

    membership = Map.get(memberships_by_checkout(), checkout.id)
    checkout_row(config, checkout, membership)
  end

  @spec show_checkout(Config.t(), Checkout.t(), keyword()) :: map()
  def show_checkout(%Config{} = config, %Checkout{} = checkout, opts \\ []) do
    row = checkout_status(config, checkout, refresh: opts[:refresh])

    memberships =
      from(m in WorkspaceMember,
        join: w in assoc(m, :workspace),
        where: m.checkout_id == ^checkout.id and w.state == "active",
        select: %{workspace: w.name, name: m.name, ownership: m.ownership, role: m.role}
      )
      |> Repo.all()

    Map.merge(row, %{
      head: row.head_sha,
      created_by: checkout.created_by,
      inserted_at: checkout.inserted_at,
      updated_at: checkout.updated_at,
      workspaces: memberships
    })
  end

  @spec show_workspace(Config.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def show_workspace(config, name, opts \\ []) do
    with {:ok, workspace} <- Workspaces.get(config, name) do
      checkouts = Enum.map(workspace.members, & &1.checkout)

      refreshed =
        if opts[:refresh] do
          refresh_all(config, checkouts, opts[:progress])
        else
          refresh_unknown(config, checkouts, opts[:progress])
        end

      row = workspace_row(config, workspace, refreshed)

      {:ok,
       Map.merge(row, %{
         marker_path: workspace.marker_path,
         inserted_at: workspace.inserted_at,
         updated_at: workspace.updated_at
       })}
    end
  end

  @doc "Identity and definition view of a project, including members and workspaces."
  @spec show_project(Config.t(), Projects.t(), keyword()) :: map()
  def show_project(%Config{} = config, %Projects{} = project, opts \\ []) do
    workspaces = project_workspaces(config, project)

    if opts[:refresh] do
      checkouts =
        Enum.flat_map(workspaces, fn workspace ->
          workspace.members
          |> Enum.map(& &1.checkout)
          |> Enum.reject(&is_nil/1)
        end)

      refresh_checkouts(config, checkouts, progress: opts[:progress])
    end

    repos = Repo.all(Gitspace.Index.Repository) |> Map.new(&{&1.remote_key, &1})

    %{
      name: project.name,
      path: project.path,
      description: project.description,
      branch_template: project.branch_template,
      default_ref: project.default_ref,
      source: project.source,
      members: Enum.map(project.members, &project_ref(repos, &1)),
      config_repo: project_ref(repos, project.config_repo),
      workspaces:
        Enum.map(workspaces, fn workspace ->
          %{name: workspace.name, marker_path: workspace.marker_path}
        end)
    }
  end

  @doc "Resolved presentation entry for a project member repository key."
  @spec project_ref(map(), String.t() | nil) :: map() | nil
  def project_ref(_repos, nil), do: nil

  def project_ref(repos, key) do
    case Map.get(repos, key) do
      nil ->
        %{remote_key: key, slug: nil, remote_url: nil, missing: true}

      repo ->
        %{remote_key: key, slug: repo.slug, remote_url: repo.remote_url, missing: false}
    end
  end

  defp project_workspaces(config, project) do
    Workspaces.list(config)
    |> Enum.filter(fn workspace ->
      workspace.name == project.name or String.starts_with?(workspace.name, project.name <> "@")
    end)
  end

  @spec human_age(DateTime.t() | nil) :: String.t()
  def human_age(nil), do: "?"

  def human_age(%DateTime{} = at) do
    seconds = max(DateTime.diff(DateTime.utc_now(), at, :second), 0)

    cond do
      seconds < 60 -> "#{seconds}s"
      seconds < 3_600 -> "#{div(seconds, 60)}m"
      seconds < 86_400 -> "#{div(seconds, 3_600)}h"
      seconds < 2_592_000 -> "#{div(seconds, 86_400)}d"
      true -> "#{div(seconds, 2_592_000)}M"
    end
  end

  defp operation_risk(risk, nil), do: risk

  defp operation_risk(risk, operation) do
    reason = Operation.describe(operation)
    %{risk | at_risk: true, reasons: Enum.uniq(risk.reasons ++ [reason])}
  end

  defp mirror_hash(nil), do: nil
  defp mirror_hash(path), do: Path.basename(path, ".git")

  defp member_row(config, workspace, member, checkout) do
    base = checkout_row(config, checkout, %{workspace: workspace, ownership: member.ownership})
    name = member.name || base.repo

    Map.merge(base, %{
      handle: "#{workspace.name}:#{name}",
      name: name,
      ownership: member.ownership,
      role: member.role,
      workspace: workspace.name
    })
  end

  defp refresh_unknown(config, checkouts, progress) do
    checkouts =
      checkouts
      |> List.wrap()
      |> List.flatten()
      |> Enum.uniq_by(& &1.id)
      |> Enum.take(config.initial_refresh_limit)

    to_refresh = Enum.filter(checkouts, &unknown_checkout?/1)

    refreshed = refresh_all(config, to_refresh, progress)

    Map.new(checkouts, fn checkout ->
      {checkout.id, Map.get(refreshed, checkout.id, checkout)}
    end)
  end

  defp unknown_checkout?(checkout) do
    is_nil(checkout.last_status_at) and File.dir?(checkout.path)
  end

  defp refresh_all(config, checkouts, progress) do
    refresh_checkouts(config, checkouts, progress: progress)
  end

  defp memberships_by_checkout(checkout_ids \\ nil) do
    if checkout_ids == [] do
      %{}
    else
      query =
        from(m in WorkspaceMember,
          join: w in assoc(m, :workspace),
          where: w.state == "active",
          preload: [:workspace]
        )

      query =
        if is_list(checkout_ids) do
          from(m in query, where: m.checkout_id in ^checkout_ids)
        else
          query
        end

      query
      |> Repo.all()
      |> Enum.group_by(& &1.checkout_id)
      |> Map.new(fn {checkout_id, [member | _]} -> {checkout_id, member} end)
    end
  end

  # Workspace rows carry the flag directly; checkout rows nest it under `risk`.
  defp at_risk?(%{at_risk: at_risk}), do: at_risk
  defp at_risk?(%{risk: %{at_risk: at_risk}}), do: at_risk
  defp at_risk?(_row), do: false

  defp sort_needs(rows) do
    Enum.sort_by(rows, fn row ->
      {if((row[:missing] || 0) > 0, do: 0, else: 1), -(row[:unpushed] || 0),
       row[:name] || row[:path]}
    end)
  end

  defp activity_sort_key(row) do
    row[:last_activity] || row[:last_seen_at] || ~U[1970-01-01 00:00:00Z]
  end
end

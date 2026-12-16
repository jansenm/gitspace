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
  alias Gitspace.CLI.{Helpers, Output, Progress}
  alias Gitspace.Git.{Changes, Operation}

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
       ), &render_inbox/1}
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

      verbose = !!global.verbose
      color = !global.no_color and Output.stdout_tty?()

      if opts[:summary] do
        {:ok, %{workspaces: summarize_workspaces(rows), verbose: verbose},
         &render_ls_summary(&1, color)}
      else
        {:ok, %{checkouts: rows, verbose: verbose, paths: !!opts[:paths]}, &render_ls(&1, color)}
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
            {:ok, row} -> {:ok, %{workspace: static_workspace(row)}, &render_show_workspace/1}
            {:error, error} -> {:error, error}
          end

        {:member, _workspace, member} ->
          checkout =
            config
            |> Inventory.show_checkout(member.checkout, refresh: refresh)
            |> static_checkout()

          {:ok, %{checkout: checkout}, &render_show_checkout/1}

        {:checkout, checkout} ->
          checkout =
            config
            |> Inventory.show_checkout(checkout, refresh: refresh)
            |> static_checkout()

          {:ok, %{checkout: checkout}, &render_show_checkout/1}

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
           }, &render_show_project/1}

        {:repo, repo} ->
          checkouts =
            Inventory.ls(config, repo: repo.slug, refresh: refresh, progress: progress)
            |> Enum.map(&static_checkout/1)

          {:ok,
           %{
             repo: repo_map(repo),
             checkouts: checkouts
           }, &render_show_repo/1}
      end
    end
  end

  def path(_global, args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- one_arg(rest, "gitspace path <target>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, result} <- Targets.path_for(config, target) do
      {:ok, result, &render_path/1}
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
            {:ok, %{workspace: row, refreshed: !!opts[:refresh]}, &render_workspace_status/1}

          {:error, error} ->
            {:error, error}
        end

      {:member, _workspace, member} ->
        row = Inventory.checkout_status(config, member.checkout, refresh: opts[:refresh])
        {:ok, checkout_data(row, opts), &render_checkout_status/1}

      {:checkout, checkout} ->
        row = Inventory.checkout_status(config, checkout, refresh: opts[:refresh])
        {:ok, checkout_data(row, opts), &render_checkout_status/1}

      {:project, project} ->
        checkouts =
          Inventory.ls(config,
            project: project.name,
            refresh: opts[:refresh],
            progress: progress
          )
          |> with_checkout_details(opts)

        {:ok, %{project: project, checkouts: checkouts}, &render_project_status/1}

      {:repo, repo} ->
        checkouts =
          Inventory.ls(config,
            repo: repo.slug,
            refresh: opts[:refresh],
            progress: progress
          )
          |> with_checkout_details(opts)

        {:ok, %{repo: repo.slug, checkouts: checkouts}, &render_repo_status/1}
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

  defp render_inbox(data) do
    counts = data.counts

    snoozed = Map.get(counts, :snoozed, 0)
    snoozed_text = if snoozed > 0, do: " · #{snoozed} snoozed", else: ""

    IO.puts(
      "#{counts.repositories} repos · #{counts.checkouts} checkouts · " <>
        "#{counts.workspaces} workspaces · #{counts.needs} need a decision#{snoozed_text}"
    )

    if refresh = Map.get(data, :refresh) do
      if Map.get(refresh, :pending, 0) > 0 do
        IO.puts(
          "refresh: refreshed #{refresh.refreshed} of #{refresh.unknown} unknown checkouts " <>
            "(limit #{refresh.limit}); run `gitspace ls --refresh` for all"
        )
      end
    end

    IO.puts("")
    IO.puts("NEEDS YOU")
    if data.needs == [], do: IO.puts("  (nothing)")

    Enum.each(data.needs, fn row ->
      case row.kind do
        :workspace ->
          IO.puts(
            "  ! #{row.name}  #{row.owned} owned · #{row.borrowed} borrowed  " <>
              "#{Enum.join(row.reasons, ", ")}  #{Inventory.human_age(row.last_activity)}"
          )

          if row.description, do: IO.puts("      #{row.description}")

        :checkout ->
          IO.puts(
            "  ! #{row.repo}  #{row.path}  #{Enum.join(row.risk.reasons, ", ")}  #{row.age}"
          )
      end
    end)

    IO.puts("")
    IO.puts("WORKING")

    if data.working == [] do
      IO.puts("  (nothing)")
    else
      Enum.each(data.working, fn row ->
        case row.kind do
          :workspace ->
            IO.puts(
              "  #{row.name}  #{row.owned} owned · #{row.borrowed} borrowed  " <>
                "#{Inventory.human_age(row.last_activity)}"
            )

          :checkout ->
            IO.puts("  #{row.repo}  #{row.branch || "(detached)"}  #{row.path}  #{row.age}")
        end
      end)
    end

    if Map.get(data, :include_snoozed, false) and data[:snoozed] not in [nil, []] do
      IO.puts("")
      IO.puts("SNOOZED")

      Enum.each(data.snoozed, fn row ->
        reason = if row.snooze_reason, do: " (#{row.snooze_reason})", else: ""
        IO.puts("  #{row.name}  until #{DateTime.to_iso8601(row.snoozed_until)}#{reason}")
      end)
    end

    IO.puts("")
    IO.puts("next: gitspace ls · gitspace doctor")
  end

  defp validate_ls_options(opts) do
    if !!opts[:paths] and !!opts[:summary] do
      {:error, Error.new(:usage, "--paths and --summary are mutually exclusive")}
    else
      :ok
    end
  end

  defp summarize_workspaces(rows) do
    rows
    |> Enum.filter(& &1.workspace)
    |> Enum.group_by(& &1.workspace)
    |> Enum.map(fn {workspace, members} ->
      first = hd(members)

      %{
        workspace: workspace,
        project: first.project,
        topic: first.topic,
        members: length(members),
        dirty: sum_field(members, :dirty),
        ahead: sum_field(members, :ahead),
        behind: sum_field(members, :behind),
        unpushed: sum_field(members, :unpushed),
        untracked: sum_field(members, :untracked),
        branch_commits: sum_field(members, :branch_commits),
        snoozed: Enum.any?(members, & &1.snoozed),
        stats_hidden: Enum.any?(members, & &1.stats_hidden),
        stale: Enum.any?(members, & &1.stale)
      }
    end)
    |> Enum.sort_by(&{&1.project || "", &1.topic || "", &1.workspace})
  end

  defp sum_field(rows, field), do: rows |> Enum.map(&(Map.get(&1, field) || 0)) |> Enum.sum()

  defp render_ls(%{paths: true, checkouts: rows}, _color) do
    Enum.each(rows, &IO.puts(&1.path))
  end

  defp render_ls(%{checkouts: rows} = data, color) do
    verbose = Map.get(data, :verbose, false)

    headers =
      [
        "PROJECT",
        "TOPIC",
        "MEMBER",
        "BRANCH",
        "DIRTY",
        "AHEAD",
        "BEHIND",
        "UNPUSHED",
        "UNMERGED",
        "SNOOZED",
        "AGE"
      ] ++ if(verbose, do: ["HASH", "MIRROR"], else: [])

    table_rows =
      Enum.map(rows, fn row ->
        base = [
          row.project || "-",
          row.topic || "-",
          row.member || row.repo,
          ref_label(row),
          brief_stat(row, :dirty, color),
          brief_stat(row, :ahead, color),
          brief_stat(row, :behind, color),
          brief_stat(row, :unpushed, color),
          brief_stat(row, :branch_commits, color),
          snooze_label(row),
          row.age
        ]

        if verbose do
          base ++ [short_hash(row.hash), row.mirror || "-"]
        else
          base
        end
      end)

    Output.table(headers, table_rows)
  end

  defp render_ls_summary(%{workspaces: rows}, color) do
    Output.table(
      ["WORKSPACE", "MEMBERS", "DIRTY", "AHEAD", "BEHIND", "UNPUSHED", "UNMERGED", "SNOOZED"],
      Enum.map(rows, fn row ->
        [
          row.workspace,
          row.members,
          brief_stat(row, :dirty, color),
          brief_stat(row, :ahead, color),
          brief_stat(row, :behind, color),
          brief_stat(row, :unpushed, color),
          brief_stat(row, :branch_commits, color),
          if(row.snoozed, do: "yes", else: "-")
        ]
      end)
    )
  end

  defp short_hash(nil), do: "-"
  defp short_hash(hash), do: String.slice(hash, 0, 12)

  defp render_workspace_status(%{workspace: workspace}) do
    labels = if workspace.labels == [], do: "-", else: Enum.join(workspace.labels, ", ")

    IO.puts(
      "#{workspace.name} · #{workspace.description || "(no description)"} · " <>
        "#{length(workspace.members)} members (#{workspace.owned} owned, #{workspace.borrowed} borrowed)"
    )

    IO.puts("labels: #{labels}")

    if workspace.snoozed do
      reason = if workspace.snooze_reason, do: " (#{workspace.snooze_reason})", else: ""
      IO.puts("snoozed: until #{DateTime.to_iso8601(workspace.snoozed_until)}#{reason}")
    end

    IO.puts(
      "totals: dirty #{total(workspace.dirty)} · ahead #{total(workspace.ahead)} · " <>
        "behind #{total(workspace.behind)} · unpushed #{total(workspace.unpushed)} · " <>
        "unmerged #{total(workspace.branch_commits)}"
    )

    IO.puts("")

    Output.table(
      [
        "MEMBER",
        "OWN",
        "REF",
        "DIRTY",
        "AHEAD",
        "BEHIND",
        "UNPUSHED",
        "UNMERGED",
        "SNOOZED",
        "STATE"
      ],
      Enum.map(workspace.members, fn member ->
        [
          member.handle,
          member.ownership,
          ref_label(member),
          brief_stat(member, :dirty, false),
          brief_stat(member, :ahead, false),
          brief_stat(member, :behind, false),
          brief_stat(member, :unpushed, false),
          brief_stat(member, :branch_commits, false),
          snooze_label(member),
          member.state
        ]
      end)
    )

    if workspace.reasons == [] do
      IO.puts("")
      IO.puts("clean")
    else
      IO.puts("")
      IO.puts("! #{Enum.join(workspace.reasons, ", ")}")
    end

    render_checkout_details(workspace.members)
  end

  defp render_checkout_details(rows) do
    rows
    |> Enum.filter(&interesting_detail?/1)
    |> Enum.each(fn row ->
      IO.puts("")
      IO.puts(checkout_label(row))
      IO.puts("  path:      #{row.path}")
      render_changes(Map.get(row, :changes), Map.get(row, :changes_error))
      render_diff(Map.get(row, :diff), Map.get(row, :diff_error))
    end)
  end

  defp interesting_detail?(row) do
    changes = Map.get(row, :changes)
    error = Map.get(row, :changes_error) || Map.get(row, :diff_error)
    diff = Map.get(row, :diff)

    is_binary(error) or (is_list(changes) and changes != []) or
      (is_map(diff) and (diff.unstaged != "" or diff.staged != ""))
  end

  defp checkout_label(row) do
    cond do
      is_binary(row[:handle]) -> row.handle
      is_binary(row[:workspace]) -> "#{row.workspace}:#{row[:member] || row[:repo]}"
      true -> row[:repo] || row[:path]
    end
  end

  defp render_checkout_status(%{checkout: checkout} = data) do
    IO.puts("#{checkout.repo} · #{checkout.path}")
    IO.puts("  project:   #{checkout.project || "-"}")
    IO.puts("  workspace: #{checkout.workspace || "-"}")
    IO.puts("  repo:      #{checkout.repo}")
    IO.puts("  branch:    #{ref_label(checkout)}")
    IO.puts("  head:      #{short_sha(checkout.head_sha)}")

    if checkout.snoozed do
      reason = if checkout.snooze_reason, do: " (#{checkout.snooze_reason})", else: ""
      IO.puts("  snoozed:   until #{DateTime.to_iso8601(checkout.snoozed_until)}#{reason}")
    end

    IO.puts("  state:     #{checkout.state}#{if checkout.stale, do: " (status stale)", else: ""}")
    IO.puts("  source:    #{checkout.source} (#{checkout.kind_name})")
    IO.puts("  dirty:     #{stat(checkout, :dirty)}")
    IO.puts("  ahead:     #{stat(checkout, :ahead)}")
    IO.puts("  behind:    #{stat(checkout, :behind)}")
    IO.puts("  unpushed:  #{stat(checkout, :unpushed)}")
    IO.puts("  unmerged:  #{stat(checkout, :branch_commits)}")
    IO.puts("  age:       #{checkout.age}")

    if checkout.operation do
      IO.puts("  operation: #{Operation.describe(checkout.operation)}")
    end

    if checkout.risk.reasons != [] do
      IO.puts("  risk:      #{Enum.join(checkout.risk.reasons, ", ")}")
    end

    render_changes(Map.get(data, :changes), Map.get(data, :changes_error))
    render_diff(Map.get(data, :diff), Map.get(data, :diff_error))
  end

  defp render_changes(nil, nil), do: :ok

  defp render_changes(_changes, error) when is_binary(error),
    do: IO.puts("  files:     ! #{error}")

  defp render_changes([], _error), do: IO.puts("  files:     (clean)")

  defp render_changes(entries, _error) do
    IO.puts("  files:")

    Enum.each(entries, fn entry ->
      origin = if entry.orig_path, do: " (from #{entry.orig_path})", else: ""
      IO.puts("    #{entry.status}  #{entry.path}#{origin}")
    end)
  end

  defp render_diff(nil, nil), do: :ok
  defp render_diff(_diff, error) when is_binary(error), do: IO.puts("  diff:      ! #{error}")

  defp render_diff(diff, _error) do
    if diff.unstaged == "" and diff.staged == "" do
      IO.puts("  diff:      (clean)")
    else
      render_patch("unstaged", diff.unstaged)
      render_patch("staged", diff.staged)

      if diff.truncated do
        IO.puts("  (diff truncated; use --diff-lines)")
      end
    end
  end

  defp render_patch(_label, ""), do: :ok

  defp render_patch(label, patch) do
    IO.puts("  diff (#{label}):")

    patch
    |> String.trim_trailing()
    |> String.split("\n")
    |> Enum.each(&IO.puts("    " <> &1))
  end

  defp render_repo_status(%{repo: repo, checkouts: rows}) do
    IO.puts("repository #{repo}")
    render_ls(%{checkouts: rows, verbose: false}, false)
    render_checkout_details(rows)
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

  defp render_show_workspace(%{workspace: workspace}) do
    labels = if workspace.labels == [], do: "-", else: Enum.join(workspace.labels, ", ")
    IO.puts("#{workspace.name}")
    IO.puts("  project:   #{workspace.project || "-"}")
    IO.puts("  topic:     #{workspace.topic || "-"}")
    IO.puts("  path:      #{workspace.marker_path |> Path.dirname()}")
    IO.puts("  labels:    #{labels}")
    IO.puts("  describe:  #{workspace.description || "-"}")

    if workspace.snoozed do
      reason = if workspace.snooze_reason, do: " (#{workspace.snooze_reason})", else: ""
      IO.puts("  snoozed:   until #{DateTime.to_iso8601(workspace.snoozed_until)}#{reason}")
    end

    IO.puts("  marker:    #{workspace.marker_path}")
    IO.puts("")

    Output.table(
      ["MEMBER", "OWN", "REPO", "BRANCH", "PATH"],
      Enum.map(workspace.members, fn member ->
        [member.name, member.ownership, member.repo, ref_label(member), member.path]
      end)
    )
  end

  defp render_show_checkout(%{checkout: checkout}) do
    IO.puts("#{checkout.repo} · #{checkout.path}")
    IO.puts("  project:   #{checkout.project || "-"}")
    IO.puts("  workspace: #{checkout.workspace || "-"}")
    IO.puts("  repo:      #{checkout.repo}")
    IO.puts("  branch:    #{checkout.branch || "(detached)"}")
    IO.puts("  head:      #{short_sha(checkout.head)}")
    IO.puts("  source:    #{checkout.source} (#{checkout.kind_name})")

    if checkout.snoozed do
      reason = if checkout.snooze_reason, do: " (#{checkout.snooze_reason})", else: ""
      IO.puts("  snoozed:   until #{DateTime.to_iso8601(checkout.snoozed_until)}#{reason}")
    end

    if checkout.created_by do
      IO.puts("  created:   #{checkout.created_by}")
    end

    if checkout.workspaces != [] do
      IO.puts(
        "  workspaces: " <>
          Enum.map_join(checkout.workspaces, ", ", fn m -> "#{m.workspace} (#{m.ownership})" end)
      )
    end
  end

  defp project_workspaces(config, project) do
    Workspaces.list(config)
    |> Enum.filter(fn workspace ->
      workspace.name == project.name or String.starts_with?(workspace.name, project.name <> "@")
    end)
  end

  defp render_show_project(%{project: project, members: members, workspaces: workspaces}) do
    IO.puts("#{project.name}")
    IO.puts("  path:     #{project.path}")
    IO.puts("  source:   #{project.source}")
    IO.puts("  members:  #{Enum.join(members, ", ")}")

    if project.branch_template do
      IO.puts("  branch:   #{project.branch_template}")
    end

    if project.default_ref do
      IO.puts("  default:  #{project.default_ref}")
    end

    if project.description do
      IO.puts("  describe: #{project.description}")
    end

    if workspaces != [] do
      IO.puts("")
      IO.puts("workspaces:")

      Enum.each(workspaces, fn workspace ->
        IO.puts("  #{workspace.name}  #{workspace.marker_path}")
      end)
    end
  end

  defp render_project_status(%{project: project, checkouts: rows}) do
    IO.puts("project #{project.name}")
    IO.puts("  path: #{project.path}")
    IO.puts("")
    render_ls(%{checkouts: rows, verbose: false}, false)
    render_checkout_details(rows)
  end

  defp render_show_repo(%{repo: repo, checkouts: rows}) do
    remote = if repo.origin_kind == "local", do: "LOCAL (no upstream)", else: repo.remote_url
    IO.puts("#{repo.slug} · #{remote}")
    IO.puts("  identity:  #{repo.remote_key || "-"}")
    IO.puts("  alias:     #{repo.slug} (#{repo.alias_source})")
    IO.puts("  mirror:    #{repo.bare_path || "(external)"}")
    IO.puts("  default:   #{repo.default_branch || "?"}")
    IO.puts("")

    Output.table(
      ["PATH", "BRANCH", "WORKSPACE", "OWN"],
      Enum.map(rows, fn row ->
        [row.path, ref_label(row), row.workspace || "-", row.ownership || "-"]
      end)
    )
  end

  defp render_path(data) do
    IO.puts(data.path)
  end

  defp short_sha(nil), do: "-"
  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 7)

  defp ref_label(%{branch: branch}) when is_binary(branch), do: branch
  defp ref_label(%{head_sha: sha}) when is_binary(sha), do: "(detached #{short_sha(sha)})"
  defp ref_label(_row), do: "(detached)"

  defp stat(row, field) do
    number(Map.get(row, field), Map.get(row, :stale, false), Map.get(row, :stats_hidden, false))
  end

  defp brief_stat(row, field, enabled) do
    case stat(row, field) do
      value when value in [0, "0"] ->
        Output.stat_cell(0, :muted, enabled)

      value when value in ["-", "?"] ->
        value

      value ->
        tone =
          if field in [:dirty, :untracked, :unpushed, :branch_commits],
            do: :danger,
            else: :warning

        Output.stat_cell(value, tone, enabled)
    end
  end

  defp total(value) when value in [nil, 0], do: "-"
  defp total(value), do: to_string(value)

  defp number(value, stale, true), do: if(stale, do: "-", else: number(value, stale))
  defp number(value, stale, _hidden), do: number(value, stale)

  defp snooze_label(%{snoozed: true, snoozed_until: until}), do: DateTime.to_iso8601(until)
  defp snooze_label(_row), do: "-"

  defp number(nil, _stale), do: "?"
  defp number(_value, true), do: "?"
  defp number(value, _stale), do: value
end

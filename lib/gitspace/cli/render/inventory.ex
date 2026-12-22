defmodule Gitspace.CLI.Render.Inventory do
  @moduledoc "Text renderers for inbox, ls, status, show and path output."

  alias Gitspace.Inventory
  alias Gitspace.CLI.Output
  alias Gitspace.CLI.Render.Common
  alias Gitspace.Git.Operation

  def stat(row, field) do
    number(Map.get(row, field), Map.get(row, :stale, false), Map.get(row, :stats_hidden, false))
  end

  def render_inbox(data) do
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
        reason = Common.snooze_reason_suffix(row)
        IO.puts("  #{row.name}  until #{DateTime.to_iso8601(row.snoozed_until)}#{reason}")
      end)
    end

    IO.puts("")
    IO.puts("next: gitspace ls · gitspace doctor")
  end

  def render_ls(data, color, level \\ 0)

  def render_ls(%{paths: true, checkouts: rows}, _color, _level) do
    Enum.each(rows, &IO.puts(&1.path))
  end

  def render_ls(%{checkouts: rows}, color, level) do
    Output.render_list(level, rows,
      table: fn rows -> render_ls_table(rows, color) end,
      overview: &checkout_block(&1, 1),
      complete: &checkout_block(&1, 2)
    )
  end

  defp render_ls_table(rows, color) do
    headers = [
      "PROJECT",
      "TOPIC",
      "MEMBER",
      "DIRTY",
      "BEHIND",
      "UNPUSHED",
      "UNMERGED",
      "AGE"
    ]

    table_rows =
      Enum.map(rows, fn row ->
        [
          row.project || "-",
          row.topic || "-",
          row.member || row.repo,
          combined_dirty_stat(row, color),
          brief_stat(row, :behind, color),
          brief_stat(row, :unpushed, color),
          brief_stat(row, :branch_commits, color),
          row.age
        ]
      end)

    Output.table(headers, table_rows)
  end

  defp checkout_block(row, 1) do
    fields =
      [
        {"path", row.path},
        {"branch", ref_label(row)}
      ] ++
        Output.optional_field("changes", Common.changes_line(row, untracked: true)) ++
        Output.optional_field("age", Map.get(row, :age)) ++
        Output.optional_field("snoozed", Common.snooze_line(row)) ++
        Output.optional_field("operation", operation_line(row)) ++
        Output.optional_field("risk", risk_line(row)) ++
        Output.optional_field("stale", if(Map.get(row, :stale), do: "yes"))

    Output.block(checkout_label(row), fields)
  end

  defp checkout_block(row, 2) do
    fields = [
      {"id", Map.get(row, :id) || "-"},
      {"project", row.project || "-"},
      {"topic", row.topic || "-"},
      {"workspace", row.workspace || "-"},
      {"member", row.member || "-"},
      {"repo", row.repo || "-"},
      {"ownership", row.ownership || "-"},
      {"path", row.path},
      {"branch", ref_label(row)},
      {"head", row.head_sha || "-"},
      {"detached", if(Map.get(row, :detached), do: "yes", else: "no")},
      {"state", row.state || "-"},
      {"source", row.source || "-"},
      {"kind", row.kind_name || "-"},
      {"age", row.age || "-"},
      {"stale", if(Map.get(row, :stale), do: "yes", else: "no")},
      {"stats hidden", if(Map.get(row, :stats_hidden), do: "yes", else: "no")},
      {"dirty", Output.format_value(Map.get(row, :dirty))},
      {"untracked", Output.format_value(Map.get(row, :untracked))},
      {"ahead", Output.format_value(Map.get(row, :ahead))},
      {"behind", Output.format_value(Map.get(row, :behind))},
      {"unpushed", Output.format_value(Map.get(row, :unpushed))},
      {"unmerged", Output.format_value(Map.get(row, :branch_commits))},
      {"snoozed", Common.snooze_line(row) || "-"},
      {"operation", operation_line(row) || "-"},
      {"risk", risk_line(row) || "-"},
      {"remote", remote_line(row)},
      {"hash", row.hash || "-"},
      {"mirror", row.mirror || "-"},
      {"last seen", Output.format_value(Map.get(row, :last_seen_at))},
      {"last status", Output.format_value(Map.get(row, :last_status_at))}
    ]

    Output.block(checkout_label(row), fields)
  end

  defp operation_line(row) do
    case Map.get(row, :operation) do
      nil -> nil
      operation -> Operation.describe(operation)
    end
  end

  defp risk_line(row) do
    case Map.get(row, :risk) do
      %{reasons: [_ | _] = reasons} -> Enum.join(reasons, ", ")
      _ -> nil
    end
  end

  defp remote_line(row) do
    case Map.get(row, :remote_url) do
      url when is_binary(url) and url != "" -> url
      "" -> "(local)"
      _ -> "-"
    end
  end

  def render_ls_summary(%{workspaces: rows}, color, level \\ 0) do
    Output.render_list(level, rows,
      table: fn rows -> render_ls_summary_table(rows, color) end,
      overview: &summary_block(&1, 1),
      complete: &summary_block(&1, 2)
    )
  end

  defp render_ls_summary_table(rows, color) do
    Output.table(
      ["WORKSPACE", "MEMBERS", "DIRTY", "BEHIND", "UNPUSHED", "UNMERGED"],
      Enum.map(rows, fn row ->
        [
          row.workspace,
          row.members,
          brief_stat(row, :dirty, color),
          brief_stat(row, :behind, color),
          brief_stat(row, :unpushed, color),
          brief_stat(row, :branch_commits, color)
        ]
      end)
    )
  end

  defp summary_block(row, 1) do
    fields =
      [{"members", Common.members_line(row)}] ++
        Output.optional_field("changes", Common.changes_line(row)) ++
        Output.optional_field("snoozed", Common.snooze_line(row)) ++
        Output.optional_field("stale", if(Map.get(row, :stale), do: "yes"))

    Output.block(row.workspace, fields)
  end

  defp summary_block(row, 2) do
    fields = [
      {"workspace", row.workspace || "-"},
      {"project", row.project || "-"},
      {"topic", row.topic || "-"},
      {"members", Output.format_value(row.members)},
      {"owned", Output.format_value(row.owned)},
      {"borrowed", Output.format_value(row.borrowed)},
      {"stale", if(Map.get(row, :stale), do: "yes", else: "no")},
      {"stats hidden", if(Map.get(row, :stats_hidden), do: "yes", else: "no")},
      {"dirty", Output.format_value(row.dirty)},
      {"untracked", Output.format_value(row.untracked)},
      {"ahead", Output.format_value(row.ahead)},
      {"behind", Output.format_value(row.behind)},
      {"unpushed", Output.format_value(row.unpushed)},
      {"unmerged", Output.format_value(row.branch_commits)},
      {"snoozed", Common.snooze_line(row) || "-"}
    ]

    Output.block(row.workspace, fields)
  end

  def render_workspace_status(%{workspace: workspace}) do
    fields =
      [
        {"project", workspace.project || "-"},
        {"topic", workspace.topic || "-"},
        {"members", status_members_line(workspace)}
      ] ++
        Output.optional_field("description", workspace.description) ++
        Output.optional_field(
          "labels",
          Common.optional_labels(Map.get(workspace, :labels) || [])
        ) ++
        Output.optional_field("snoozed", Common.snooze_line(workspace)) ++
        [{"totals", status_totals_line(workspace)}]

    IO.puts(Output.block(workspace.name, fields))
    IO.puts("")
    render_status_checkout_table(workspace.members)
    IO.puts("")

    if workspace.reasons == [] do
      IO.puts("clean")
    else
      IO.puts("! #{Enum.join(workspace.reasons, ", ")}")
    end

    render_checkout_details(workspace.members)
  end

  def render_checkout_details(rows) do
    rows
    |> Enum.filter(&interesting_detail?/1)
    |> Enum.each(fn row ->
      IO.puts("")
      IO.puts(Output.block(checkout_label(row), [{"path", row.path || "-"}]))
      render_changes(Map.get(row, :changes), Map.get(row, :changes_error))
      render_diff(Map.get(row, :diff), Map.get(row, :diff_error))
    end)
  end

  defp status_members_line(workspace) do
    "#{length(workspace.members)} (#{workspace.owned} owned, #{workspace.borrowed} borrowed)"
  end

  defp status_totals_line(workspace) do
    "dirty #{total(workspace.dirty)} · ahead #{total(workspace.ahead)} · " <>
      "behind #{total(workspace.behind)} · unpushed #{total(workspace.unpushed)} · " <>
      "unmerged #{total(workspace.branch_commits)}"
  end

  defp render_status_checkout_table(rows) do
    Output.table(
      [
        "CHECKOUT",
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
      Enum.map(rows, fn row ->
        [
          checkout_label(row),
          Map.get(row, :ownership) || "-",
          ref_label(row),
          combined_dirty_stat(row, false),
          brief_stat(row, :ahead, false),
          brief_stat(row, :behind, false),
          brief_stat(row, :unpushed, false),
          brief_stat(row, :branch_commits, false),
          snooze_label(row),
          Map.get(row, :state) || "-"
        ]
      end)
    )
  end

  def interesting_detail?(row) do
    changes = Map.get(row, :changes)
    error = Map.get(row, :changes_error) || Map.get(row, :diff_error)
    diff = Map.get(row, :diff)

    is_binary(error) or (is_list(changes) and changes != []) or
      (is_map(diff) and (diff.unstaged != "" or diff.staged != ""))
  end

  def checkout_label(row) do
    cond do
      is_binary(row[:handle]) -> row.handle
      is_binary(row[:workspace]) -> "#{row.workspace}:#{row[:member] || row[:repo]}"
      true -> row[:repo] || row[:path]
    end
  end

  def render_checkout_status(%{checkout: checkout} = data) do
    fields =
      [
        {"project", checkout.project || "-"},
        {"workspace", checkout.workspace || "-"},
        {"repo", checkout.repo || "-"},
        {"branch", ref_label(checkout)},
        {"head", short_sha(checkout.head_sha)},
        {"state", status_state(checkout)},
        {"source", source_label(checkout) || "-"},
        {"dirty", brief_stat(checkout, :dirty, false)},
        {"untracked", brief_stat(checkout, :untracked, false)},
        {"ahead", brief_stat(checkout, :ahead, false)},
        {"behind", brief_stat(checkout, :behind, false)},
        {"unpushed", brief_stat(checkout, :unpushed, false)},
        {"unmerged", brief_stat(checkout, :branch_commits, false)},
        {"age", Map.get(checkout, :age) || "-"}
      ] ++
        Output.optional_field("snoozed", Common.snooze_line(checkout)) ++
        Output.optional_field("operation", operation_line(checkout)) ++
        Output.optional_field("risk", risk_line(checkout))

    IO.puts(Output.block("#{checkout.repo} · #{checkout.path}", fields))
    render_changes(Map.get(data, :changes), Map.get(data, :changes_error))
    render_diff(Map.get(data, :diff), Map.get(data, :diff_error))
  end

  defp status_state(checkout) do
    state = checkout.state || "-"
    if Map.get(checkout, :stale), do: "#{state} (status stale)", else: state
  end

  def render_changes(nil, nil), do: :ok

  def render_changes(_changes, error) when is_binary(error),
    do: IO.puts("  files:     ! #{error}")

  def render_changes([], _error), do: IO.puts("  files:     (clean)")

  def render_changes(entries, _error) do
    IO.puts("  files:")

    Enum.each(entries, fn entry ->
      origin = if entry.orig_path, do: " (from #{entry.orig_path})", else: ""
      IO.puts("    #{entry.status}  #{entry.path}#{origin}")
    end)
  end

  def render_diff(nil, nil), do: :ok

  def render_diff(_diff, error) when is_binary(error), do: IO.puts("  diff:      ! #{error}")

  def render_diff(diff, _error) do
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

  def render_patch(_label, ""), do: :ok

  def render_patch(label, patch) do
    IO.puts("  diff (#{label}):")

    patch
    |> String.trim_trailing()
    |> String.split("\n")
    |> Enum.each(&IO.puts("    " <> &1))
  end

  def render_repo_status(%{repo: repo, checkouts: rows}) do
    IO.puts(
      Output.block("repository #{repo}", [{"checkouts", Output.format_value(length(rows))}])
    )

    IO.puts("")
    render_status_checkout_table(rows)
    render_checkout_details(rows)
  end

  def render_show_workspace(%{workspace: workspace}, level \\ 0) do
    case level do
      2 ->
        IO.puts(Output.block(workspace.name, workspace_complete_fields(workspace)))
        IO.puts("")

        workspace
        |> Map.get(:members, [])
        |> Enum.map(&show_member_block/1)
        |> Output.print_blocks()

      1 ->
        IO.puts(Output.block(workspace.name, workspace_overview_fields(workspace, true)))
        IO.puts("")

        Output.table(
          ["MEMBER", "OWN", "REPO", "BRANCH", "PATH"],
          Enum.map(Map.get(workspace, :members, []), fn member ->
            [
              show_member_name(member),
              Map.get(member, :ownership) || "-",
              Map.get(member, :repo) || "-",
              ref_label(member),
              Map.get(member, :path) || "-"
            ]
          end)
        )

      _ ->
        IO.puts(Output.block(workspace.name, workspace_overview_fields(workspace, false)))
    end
  end

  def render_show_checkout(%{checkout: checkout}, level \\ 0) do
    title = "#{Map.get(checkout, :repo) || "-"} · #{Map.get(checkout, :path) || "-"}"

    fields =
      case level do
        2 -> checkout_complete_fields(checkout)
        1 -> checkout_overview_fields(checkout, true)
        _ -> checkout_overview_fields(checkout, false)
      end

    IO.puts(Output.block(title, fields))
  end

  def render_show_project(project, level \\ 0) do
    name = Map.get(project, :name) || "-"

    case level do
      2 ->
        IO.puts(Output.block(name, project_complete_fields(project)))
        IO.puts("")
        render_project_members_complete(project)
        IO.puts("")
        render_project_workspaces_complete(project)

      1 ->
        IO.puts(Output.block(name, project_overview_fields(project)))
        IO.puts("")
        render_project_members(project)

        workspaces = Map.get(project, :workspaces, [])

        if workspaces != [] do
          IO.puts("")
          IO.puts("workspaces:")
          Enum.each(workspaces, fn workspace -> IO.puts("  #{workspace.name}") end)
        end

      _ ->
        IO.puts(Output.block(name, project_overview_fields(project)))
    end
  end

  def render_project_status(%{project: project, checkouts: rows}) do
    IO.puts(Output.block(project.name, [{"path", project.path || "-"}]))
    IO.puts("")
    render_status_checkout_table(rows)
    render_checkout_details(rows)
  end

  def render_show_repo(%{repo: repo, checkouts: rows}, level \\ 0) do
    remote = show_repo_remote(repo)
    title = "#{repo.slug} · #{remote}"

    case level do
      2 ->
        IO.puts(Output.block(title, repo_complete_fields(repo)))
        IO.puts("")

        rows
        |> Enum.map(&Output.block(show_checkout_title(&1), checkout_complete_fields(&1)))
        |> Output.print_blocks()

      1 ->
        IO.puts(Output.block(title, repo_overview_fields(repo, remote)))
        IO.puts("")
        render_show_repo_checkouts(rows)

      _ ->
        IO.puts(Output.block(title, repo_overview_fields(repo, remote)))
    end
  end

  defp workspace_path(workspace) do
    Map.get(workspace, :path) ||
      case Map.get(workspace, :marker_path) do
        marker when is_binary(marker) -> Path.dirname(marker)
        _ -> nil
      end
  end

  defp workspace_overview_fields(workspace, include_snooze?) do
    fields =
      [
        {"project", Map.get(workspace, :project) || "-"},
        {"topic", Map.get(workspace, :topic) || "-"},
        {"path", workspace_path(workspace) || "-"}
      ] ++
        Output.optional_field("description", Map.get(workspace, :description)) ++
        Output.optional_field(
          "labels",
          Common.optional_labels(Map.get(workspace, :labels) || [])
        )

    if include_snooze? do
      fields ++ Output.optional_field("snoozed", Common.snooze_line(workspace))
    else
      fields
    end
  end

  defp workspace_complete_fields(workspace) do
    [
      {"name", Map.get(workspace, :name) || "-"},
      {"project", Map.get(workspace, :project) || "-"},
      {"topic", Map.get(workspace, :topic) || "-"},
      {"path", workspace_path(workspace) || "-"},
      {"marker", Map.get(workspace, :marker_path) || "-"},
      {"description", Map.get(workspace, :description) || "-"},
      {"labels", Common.labels_label(Map.get(workspace, :labels) || [])},
      {"snoozed", if(Map.get(workspace, :snoozed), do: "yes", else: "no")},
      {"snoozed until", Output.format_value(Map.get(workspace, :snoozed_until))},
      {"snooze reason", Map.get(workspace, :snooze_reason) || "-"},
      {"owned", Output.format_value(Map.get(workspace, :owned))},
      {"borrowed", Output.format_value(Map.get(workspace, :borrowed))},
      {"created", Output.format_value(Map.get(workspace, :inserted_at))},
      {"updated", Output.format_value(Map.get(workspace, :updated_at))}
    ]
  end

  defp show_member_name(member) do
    Map.get(member, :name) || Map.get(member, :member) || Map.get(member, :repo) || "-"
  end

  defp show_member_block(member) do
    fields = [
      {"id", Map.get(member, :id) || "-"},
      {"project", Map.get(member, :project) || "-"},
      {"topic", Map.get(member, :topic) || "-"},
      {"workspace", Map.get(member, :workspace) || "-"},
      {"member", Map.get(member, :member) || Map.get(member, :name) || "-"},
      {"repo", Map.get(member, :repo) || "-"},
      {"ownership", Map.get(member, :ownership) || "-"},
      {"path", Map.get(member, :path) || "-"},
      {"branch", ref_label(member)},
      {"head", Map.get(member, :head_sha) || "-"},
      {"detached", if(Map.get(member, :detached), do: "yes", else: "no")},
      {"source", Map.get(member, :source) || "-"},
      {"kind", Map.get(member, :kind_name) || "-"},
      {"hash", Map.get(member, :hash) || "-"},
      {"mirror", Map.get(member, :mirror) || "-"},
      {"remote", remote_line(member)},
      {"snoozed", Common.snooze_line(member) || "-"}
    ]

    Output.block(checkout_label(member), fields)
  end

  defp checkout_overview_fields(checkout, include_details?) do
    fields = [
      {"project", Map.get(checkout, :project) || "-"},
      {"workspace", Map.get(checkout, :workspace) || "-"},
      {"repo", Map.get(checkout, :repo) || "-"},
      {"branch", ref_label(checkout)},
      {"head", short_sha(Map.get(checkout, :head_sha) || Map.get(checkout, :head))}
    ]

    if include_details? do
      fields ++
        Output.optional_field("ownership", Map.get(checkout, :ownership)) ++
        Output.optional_field("source", source_label(checkout)) ++
        Output.optional_field("snoozed", Common.snooze_line(checkout)) ++
        Output.optional_field("created by", Map.get(checkout, :created_by)) ++
        Output.optional_field("workspaces", memberships_label(checkout))
    else
      fields
    end
  end

  defp checkout_complete_fields(checkout) do
    [
      {"id", Map.get(checkout, :id) || "-"},
      {"project", Map.get(checkout, :project) || "-"},
      {"topic", Map.get(checkout, :topic) || "-"},
      {"workspace", Map.get(checkout, :workspace) || "-"},
      {"member", Map.get(checkout, :member) || Map.get(checkout, :name) || "-"},
      {"repo", Map.get(checkout, :repo) || "-"},
      {"ownership", Map.get(checkout, :ownership) || "-"},
      {"path", Map.get(checkout, :path) || "-"},
      {"branch", ref_label(checkout)},
      {"head", Map.get(checkout, :head_sha) || Map.get(checkout, :head) || "-"},
      {"detached", if(Map.get(checkout, :detached), do: "yes", else: "no")},
      {"source", source_label(checkout) || "-"},
      {"kind", Map.get(checkout, :kind_name) || "-"},
      {"hash", Map.get(checkout, :hash) || "-"},
      {"mirror", Map.get(checkout, :mirror) || "-"},
      {"remote", remote_line(checkout)},
      {"snoozed", Common.snooze_line(checkout) || "-"},
      {"created by", Map.get(checkout, :created_by) || "-"},
      {"created", Output.format_value(Map.get(checkout, :inserted_at))},
      {"updated", Output.format_value(Map.get(checkout, :updated_at))},
      {"workspaces", memberships_label(checkout) || "-"}
    ]
  end

  defp source_label(%{source: source, kind_name: kind})
       when is_binary(source) and is_binary(kind),
       do: "#{source} (#{kind})"

  defp source_label(%{source: source}) when is_binary(source), do: source
  defp source_label(_checkout), do: nil

  defp memberships_label(%{workspaces: workspaces})
       when is_list(workspaces) and workspaces != [] do
    Enum.map_join(workspaces, ", ", fn membership ->
      "#{Map.get(membership, :workspace)} (#{Map.get(membership, :ownership)})"
    end)
  end

  defp memberships_label(_checkout), do: nil

  defp project_overview_fields(project) do
    [
      {"path", Map.get(project, :path) || "-"}
    ] ++
      Output.optional_field("description", Map.get(project, :description)) ++
      Output.optional_field("config repo", project_config_repo_label(project)) ++
      Output.optional_field("branch template", Map.get(project, :branch_template)) ++
      Output.optional_field("default ref", Map.get(project, :default_ref))
  end

  defp project_config_repo_label(project) do
    case Map.get(project, :config_repo) do
      nil -> nil
      config_repo -> Common.repo_label(config_repo)
    end
  end

  defp project_complete_fields(project) do
    config_repo = Map.get(project, :config_repo)

    [
      {"name", Map.get(project, :name) || "-"},
      {"path", Map.get(project, :path) || "-"},
      {"description", Map.get(project, :description) || "-"},
      {"source", Map.get(project, :source) || "-"},
      {"branch template", Map.get(project, :branch_template) || "-"},
      {"default ref", Map.get(project, :default_ref) || "-"},
      {"config repo", if(config_repo, do: Common.repo_label(config_repo), else: "-")},
      {"config repo URL", if(config_repo, do: repo_url(config_repo), else: "-")}
    ]
  end

  defp render_project_members(project) do
    rows =
      Enum.map(Map.get(project, :members, []), fn member ->
        [
          Common.repo_name(member),
          repo_url(member),
          if(Map.get(member, :missing), do: "missing", else: "ok")
        ]
      end)

    Output.table(["MEMBER", "URL", "STATE"], rows)
  end

  defp render_project_members_complete(project) do
    rows =
      Enum.map(Map.get(project, :members, []), fn member ->
        [
          Common.repo_name(member),
          Map.get(member, :remote_key) || "-",
          repo_url(member),
          if(Map.get(member, :missing), do: "missing", else: "ok")
        ]
      end)

    Output.table(["MEMBER", "REMOTE KEY", "URL", "STATE"], rows)
  end

  defp render_project_workspaces_complete(project) do
    rows =
      Enum.map(Map.get(project, :workspaces, []), fn workspace ->
        [Map.get(workspace, :name) || "-", Map.get(workspace, :marker_path) || "-"]
      end)

    Output.table(["WORKSPACE", "MARKER"], rows)
  end

  defp show_repo_remote(%{origin_kind: "local"}), do: "LOCAL (no upstream)"
  defp show_repo_remote(repo), do: Map.get(repo, :remote_url) || "-"

  defp repo_url(%{missing: true}), do: "-"
  defp repo_url(%{remote_url: url}) when is_binary(url) and url != "", do: url
  defp repo_url(%{remote_url: ""}), do: "(local)"
  defp repo_url(%{remote_url: nil}), do: "(local)"
  defp repo_url(_repo), do: "-"

  defp repo_overview_fields(repo, remote) do
    [
      {"remote", remote},
      {"state", Map.get(repo, :state) || "-"},
      {"default branch", Map.get(repo, :default_branch) || "-"}
    ]
  end

  defp repo_complete_fields(repo) do
    [
      {"id", Map.get(repo, :id) || "-"},
      {"slug", Map.get(repo, :slug) || "-"},
      {"remote", show_repo_remote(repo)},
      {"remote key", Map.get(repo, :remote_key) || "-"},
      {"remote URL", Map.get(repo, :remote_url) || "-"},
      {"origin", Map.get(repo, :origin_kind) || "-"},
      {"alias source", Map.get(repo, :alias_source) || "-"},
      {"state", Map.get(repo, :state) || "-"},
      {"default branch", Map.get(repo, :default_branch) || "-"},
      {"hash", Map.get(repo, :hash) || "-"},
      {"mirror", Map.get(repo, :bare_path) || "-"},
      {"last fetched", Output.format_value(Map.get(repo, :last_fetched_at))},
      {"last fetch error", Map.get(repo, :last_fetch_error) || "-"},
      {"created", Output.format_value(Map.get(repo, :inserted_at))},
      {"updated", Output.format_value(Map.get(repo, :updated_at))}
    ]
  end

  defp render_show_repo_checkouts(rows) do
    Output.table(
      ["PATH", "BRANCH", "WORKSPACE", "OWN"],
      Enum.map(rows, fn row ->
        [row.path, ref_label(row), row.workspace || "-", row.ownership || "-"]
      end)
    )
  end

  defp show_checkout_title(checkout) do
    "#{Map.get(checkout, :repo) || "-"} · #{Map.get(checkout, :path) || "-"}"
  end

  def render_path(data) do
    IO.puts(data.path)
  end

  def short_sha(nil), do: "-"

  def short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 7)

  def ref_label(%{branch: branch}) when is_binary(branch), do: branch

  def ref_label(%{head_sha: sha}) when is_binary(sha), do: "(detached #{short_sha(sha)})"

  def ref_label(_row), do: "(detached)"

  def brief_stat(row, field, enabled) do
    brief_value(Map.get(row, field), row, field, enabled)
  end

  defp combined_dirty_stat(row, color) do
    value =
      case {Map.get(row, :dirty), Map.get(row, :untracked)} do
        {dirty, untracked} when is_integer(dirty) and is_integer(untracked) -> dirty + untracked
        {dirty, _untracked} when is_integer(dirty) -> dirty
        _ -> nil
      end

    brief_value(value, row, :dirty, color)
  end

  defp brief_value(value, row, field, enabled) do
    case number(value, Map.get(row, :stale, false), Map.get(row, :stats_hidden, false)) do
      result when result in [0, "0"] ->
        Output.stat_cell(0, :muted, enabled)

      result when result in ["-", "?"] ->
        tone = if result == "?", do: :warning, else: :muted
        Output.stat_cell(result, tone, enabled)

      result ->
        Output.stat_cell(result, Output.stat_tone(field), enabled)
    end
  end

  def total(value) when value in [nil, 0], do: "-"

  def total(value), do: to_string(value)

  def number(value, stale, true), do: if(stale, do: "-", else: number(value, stale))

  def number(value, stale, _hidden), do: number(value, stale)

  def number(nil, _stale), do: "?"

  def number(_value, true), do: "?"

  def number(value, _stale), do: value

  def snooze_label(%{snoozed: true, snoozed_until: until}), do: DateTime.to_iso8601(until)

  def snooze_label(_row), do: "-"
end

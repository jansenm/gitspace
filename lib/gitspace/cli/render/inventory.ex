defmodule Gitspace.CLI.Render.Inventory do
  @moduledoc "Text renderers for inbox, ls, status, show and path output."

  alias Gitspace.Inventory
  alias Gitspace.CLI.Output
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
        reason = if row.snooze_reason, do: " (#{row.snooze_reason})", else: ""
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
    case level do
      2 ->
        rows
        |> Enum.map(&checkout_block(&1, 2))
        |> print_blocks()

      1 ->
        rows
        |> Enum.map(&checkout_block(&1, 1))
        |> print_blocks()

      _ ->
        render_ls_table(rows, color)
    end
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
        optional_field("changes", changes_line(row)) ++
        optional_field("age", Map.get(row, :age)) ++
        optional_field("snoozed", snooze_line(row)) ++
        optional_field("operation", operation_line(row)) ++
        optional_field("risk", risk_line(row)) ++
        optional_field("stale", if(Map.get(row, :stale), do: "yes"))

    render_block(checkout_label(row), fields)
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
      {"dirty", counter(Map.get(row, :dirty))},
      {"untracked", counter(Map.get(row, :untracked))},
      {"ahead", counter(Map.get(row, :ahead))},
      {"behind", counter(Map.get(row, :behind))},
      {"unpushed", counter(Map.get(row, :unpushed))},
      {"unmerged", counter(Map.get(row, :branch_commits))},
      {"snoozed", snooze_full(row)},
      {"operation", operation_line(row) || "-"},
      {"risk", risk_line(row) || "-"},
      {"remote", remote_line(row)},
      {"hash", row.hash || "-"},
      {"mirror", row.mirror || "-"},
      {"last seen", format_datetime(Map.get(row, :last_seen_at))},
      {"last status", format_datetime(Map.get(row, :last_status_at))}
    ]

    render_block(checkout_label(row), fields)
  end

  defp render_block(title, fields) do
    label_width = fields |> Enum.map(fn {label, _value} -> String.length(label) end) |> Enum.max()
    rendered = Enum.flat_map(fields, &render_field(&1, label_width))
    Enum.join([title | rendered], "\n")
  end

  defp render_field({label, value}, label_width) do
    lines = String.split(to_string(value), "\n")
    [first | rest] = lines
    prefix = "  " <> String.pad_trailing(label <> ":", label_width + 1) <> " "
    continuation = String.duplicate(" ", label_width + 4)
    [prefix <> first | Enum.map(rest, &(continuation <> &1))]
  end

  defp print_blocks([]), do: IO.puts("(none)")
  defp print_blocks(blocks), do: IO.puts(Enum.join(blocks, "\n\n"))

  defp optional_field(_label, nil), do: []
  defp optional_field(_label, ""), do: []
  defp optional_field(label, value), do: [{label, value}]

  defp changes_line(row) do
    fields = [
      {"dirty", :dirty},
      {"untracked", :untracked},
      {"behind", :behind},
      {"unpushed", :unpushed},
      {"unmerged", :branch_commits}
    ]

    parts =
      for {label, field} <- fields,
          value = stat(row, field),
          is_integer(value) and value > 0,
          do: "#{label} #{value}"

    if parts == [], do: nil, else: Enum.join(parts, " · ")
  end

  defp snooze_line(row) do
    if Map.get(row, :snoozed) do
      until = format_datetime(Map.get(row, :snoozed_until))
      reason = if Map.get(row, :snooze_reason), do: " (#{row.snooze_reason})", else: ""
      "until #{until}#{reason}"
    end
  end

  defp snooze_full(row), do: snooze_line(row) || "-"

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

  defp counter(value) when is_integer(value), do: Integer.to_string(value)
  defp counter(_value), do: "-"

  defp format_datetime(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp format_datetime(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp format_datetime(_value), do: "-"

  def render_ls_summary(%{workspaces: rows}, color, level \\ 0) do
    case level do
      2 ->
        rows
        |> Enum.map(&summary_block(&1, 2))
        |> print_blocks()

      1 ->
        rows
        |> Enum.map(&summary_block(&1, 1))
        |> print_blocks()

      _ ->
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
  end

  defp summary_block(row, 1) do
    fields =
      [{"members", members_line(row)}] ++
        optional_field("changes", summary_changes_line(row)) ++
        optional_field("snoozed", summary_snooze_line(row)) ++
        optional_field("stale", if(Map.get(row, :stale), do: "yes"))

    render_block(row.workspace, fields)
  end

  defp summary_block(row, 2) do
    fields = [
      {"workspace", row.workspace || "-"},
      {"project", row.project || "-"},
      {"topic", row.topic || "-"},
      {"members", counter(row.members)},
      {"owned", counter(row.owned)},
      {"borrowed", counter(row.borrowed)},
      {"stale", if(Map.get(row, :stale), do: "yes", else: "no")},
      {"stats hidden", if(Map.get(row, :stats_hidden), do: "yes", else: "no")},
      {"dirty", counter(row.dirty)},
      {"untracked", counter(row.untracked)},
      {"ahead", counter(row.ahead)},
      {"behind", counter(row.behind)},
      {"unpushed", counter(row.unpushed)},
      {"unmerged", counter(row.branch_commits)},
      {"snoozed", summary_snooze_line(row) || "-"}
    ]

    render_block(row.workspace, fields)
  end

  defp members_line(row) do
    "#{row.members} (#{row.owned} owned, #{row.borrowed} borrowed)"
  end

  defp summary_changes_line(row) do
    if Map.get(row, :stale) do
      nil
    else
      fields = [
        {"dirty", :dirty},
        {"behind", :behind},
        {"unpushed", :unpushed},
        {"unmerged", :branch_commits}
      ]

      parts =
        for {label, field} <- fields,
            value = Map.get(row, field),
            is_integer(value) and value > 0,
            do: "#{label} #{value}"

      if parts == [], do: nil, else: Enum.join(parts, " · ")
    end
  end

  defp summary_snooze_line(row) do
    if Map.get(row, :snoozed) do
      until = format_datetime(Map.get(row, :snoozed_until))
      reason = if Map.get(row, :snooze_reason), do: " (#{row.snooze_reason})", else: ""
      "until #{until}#{reason}"
    end
  end

  def short_hash(nil), do: "-"

  def short_hash(hash), do: String.slice(hash, 0, 12)

  def render_workspace_status(%{workspace: workspace}) do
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

  def render_checkout_details(rows) do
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
    IO.puts("repository #{repo}")
    render_ls(%{checkouts: rows}, false)
    render_checkout_details(rows)
  end

  def render_show_workspace(%{workspace: workspace}) do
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

  def render_show_checkout(%{checkout: checkout}) do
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

  def render_show_project(%{project: project, members: members, workspaces: workspaces}) do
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

  def render_project_status(%{project: project, checkouts: rows}) do
    IO.puts("project #{project.name}")
    IO.puts("  path: #{project.path}")
    IO.puts("")
    render_ls(%{checkouts: rows}, false)
    render_checkout_details(rows)
  end

  def render_show_repo(%{repo: repo, checkouts: rows}) do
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
        result

      result ->
        Output.stat_cell(result, stat_tone(field), enabled)
    end
  end

  defp stat_tone(field) do
    if field in [:dirty, :untracked, :unpushed, :branch_commits],
      do: :danger,
      else: :warning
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

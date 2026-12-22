defmodule Gitspace.CLI.Render.Workspace do
  @moduledoc "Text renderers for workspace listing, lifecycle and removal."

  alias Gitspace.CLI.{HookOutput, Output}

  def render_snooze(result) do
    suffix = if result.snooze_reason, do: " (#{result.snooze_reason})", else: ""

    IO.puts(
      "snoozed #{result.workspace} until #{DateTime.to_iso8601(result.snoozed_until)}#{suffix}"
    )
  end

  def render(result) do
    action =
      cond do
        result.dry_run and result.created -> "would create"
        result.dry_run -> "would update"
        result.created -> "created"
        true -> "updated"
      end

    IO.puts("#{action} workspace #{result.workspace}")
    IO.puts("  path:     #{result.path}")
    IO.puts("  marker:   #{result.marker_path}")

    if result.direnv do
      IO.puts("  direnv:   #{result.direnv}")
    end

    if result.direnv_error do
      IO.puts(:stderr, "warning: direnv: #{result.direnv_error}")
    end

    HookOutput.render(result.workspace, result.setup, result.setup_error)

    IO.puts(
      "  labels:   #{if result.labels == [], do: "-", else: Enum.join(result.labels, ", ")}"
    )

    if result.base do
      IO.puts("  base:     #{result.base}")
    end

    if result.description do
      IO.puts("  describe: #{result.description}")
    end

    IO.puts("")

    Output.table(
      ["ACTION", "NAME", "OWN", "REPO", "REF", "BRANCH", "PATH"],
      Enum.map(result.members, fn member ->
        [
          member.action,
          member.name,
          member.ownership,
          member.repo,
          member.ref,
          member.branch || "(detached)",
          member.path
        ]
      end)
    )
  end

  def render_unsnooze(result) do
    IO.puts("unsnoozed #{result.workspace}")
  end

  def render_edit(result) do
    IO.puts("edited #{result.workspace}")
    IO.puts("  description: #{result.description || "(none)"}")

    labels = if result.labels == [], do: "(none)", else: Enum.join(result.labels, ", ")
    IO.puts("  labels:      #{labels}")
    IO.puts("  marker:      #{result.marker_path}")
  end

  def render_list(%{paths: true, workspaces: workspaces}, _color) do
    Enum.each(workspaces, fn workspace ->
      if workspace.path, do: IO.puts(workspace.path)
    end)
  end

  def render_list(%{workspaces: workspaces} = data, color) do
    case list_level(data) do
      2 ->
        workspaces
        |> Enum.map(&workspace_block(&1, 2))
        |> print_blocks()

      1 ->
        workspaces
        |> Enum.map(&workspace_block(&1, 1))
        |> print_blocks()

      _ ->
        render_list_table(workspaces, color)
    end
  end

  defp list_level(data) do
    cond do
      is_integer(Map.get(data, :verbose_level)) -> Map.get(data, :verbose_level)
      Map.get(data, :verbose) -> 1
      true -> 0
    end
  end

  defp render_list_table(workspaces, color) do
    headers = ["NAME", "MEMBERS", "DIRTY", "BEHIND", "UNPUSHED", "UNMERGED", "LABELS"]

    rows =
      Enum.map(workspaces, fn workspace ->
        [
          workspace.name,
          workspace.members,
          workspace_cell(workspace, :dirty, color),
          workspace_cell(workspace, :behind, color),
          workspace_cell(workspace, :unpushed, color),
          workspace_cell(workspace, :branch_commits, color),
          labels_label(workspace.labels)
        ]
      end)

    Output.table(headers, rows)
  end

  defp workspace_cell(workspace, field, color) do
    tone =
      if field in [:dirty, :unpushed, :branch_commits],
        do: :danger,
        else: :warning

    Output.stat_cell(Map.get(workspace, field), tone, color, Map.get(workspace, :stale, false))
  end

  defp workspace_block(workspace, 1) do
    fields =
      [{"path", workspace.path || "-"}] ++
        optional_field("description", workspace.description) ++
        [{"members", members_line(workspace)}] ++
        optional_field("labels", optional_labels(workspace.labels)) ++
        optional_field("changes", changes_line(workspace)) ++
        optional_field("snoozed", snooze_line(workspace)) ++
        optional_field("stale", if(Map.get(workspace, :stale), do: "yes"))

    render_block(workspace.name, fields)
  end

  defp workspace_block(workspace, 2) do
    fields = [
      {"id", Map.get(workspace, :id) || "-"},
      {"name", workspace.name},
      {"project", Map.get(workspace, :project) || "-"},
      {"topic", Map.get(workspace, :topic) || "-"},
      {"path", workspace.path || "-"},
      {"marker", Map.get(workspace, :marker_path) || "-"},
      {"description", workspace.description || "-"},
      {"labels", labels_label(workspace.labels)},
      {"member count", members_line(workspace)},
      {"stale", if(Map.get(workspace, :stale), do: "yes", else: "no")},
      {"dirty", counter(Map.get(workspace, :dirty))},
      {"untracked", counter(Map.get(workspace, :untracked))},
      {"ahead", counter(Map.get(workspace, :ahead))},
      {"behind", counter(Map.get(workspace, :behind))},
      {"unpushed", counter(Map.get(workspace, :unpushed))},
      {"unmerged", counter(Map.get(workspace, :branch_commits))},
      {"snoozed", snooze_line(workspace) || "-"},
      {"created", format_datetime(Map.get(workspace, :inserted_at))},
      {"members", members_section(Map.get(workspace, :member_details, []))}
    ]

    render_block(workspace.name, fields)
  end

  defp render_block(title, fields) do
    label_width = fields |> Enum.map(fn {label, _value} -> String.length(label) end) |> Enum.max()

    rendered =
      Enum.flat_map(fields, fn {label, value} ->
        case value do
          {:nested, lines} ->
            ["  #{label}:"] ++ Enum.map(lines, fn line -> "    " <> line end)

          value when is_binary(value) ->
            render_field(label, label_width, String.split(value, "\n"))
        end
      end)

    Enum.join([title | rendered], "\n")
  end

  defp render_field(label, label_width, [first | rest]) do
    prefix = "  " <> String.pad_trailing(label <> ":", label_width + 1) <> " "
    continuation = String.duplicate(" ", label_width + 4)
    [prefix <> first | Enum.map(rest, &(continuation <> &1))]
  end

  defp print_blocks([]), do: IO.puts("(none)")
  defp print_blocks(blocks), do: IO.puts(Enum.join(blocks, "\n\n"))

  defp optional_field(_label, nil), do: []
  defp optional_field(_label, ""), do: []
  defp optional_field(label, value), do: [{label, value}]

  defp labels_label([]), do: "-"
  defp labels_label(labels), do: Enum.join(labels, ", ")

  defp optional_labels([]), do: nil
  defp optional_labels(labels), do: Enum.join(labels, ", ")

  defp members_line(workspace) do
    "#{workspace.members} (#{workspace.owned} owned, #{workspace.borrowed} borrowed)"
  end

  defp changes_line(workspace) do
    if Map.get(workspace, :stale) do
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
            value = Map.get(workspace, field),
            is_integer(value) and value > 0,
            do: "#{label} #{value}"

      if parts == [], do: nil, else: Enum.join(parts, " · ")
    end
  end

  defp snooze_line(workspace) do
    if Map.get(workspace, :snoozed) do
      until = format_datetime(Map.get(workspace, :snoozed_until))

      reason =
        if Map.get(workspace, :snooze_reason), do: " (#{workspace.snooze_reason})", else: ""

      "until #{until}#{reason}"
    end
  end

  defp members_section([]), do: "-"

  defp members_section(members) do
    name_width =
      members
      |> Enum.map(&member_name/1)
      |> Enum.map(&String.length/1)
      |> Enum.max(fn -> 0 end)

    ownership_width =
      members
      |> Enum.map(&member_ownership/1)
      |> Enum.map(&String.length/1)
      |> Enum.max(fn -> 0 end)

    lines =
      Enum.map(members, fn member ->
        String.pad_trailing(member_name(member), name_width) <>
          "  " <>
          String.pad_trailing(member_ownership(member), ownership_width) <>
          "  " <>
          member_ref(member)
      end)

    {:nested, lines}
  end

  defp member_name(%{name: name}) when is_binary(name) and name != "", do: name
  defp member_name(%{repo: repo}) when is_binary(repo) and repo != "", do: repo
  defp member_name(_member), do: "-"

  defp member_ownership(%{ownership: ownership, role: "config"}), do: "#{ownership} (config)"
  defp member_ownership(%{ownership: ownership}) when is_binary(ownership), do: ownership
  defp member_ownership(_member), do: "-"

  defp member_ref(%{branch: branch}) when is_binary(branch), do: branch

  defp member_ref(%{head_sha: sha}) when is_binary(sha),
    do: "(detached #{String.slice(sha, 0, 7)})"

  defp member_ref(_member), do: "(detached)"

  defp counter(value) when is_integer(value), do: Integer.to_string(value)
  defp counter(_value), do: "-"

  defp format_datetime(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp format_datetime(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp format_datetime(_value), do: "-"

  def render_rm(result) do
    action = if result.dry_run, do: "would remove", else: "removed"

    title =
      case result.member do
        nil -> "workspace #{result.workspace}"
        member -> "member #{result.workspace}:#{member}"
      end

    IO.puts("#{action} #{title}")
    IO.puts("  path:     #{result.path}")
    IO.puts("  marker:   #{result.marker_path}")

    if result.removed != [] do
      IO.puts("")

      Output.table(
        ["ACTION", "MEMBER", "OWN", "BRANCH", "PATH"],
        Enum.map(result.removed, fn member ->
          [
            member.action,
            member.name,
            member.ownership,
            member.branch || "(detached)",
            member.path
          ]
        end)
      )
    end

    if result.risky != [] do
      IO.puts("")
      IO.puts("risky members:")

      Enum.each(result.risky, fn member ->
        IO.puts("  #{member.member}: #{Enum.join(member.reasons, ", ")}")
      end)
    end

    if result[:deleted_branches] not in [nil, []] do
      IO.puts("")
      IO.puts(if result.dry_run, do: "branches to delete", else: "branches deleted")

      Enum.each(result.deleted_branches, fn branch ->
        notes =
          [
            if(branch[:forced], do: "forced"),
            if(branch[:keep_ref], do: "head kept at #{branch.keep_ref}")
          ]
          |> Enum.reject(&is_nil/1)

        suffix = if notes == [], do: "", else: " (" <> Enum.join(notes, "; ") <> ")"
        IO.puts("  #{branch.repo}:#{branch.name}#{suffix}")
      end)
    end

    if result.branches != [] do
      IO.puts("")
      IO.puts("branches kept")

      Enum.each(result.branches, fn branch ->
        suffix = if branch[:reason], do: " (#{branch.reason})", else: ""
        IO.puts("  #{branch.repo}:#{branch.name}#{suffix}")
      end)
    end

    if result[:files_removed] not in [nil, []] do
      IO.puts("")
      IO.puts("workspace files removed")

      Enum.each(result.files_removed, fn path ->
        IO.puts("  #{path}")
      end)
    end

    if result.tombstoned do
      IO.puts("")
      IO.puts("workspace removed; the name may be reused")
    end

    if result[:project_directory_removed] do
      IO.puts("removed project directory #{result.project_path}")
    end

    if result.directory_kept do
      IO.puts("directory kept because it still contains files")
    end
  end
end

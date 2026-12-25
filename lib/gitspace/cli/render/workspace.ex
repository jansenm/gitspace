defmodule Gitspace.CLI.Render.Workspace do
  @moduledoc "Text renderers for workspace listing, lifecycle and removal."

  alias Gitspace.CLI.{HookOutput, Output}
  alias Gitspace.CLI.Render.Common

  def render_snooze(result) do
    suffix = Common.snooze_reason_suffix(result)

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

    fields =
      [
        {"path", result.path},
        {"marker", result.marker_path}
      ] ++
        Output.optional_field("direnv", result.direnv) ++
        [{"labels", Common.labels_label(result.labels)}] ++
        Output.optional_field("from", result.from) ++
        Output.optional_field("base", result.base) ++
        Output.optional_field("describe", result.description)

    IO.puts(Output.block("#{action} workspace #{result.workspace}", fields))

    if result.direnv_error do
      IO.puts(:stderr, "warning: direnv: #{result.direnv_error}")
    end

    if result.direnv && not result.dry_run do
      IO.puts("direnv: run `direnv allow #{result.direnv |> Path.dirname() |> shell_quote()}`")
    end

    HookOutput.render(result.workspace, result.setup, result.setup_error)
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

  def render_manifest(data) do
    fields = [
      {"project", data.project || "-"},
      {"topic", data.topic || "-"},
      {"path", data.path},
      {"marker", data.marker_path},
      {"labels", Common.labels_label(data.labels)},
      {"description", data.description || "-"}
    ]

    IO.puts(Output.block(data.workspace, fields))

    if data.members != [] do
      IO.puts("")

      Output.table(
        ["MEMBER", "OWN", "REPO", "BRANCH", "REF", "PATH"],
        Enum.map(data.members, fn member ->
          [
            member.name || member.repo || "-",
            member.ownership,
            member.repo || "-",
            member.branch || "(detached)",
            member.ref || "-",
            member.path
          ]
        end)
      )
    end
  end

  def render_edit(result) do
    labels = if result.labels == [], do: "(none)", else: Enum.join(result.labels, ", ")

    IO.puts(
      Output.block("edited #{result.workspace}", [
        {"description", result.description || "(none)"},
        {"labels", labels},
        {"marker", result.marker_path}
      ])
    )
  end

  def render_list(data, color, level \\ 0)

  def render_list(%{paths: true, workspaces: workspaces}, _color, _level) do
    Enum.each(workspaces, fn workspace ->
      if workspace.path, do: IO.puts(workspace.path)
    end)
  end

  def render_list(%{workspaces: workspaces}, color, level) do
    Output.render_list(level, workspaces,
      table: fn workspaces -> render_list_table(workspaces, color) end,
      overview: &workspace_block(&1, 1, color),
      complete: &workspace_block(&1, 2, color)
    )
  end

  defp render_list_table(workspaces, color) do
    headers = ["NAME", "MEMBERS", "DIRTY", "BEHIND", "UNPUSHED", "UNMERGED", "LABELS"]

    rows =
      Enum.map(workspaces, fn workspace ->
        [
          workspace.name,
          workspace.members,
          Output.stat_field(workspace, :dirty, color),
          Output.stat_field(workspace, :behind, color),
          Output.stat_field(workspace, :unpushed, color),
          Output.stat_field(workspace, :branch_commits, color),
          Common.labels_label(workspace.labels)
        ]
      end)

    Output.table(headers, rows)
  end

  defp workspace_block(workspace, 1, color) do
    fields =
      [{"path", workspace.path || "-"}] ++
        Output.optional_field("description", workspace.description) ++
        [{"members", Common.members_line(workspace)}] ++
        Output.optional_field("labels", Common.optional_labels(workspace.labels)) ++
        Output.optional_field("changes", Common.changes_line(workspace, color: color)) ++
        Output.optional_field("snoozed", Common.snooze_line(workspace)) ++
        Output.optional_field("stale", if(Map.get(workspace, :stale), do: "yes"))

    Output.block(workspace.name, fields)
  end

  defp workspace_block(workspace, 2, color) do
    fields = [
      {"id", Map.get(workspace, :id) || "-"},
      {"name", workspace.name},
      {"project", Map.get(workspace, :project) || "-"},
      {"topic", Map.get(workspace, :topic) || "-"},
      {"path", workspace.path || "-"},
      {"marker", Map.get(workspace, :marker_path) || "-"},
      {"description", workspace.description || "-"},
      {"labels", Common.labels_label(workspace.labels)},
      {"member count", Common.members_line(workspace)},
      {"stale", if(Map.get(workspace, :stale), do: "yes", else: "no")},
      {"dirty", Output.stat_field(workspace, :dirty, color)},
      {"untracked", Output.stat_field(workspace, :untracked, color)},
      {"ahead", Output.stat_field(workspace, :ahead, color)},
      {"behind", Output.stat_field(workspace, :behind, color)},
      {"unpushed", Output.stat_field(workspace, :unpushed, color)},
      {"unmerged", Output.stat_field(workspace, :branch_commits, color)},
      {"snoozed", Common.snooze_line(workspace) || "-"},
      {"created", Output.format_value(Map.get(workspace, :inserted_at))},
      {"members", members_section(Map.get(workspace, :member_details, []))}
    ]

    Output.block(workspace.name, fields)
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

  def render_rm(result) do
    action = if result.dry_run, do: "would remove", else: "removed"

    title =
      case result.member do
        nil -> "workspace #{result.workspace}"
        member -> "member #{result.workspace}:#{member}"
      end

    IO.puts(
      Output.block("#{action} #{title}", [
        {"path", result.path},
        {"marker", result.marker_path}
      ])
    )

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

  defp shell_quote(value) do
    "'" <> String.replace(to_string(value), "'", "'\\''") <> "'"
  end
end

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

  def render_list(%{workspaces: workspaces}, color) do
    Output.table(
      [
        "NAME",
        "MEMBERS",
        "OWNED",
        "BORROWED",
        "DIRTY",
        "AHEAD",
        "BEHIND",
        "UNPUSHED",
        "UNMERGED",
        "LABELS",
        "SNOOZED",
        "DESCRIPTION"
      ],
      Enum.map(workspaces, fn workspace ->
        [
          workspace.name,
          workspace.members,
          workspace.owned,
          workspace.borrowed,
          workspace_cell(workspace, :dirty, color),
          workspace_cell(workspace, :ahead, color),
          workspace_cell(workspace, :behind, color),
          workspace_cell(workspace, :unpushed, color),
          workspace_cell(workspace, :branch_commits, color),
          workspace.labels,
          snooze_label(workspace),
          workspace.description
        ]
      end)
    )
  end

  def workspace_cell(workspace, field, color) do
    tone =
      if field in [:dirty, :unpushed, :branch_commits],
        do: :danger,
        else: :warning

    Output.stat_cell(Map.get(workspace, field), tone, color, Map.get(workspace, :stale, false))
  end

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

  defp snooze_label(%{snoozed: true, snoozed_until: until}), do: DateTime.to_iso8601(until)
  defp snooze_label(_workspace), do: "-"
end

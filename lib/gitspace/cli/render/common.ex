defmodule Gitspace.CLI.Render.Common do
  @moduledoc "Shared formatting helpers for CLI text renderers."

  alias Gitspace.CLI.Output

  @change_fields [
    {"dirty", :dirty},
    {"behind", :behind},
    {"unpushed", :unpushed},
    {"unmerged", :branch_commits}
  ]

  @doc "Trust state label for a hook or task."
  def trust_label(%{executable: false}), do: "not executable"
  def trust_label(%{trusted: true}), do: "trusted"
  def trust_label(_artifact), do: "untrusted"

  @doc "Comma-separated labels, or `-` when empty."
  def labels_label([]), do: "-"
  def labels_label(labels), do: Enum.join(labels, ", ")

  @doc "Comma-separated labels, or nil when empty so optional fields are omitted."
  def optional_labels([]), do: nil
  def optional_labels(labels), do: labels_label(labels)

  @doc "Member count with owned/borrowed breakdown."
  def members_line(row) do
    "#{row.members} (#{row.owned} owned, #{row.borrowed} borrowed)"
  end

  @doc "Non-zero change counters for a row, or nil when clean/stale."
  def changes_line(row, opts \\ []) do
    if Map.get(row, :stale) do
      nil
    else
      color = Keyword.get(opts, :color, false)

      fields =
        if Keyword.get(opts, :untracked, false) do
          List.insert_at(@change_fields, 1, {"untracked", :untracked})
        else
          @change_fields
        end

      parts =
        for {label, field} <- fields,
            value = Map.get(row, field),
            is_integer(value) and value > 0,
            do: "#{label} #{Output.stat_value(value, field, color)}"

      if parts == [], do: nil, else: Enum.join(parts, " · ")
    end
  end

  @doc "Snooze expiry and optional reason, or nil when not snoozed."
  def snooze_line(row) do
    if Map.get(row, :snoozed) do
      "until #{Output.format_value(Map.get(row, :snoozed_until))}#{snooze_reason_suffix(row)}"
    end
  end

  @doc "Parenthesized snooze reason, or an empty string."
  def snooze_reason_suffix(row) do
    if Map.get(row, :snooze_reason), do: " (#{row.snooze_reason})", else: ""
  end

  @doc "First 12 characters of a commit/hook hash."
  def short_hash(nil), do: "-"
  def short_hash(hash), do: String.slice(hash, 0, 12)

  @doc "Full SHA-256 label for a hook/task hash."
  def hash_label(hash) when is_binary(hash), do: "sha256:#{hash}"
  def hash_label(_hash), do: "-"

  @doc "Display name for a project member repository."
  def repo_name(%{slug: slug}) when is_binary(slug), do: slug
  def repo_name(%{remote_key: key}) when is_binary(key), do: key
  def repo_name(_repo), do: "-"

  @doc "Human location for a project member repository."
  def repo_location(%{missing: true}), do: "(missing)"
  def repo_location(%{remote_url: url}) when is_binary(url) and url != "", do: url
  def repo_location(%{remote_url: ""}), do: "(local)"
  def repo_location(_repo), do: "(no remote)"

  @doc "Short repository label, marking missing members."
  def repo_label(%{missing: true, remote_key: key}), do: "#{key} (missing)"
  def repo_label(%{slug: slug}) when is_binary(slug), do: slug
  def repo_label(%{remote_key: key}), do: key

  @doc "Presentation map for a repository record."
  def repo_view(repo) do
    %{
      id: repo.id,
      slug: repo.slug,
      remote_url: repo.remote_url,
      remote_key: repo.remote_key,
      origin_kind: repo.origin_kind,
      alias_source: repo.alias_source,
      hash: repo.bare_path && Path.basename(repo.bare_path, ".git"),
      bare_path: repo.bare_path,
      default_branch: repo.default_branch,
      state: repo.state,
      last_fetched_at: repo.last_fetched_at,
      last_fetch_error: repo.last_fetch_error,
      inserted_at: repo.inserted_at,
      updated_at: repo.updated_at
    }
  end
end

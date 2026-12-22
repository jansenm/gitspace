defmodule Gitspace.CLI.Render.Rebase do
  @moduledoc "Text renderer for rebase summaries."

  alias Gitspace.CLI.Output

  def render(%{entries: entries, mode: mode}) do
    if entries == [] do
      IO.puts(empty_text(mode))
    else
      Enum.each(entries, fn entry ->
        IO.puts(render_entry(entry))
        IO.puts("")
      end)
    end
  end

  def empty_text(:start), do: "(no managed worktrees)"

  def empty_text(_mode), do: "(no rebase in progress)"

  def render_entry(entry) do
    fields =
      Output.optional_field("branch", Map.get(entry, :branch)) ++
        Output.optional_field("upstream", Map.get(entry, :upstream)) ++
        [{"result", result_text(entry)}] ++
        Output.optional_field("files", files_label(entry)) ++
        Output.optional_field("hint", Map.get(entry, :hint))

    Output.block("#{entry.handle}  #{entry.path}", fields)
  end

  defp files_label(entry) do
    case Map.get(entry, :files) do
      files when is_list(files) and files != [] -> Enum.join(files, ", ")
      _ -> nil
    end
  end

  def result_text(%{status: :rebased} = entry) do
    "rebased" <> commits_text(entry) <> heads_text(entry)
  end

  def result_text(%{status: :up_to_date}), do: "up to date"

  def result_text(%{status: :conflict} = entry) do
    progress =
      if is_integer(entry[:step]) and is_integer(entry[:total]),
        do: " (#{entry.step}/#{entry.total})",
        else: ""

    "conflict#{progress}"
  end

  def result_text(%{status: :aborted} = entry), do: "aborted" <> heads_text(entry)

  def result_text(%{status: :rolled_back} = entry), do: "rolled back" <> heads_text(entry)

  def result_text(%{status: :skipped, reason: reason}), do: "skipped (#{reason})"

  def result_text(%{status: :failed, error: error}), do: "failed — #{error}"

  def result_text(entry), do: inspect(entry.status)

  def commits_text(%{commits: commits}) when is_integer(commits) and commits > 0 do
    if commits == 1, do: " 1 commit", else: " #{commits} commits"
  end

  def commits_text(_entry), do: ""

  def heads_text(%{old_head: old, new_head: new}) when is_binary(old) and is_binary(new) do
    " (#{short(old)} -> #{short(new)})"
  end

  def heads_text(%{new_head: new}) when is_binary(new), do: " (-> #{short(new)})"

  def heads_text(_entry), do: ""

  def short(sha), do: String.slice(sha, 0, 7)
end

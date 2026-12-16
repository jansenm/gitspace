defmodule Gitspace.CLI.Render.Rebase do
  @moduledoc "Text renderer for rebase summaries."

  def render(%{entries: entries, mode: mode}) do
    if entries == [] do
      IO.puts(empty_text(mode))
    else
      Enum.each(entries, fn entry ->
        IO.puts("#{entry.handle}  #{entry.path}")
        render_entry(entry)
        IO.puts("")
      end)
    end
  end

  def empty_text(:start), do: "(no managed worktrees)"

  def empty_text(_mode), do: "(no rebase in progress)"

  def render_entry(entry) do
    if entry[:branch], do: IO.puts("  branch:   #{entry.branch}")
    if entry[:upstream], do: IO.puts("  upstream: #{entry.upstream}")
    IO.puts("  result:   #{result_text(entry)}")

    if entry[:files] not in [nil, []] do
      IO.puts("  files:    #{Enum.join(entry.files, ", ")}")
    end

    if entry[:hint], do: IO.puts("  hint:     #{entry.hint}")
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

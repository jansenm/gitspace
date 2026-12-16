defmodule Gitspace.Git.History do
  @moduledoc """
  Commits on the branch, outgoing to upstream and incoming from it.

  `branch_commits` is everything since the branch's base, including commits
  that have already been pushed. `outgoing` is what a push would send.
  `incoming` is what a rebase would integrate: the branch's recorded base when
  it has one, otherwise its upstream, otherwise `origin/<default>` when that
  ref exists. A branch whose configured upstream does not exist yet is
  reported as not comparable. A recorded base that no longer resolves is
  reported as not comparable instead of silently falling back to the upstream.
  """

  alias Gitspace.Git
  alias Gitspace.Git.{Refs, Status}

  @format "%H%x09%h%x09%an%x09%aI%x09%s"

  @type commit :: %{
          sha: String.t(),
          short: String.t(),
          author: String.t(),
          date: String.t(),
          subject: String.t()
        }

  @type side :: %{
          enabled: boolean(),
          base: String.t() | nil,
          total: non_neg_integer(),
          commits: [commit()],
          truncated: boolean()
        }

  @type t :: %{
          branch: String.t() | nil,
          detached: boolean(),
          upstream: String.t() | nil,
          branch_commits: side(),
          outgoing: side(),
          incoming: side()
        }

  @doc """
  Reads divergence for one checkout.

  Options: `:limit` (positive integer or nil for all), `:directions`
  (`[:outgoing, :incoming]` by default) and `:default_branch` (used for the
  branch and incoming sides when no recorded base or upstream is configured).
  """
  @spec read(Path.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def read(worktree, opts \\ []) do
    with {:ok, status} <- Status.read(worktree) do
      limit = Keyword.get(opts, :limit)
      directions = Keyword.get(opts, :directions, [:outgoing, :incoming])
      default_branch = Keyword.get(opts, :default_branch)
      upstream = Refs.upstream_ref(worktree, status)
      branch_base = branch_base(worktree, status, default_branch)

      branch_commits =
        read_side(
          worktree,
          if(branch_base, do: ["#{branch_base}..HEAD"], else: nil),
          branch_base,
          limit,
          :branch_commits in directions
        )

      outgoing =
        read_side(
          worktree,
          Refs.unpushed_range(worktree, status),
          upstream,
          limit,
          :outgoing in directions
        )

      incoming_ref = incoming_ref(worktree, status, default_branch)

      incoming =
        read_side(
          worktree,
          if(incoming_ref, do: ["HEAD..#{incoming_ref}"], else: nil),
          incoming_ref,
          limit,
          :incoming in directions
        )

      {:ok,
       %{
         branch: status.branch,
         detached: status.detached,
         upstream: upstream,
         branch_commits: branch_commits,
         outgoing: outgoing,
         incoming: incoming
       }}
    end
  end

  @doc """
  Number of commits on the branch since its base, or nil when not comparable.

  This is the cheap counter behind the `ls` column; `read/2` uses the same
  base selection but also loads commit details.
  """
  @spec branch_count(Path.t(), String.t() | nil, Status.t() | nil) ::
          non_neg_integer() | nil
  def branch_count(worktree, default_branch \\ nil, status \\ nil)

  def branch_count(_worktree, _default_branch, %Status{detached: true}), do: nil

  def branch_count(worktree, default_branch, %Status{} = status) do
    case branch_count_base(worktree, status, default_branch) do
      nil ->
        nil

      base ->
        case count_result(worktree, ["#{base}..HEAD"]) do
          {:ok, count} -> count
          :error -> nil
        end
    end
  end

  def branch_count(worktree, default_branch, nil) do
    case Status.read(worktree) do
      {:ok, status} -> branch_count(worktree, default_branch, status)
      {:error, _} -> nil
    end
  end

  # The cheap counter only needs a candidate base; `rev-list` itself validates
  # that the ref exists. This avoids separate `rev-parse` checks per checkout.
  defp branch_count_base(worktree, status, default_branch) do
    case Refs.recorded_base_name(worktree, status) do
      base when is_binary(base) ->
        base

      nil ->
        case Refs.upstream_ref(worktree, status) do
          upstream when is_binary(upstream) ->
            upstream

          _ when is_binary(default_branch) and default_branch != "" ->
            "origin/" <> default_branch

          _ ->
            nil
        end
    end
  end

  defp read_side(_worktree, _args, base, _limit, false) do
    %{enabled: false, base: base, total: 0, commits: [], truncated: false}
  end

  defp read_side(_worktree, nil, _base, _limit, true) do
    %{enabled: true, base: nil, total: 0, commits: [], truncated: false}
  end

  defp read_side(worktree, args, base, limit, true) do
    commits = log(worktree, args, limit)
    total = total(worktree, args, commits, limit)

    %{
      enabled: true,
      base: base,
      total: total,
      commits: commits,
      truncated: total > length(commits)
    }
  end

  # The branch's own commits start at the recorded base. Without one, use the
  # configured upstream when it resolves (for example origin/release/2.4),
  # and only fall back to origin/<default> for branches without an upstream.
  # A configured but not-yet-existing upstream also falls back, so a freshly
  # created branch remains comparable.
  defp branch_base(worktree, status, default_branch) do
    case Refs.recorded_base(worktree, status) do
      {:ok, base} ->
        base

      {:stale, _base} ->
        nil

      :none ->
        case Refs.upstream_ref(worktree, status) do
          upstream when is_binary(upstream) ->
            if ref_exists?(worktree, upstream) do
              upstream
            else
              default_remote_ref(worktree, default_branch)
            end

          _ ->
            default_remote_ref(worktree, default_branch)
        end
    end
  end

  defp incoming_ref(worktree, status, default_branch) do
    case Refs.rebase_base(worktree, status) do
      {:ok, ref} -> ref
      {:stale, _base} -> nil
      {:missing, _ref} -> nil
      :none -> default_remote_ref(worktree, default_branch)
    end
  end

  defp default_remote_ref(_worktree, default_branch)
       when not is_binary(default_branch) or default_branch == "",
       do: nil

  defp default_remote_ref(worktree, default_branch) do
    ref = "origin/" <> default_branch

    if ref_exists?(worktree, "refs/remotes/" <> ref), do: ref, else: nil
  end

  defp ref_exists?(worktree, ref) do
    case Git.run(["rev-parse", "--verify", "--quiet", ref <> "^{commit}"], cd: worktree) do
      {:ok, %{stdout: out}} -> String.trim(out) != ""
      {:error, _} -> false
    end
  end

  defp total(_worktree, _args, commits, nil), do: length(commits)

  defp total(worktree, args, commits, limit) do
    if length(commits) < limit do
      length(commits)
    else
      max(count(worktree, args), length(commits))
    end
  end

  defp count(worktree, args) do
    case count_result(worktree, args) do
      {:ok, count} -> count
      :error -> 0
    end
  end

  defp count_result(worktree, args) do
    case Git.run(["rev-list", "--count" | args], cd: worktree) do
      {:ok, %{stdout: out}} ->
        case Integer.parse(String.trim(out)) do
          {count, _} -> {:ok, count}
          :error -> :error
        end

      {:error, _} ->
        :error
    end
  end

  defp log(worktree, args, limit) do
    limit_args = if is_integer(limit), do: ["-n", Integer.to_string(limit)], else: []

    case Git.run(["log", "--format=#{@format}" | limit_args] ++ args, cd: worktree) do
      {:ok, %{stdout: out}} -> out |> String.split("\n", trim: true) |> Enum.flat_map(&parse/1)
      {:error, _} -> []
    end
  end

  defp parse(line) do
    case String.split(line, "\t", parts: 5) do
      [sha, short, author, date, subject] ->
        [%{sha: sha, short: short, author: author, date: date, subject: subject}]

      _ ->
        []
    end
  end
end

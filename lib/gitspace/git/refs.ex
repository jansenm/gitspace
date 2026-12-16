defmodule Gitspace.Git.Refs do
  @moduledoc "Upstream, ahead/behind and the crucial 'exists nowhere else' count."

  alias Gitspace.{Git, Layout}
  alias Gitspace.Git.{Status, Worktree}

  @type ref_info :: %{
          kind: :local_branch | :remote_branch | :tag | :commit,
          name: String.t(),
          branch: String.t() | nil,
          start: String.t(),
          sha: String.t()
        }

  @doc """
  Classifies and resolves a user-supplied ref in a mirror.

  Local branches win over remote branches, then tags, then a commit-ish. The
  returned `branch` is the local branch name a checkout would use, or `nil`
  when the ref is only usable detached.
  """
  @spec resolve(Path.t(), String.t()) :: {:ok, ref_info()} | {:error, :not_found | :invalid_ref}
  def resolve(bare, ref) when is_binary(ref) do
    ref = String.trim(ref)

    if not Layout.valid_ref?(ref) do
      {:error, :invalid_ref}
    else
      case local_info(bare, ref) do
        nil ->
          case strip_origin(ref) do
            ^ref ->
              cond do
                info = remote_info(bare, ref) -> {:ok, info}
                info = tag_info(bare, ref) -> {:ok, info}
                true -> commit_info(bare, ref)
              end

            remote_name ->
              case remote_info(bare, remote_name) do
                nil -> commit_info(bare, ref)
                info -> {:ok, info}
              end
          end

        info ->
          {:ok, info}
      end
    end
  end

  @doc "Resolves the repository's default branch, preferring the remote-tracking ref."
  @spec resolve_default(Path.t(), String.t()) ::
          {:ok, ref_info()} | {:error, :not_found | :invalid_ref}
  def resolve_default(bare, default) do
    case resolve(bare, "origin/" <> default) do
      {:ok, info} -> {:ok, info}
      {:error, :invalid_ref} -> {:error, :invalid_ref}
      {:error, :not_found} -> resolve(bare, default)
    end
  end

  @doc "True when the repository has no refs at all (a freshly initialized local repo)."
  @spec empty?(Path.t()) :: boolean()
  def empty?(bare) do
    case Git.run(["for-each-ref", "--count=1"], cd: bare) do
      {:ok, %{stdout: out}} -> String.trim(out) == ""
      _ -> false
    end
  end

  @doc "The worktree currently holding a local branch, if any."
  @spec branch_checked_out(Path.t(), String.t()) :: %Worktree{} | nil
  def branch_checked_out(bare, branch) do
    case Worktree.list(bare) do
      {:ok, entries} -> Enum.find(entries, &(&1.branch == "refs/heads/#{branch}"))
      {:error, _} -> nil
    end
  end

  @spec local_branch?(Path.t(), String.t()) :: boolean()
  def local_branch?(bare, branch), do: commit_sha(bare, "refs/heads/#{branch}") != nil

  defp local_info(bare, name) do
    case commit_sha(bare, "refs/heads/#{name}") do
      nil ->
        nil

      sha ->
        %{kind: :local_branch, name: name, branch: name, start: "refs/heads/#{name}", sha: sha}
    end
  end

  defp remote_info(bare, name) do
    case commit_sha(bare, "refs/remotes/origin/#{name}") do
      nil ->
        nil

      sha ->
        %{
          kind: :remote_branch,
          name: name,
          branch: name,
          start: "refs/remotes/origin/#{name}",
          sha: sha
        }
    end
  end

  defp tag_info(bare, name) do
    case commit_sha(bare, "refs/tags/#{name}") do
      nil ->
        nil

      sha ->
        %{kind: :tag, name: name, branch: nil, start: "refs/tags/#{name}", sha: sha}
    end
  end

  defp commit_info(bare, ref) do
    case commit_sha(bare, ref) do
      nil -> {:error, :not_found}
      sha -> {:ok, %{kind: :commit, name: ref, branch: nil, start: sha, sha: sha}}
    end
  end

  defp commit_sha(bare, rev) do
    case Git.run(["rev-parse", "--verify", "--quiet", rev <> "^{commit}"], cd: bare) do
      {:ok, %{stdout: out}} ->
        case String.trim(out) do
          "" -> nil
          sha -> sha
        end

      {:error, _} ->
        nil
    end
  end

  defp strip_origin("origin/" <> rest), do: rest
  defp strip_origin(ref), do: ref

  @spec upstream(Path.t()) :: {:ok, String.t()} | :none
  def upstream(worktree) do
    args = ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]

    case Git.run(args, cd: worktree) do
      {:ok, %{stdout: out}} ->
        case String.trim(out) do
          "" -> :none
          ref -> {:ok, ref}
        end

      {:error, _} ->
        :none
    end
  end

  @doc """
  The configured upstream of a checkout, or nil.

  A branch can be configured to push to a same-named branch that does not
  exist on the remote yet (done when a topic branch is created). `git status`
  still reports that upstream, but `@{u}` and `upstream..HEAD` cannot be
  resolved until the first push or fetch. Treat such an upstream as absent so
  the unpushed count falls back to "not on any remote or tag".
  """
  @spec upstream_ref(Path.t(), %Status{}) :: String.t() | nil
  def upstream_ref(_worktree, %Status{detached: true}), do: nil

  def upstream_ref(_worktree, %Status{upstream: upstream} = status)
      when is_binary(upstream) do
    # A configured upstream whose remote-tracking ref does not exist yet has no
    # ahead/behind line. Treat it as absent without spawning git.
    if is_nil(status.ahead) and is_nil(status.behind), do: nil, else: upstream
  end

  def upstream_ref(_worktree, %Status{}), do: nil

  @doc """
  The ref a rebase should use.

  A branch derived by gitspace records the ref it was split from in
  `branch.<name>.gitspace-base`. Rebasing onto that base is what users expect:
  the push target (`branch.<name>.merge`) is the same-named remote branch and
  is the wrong side to integrate, even after it exists. Branches without a
  recorded base fall back to their configured upstream.

  Returns `{:stale, ref}` when a recorded base no longer resolves; callers must
  not silently fall back to a different ref in that case. With
  `upstream: true` the recorded base is ignored and the configured upstream is
  used explicitly.

  Returns `{:missing, ref}` when the configured upstream does not exist yet, so
  callers can treat a not-yet-pushed branch as having nothing to integrate.
  """
  @spec rebase_base(Path.t(), %Status{}, keyword()) ::
          {:ok, String.t()} | {:stale, String.t()} | {:missing, String.t()} | :none
  def rebase_base(worktree, %Status{} = status, opts \\ []) do
    recorded =
      case recorded_base(worktree, status) do
        {:ok, base} ->
          {:ok, base}

        {:stale, base} ->
          if opts[:upstream], do: :none, else: {:stale, base}

        :none ->
          :none
      end

    case recorded do
      {:ok, base} ->
        {:ok, base}

      {:stale, base} ->
        {:stale, base}

      :none ->
        case upstream_ref(worktree, status) do
          nil ->
            if is_binary(status.upstream), do: {:missing, status.upstream}, else: :none

          upstream ->
            {:ok, upstream}
        end
    end
  end

  @doc """
  The rebase base recorded on the current branch, without a fallback.

  Returns `{:stale, ref}` when the configured base no longer resolves.
  """
  @spec recorded_base(Path.t(), %Status{}) :: {:ok, String.t()} | {:stale, String.t()} | :none
  def recorded_base(worktree, %Status{} = status) do
    case recorded_base_name(worktree, status) do
      nil -> :none
      base -> if commit_sha(worktree, base), do: {:ok, base}, else: {:stale, base}
    end
  end

  @doc """
  The configured recorded base name without resolving it.

  Callers that immediately pass the base to a git range can let git validate
  it instead of spending an extra `rev-parse` process.
  """
  @spec recorded_base_name(Path.t(), %Status{}) :: String.t() | nil
  def recorded_base_name(worktree, %Status{branch: branch}) when is_binary(branch) do
    branch_config(worktree, branch, "gitspace-base")
  end

  def recorded_base_name(_worktree, _status), do: nil

  @doc "Records the ref a branch should rebase onto."
  @spec set_recorded_base(Path.t(), String.t(), String.t()) :: :ok | {:error, Git.result()}
  def set_recorded_base(worktree, branch, ref) do
    case Git.run(["config", "branch.#{branch}.gitspace-base", ref], cd: worktree) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  @doc "Removes a recorded rebase base. A missing key is not an error."
  @spec clear_recorded_base(Path.t(), String.t()) :: :ok | {:error, Git.result()}
  def clear_recorded_base(worktree, branch) do
    case Git.run(["config", "--unset", "branch.#{branch}.gitspace-base"], cd: worktree) do
      {:ok, _} -> :ok
      {:error, %{exit: 5}} -> :ok
      {:error, _} = error -> error
    end
  end

  defp branch_config(worktree, branch, key) do
    case Git.run(["config", "--get", "branch.#{branch}.#{key}"], cd: worktree) do
      {:ok, %{stdout: out}} ->
        case String.trim(out) do
          "" -> nil
          value -> value
        end

      {:error, _} ->
        nil
    end
  end

  @doc """
  Revision arguments for commits that exist only here.

  - with an upstream: ahead of the upstream
  - a local branch without upstream: commits not on any remote or tag
  - detached HEAD: commits not reachable from any branch, remote or tag
  """
  @spec unpushed_range(Path.t(), %Status{}) :: [String.t()]
  def unpushed_range(worktree, %Status{} = status) do
    cond do
      status.detached ->
        ["HEAD", "--not", "--branches", "--remotes", "--tags"]

      upstream = upstream_ref(worktree, status) ->
        ["#{upstream}..HEAD"]

      true ->
        ["HEAD", "--not", "--remotes", "--tags"]
    end
  end

  @doc """
  Number of commits that would be lost if this checkout were removed.

  Uses `unpushed_range/2`, so the count and the displayed commit list always
  agree.
  """
  @spec unpushed(Path.t(), %Status{}, keyword()) :: non_neg_integer()
  def unpushed(worktree, %Status{} = status, opts \\ []) do
    if Keyword.get(opts, :remote, true) == false do
      0
    else
      count(unpushed_range(worktree, status), worktree)
    end
  end

  defp count(args, worktree) do
    case Git.run(["rev-list", "--count" | args], cd: worktree) do
      {:ok, %{stdout: out}} ->
        case Integer.parse(String.trim(out)) do
          {n, _} -> n
          :error -> 0
        end

      {:error, _} ->
        0
    end
  end
end

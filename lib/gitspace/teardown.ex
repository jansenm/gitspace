defmodule Gitspace.Teardown do
  @moduledoc """
  Safe removal of workspace members and whole workspaces.

  Owned members are removed as git worktrees. Borrowed members are only
  unlinked. Risky owned members are refused unless `--force` is given; force
  anchors HEAD, saves the tracked diff and untracked files under `<data>/trash`,
  and only then removes the worktree. Branches are kept unless `delete_branch`
  is requested; deletion is limited to branches whose commits are reachable
  elsewhere, never the default branch and never a branch checked out in another
  worktree. With `force`, a branch with commits that exist only here is anchored
  under `refs/gitspace/keep/branch/…` before it is deleted.

  When the last member is gone the workspace's env files are removed and its
  topic directory is pruned if nothing else remains. A project directory that
  holds only its marker is removed too; the project definition stays.
  """

  import Ecto.Query

  alias Gitspace.{
    AtomicFile,
    Config,
    Error,
    Marker,
    Projects,
    Prune,
    Repo,
    Safety,
    TeardownJournal,
    Workspaces
  }

  alias Gitspace.Git.Worktree
  alias Gitspace.Index.{Checkout, Repository, Workspace, WorkspaceMember}

  @type target :: map()
  @type plan :: %{
          workspace: Workspace.t(),
          workspace_dir: Path.t(),
          targets: [target()],
          risky: [target()],
          branches: [%{repo: String.t(), name: String.t(), reason: String.t() | nil}],
          delete_branches: [%{repo: String.t(), name: String.t(), forced: boolean()}],
          member: String.t() | nil
        }

  @spec plan(Config.t(), Workspace.t(), keyword()) :: {:ok, plan()} | {:error, Error.t()}
  def plan(%Config{} = config, %Workspace{} = workspace, opts \\ []) do
    with {:ok, members} <- select_members(workspace, opts[:member]),
         {:ok, workspace_dir} <- workspace_dir(workspace),
         {:ok, targets} <- plan_targets(config, workspace, workspace_dir, members) do
      targets = Enum.map(targets, &decide_branch(&1, opts))

      {:ok,
       %{
         workspace: workspace,
         workspace_dir: workspace_dir,
         targets: targets,
         risky: Enum.filter(targets, &risky?/1),
         branches: branch_hints(targets),
         delete_branches: branch_deletions(targets),
         member: opts[:member]
       }}
    end
  end

  @spec execute(Config.t(), plan(), keyword()) ::
          {:ok, map()} | {:partial, map(), [map()]} | {:error, Error.t()}
  def execute(%Config{} = config, plan, opts \\ []) do
    force = !!opts[:force]
    dry_run = !!opts[:dry_run]

    if dry_run do
      planned =
        Enum.map(plan.targets, fn target ->
          target_result(
            target,
            if(target.ownership == "borrowed", do: "would unlink", else: "would remove"),
            nil
          )
        end)

      {:ok, result(plan, planned, [], true, false, false, plan.delete_branches)}
    else
      with :ok <- refuse_risky(plan, force) do
        plan = %{plan | targets: merge_journal_targets(config, plan.workspace, plan.targets)}

        case TeardownJournal.save(config, plan.workspace, plan.targets) do
          :ok ->
            case archive_risky(config, plan, force) do
              {:ok, archives} ->
                {removed, failures, deleted} = remove_targets(config, plan, force, archives)

                case finalize(config, plan, removed, failures, deleted) do
                  {:error, _error} = error ->
                    error

                  result ->
                    TeardownJournal.clear(config, plan.workspace.id)
                    result
                end

              {:error, error} ->
                {:error, error}
            end

          {:error, error} ->
            {:error, error}
        end
      end
    end
  end

  defp merge_journal_targets(config, workspace, targets) do
    case TeardownJournal.load(config, workspace.id) do
      nil ->
        targets

      %{"targets" => raw_targets} ->
        existing = MapSet.new(targets, & &1.member.id)

        resumed =
          raw_targets
          |> Enum.map(&TeardownJournal.decode_target/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.reject(&MapSet.member?(existing, &1.member_id))
          |> Enum.map(&resume_target/1)

        targets ++ resumed
    end
  end

  defp resume_target(decoded) do
    repo =
      case decoded.repo_id && Repo.get(Repository, decoded.repo_id) do
        %Repository{} = repo ->
          repo

        _ ->
          %{
            id: decoded.repo_id,
            slug: decoded.repo,
            bare_path: decoded.bare_path,
            default_branch: nil
          }
      end

    %{
      member: %{id: decoded.member_id},
      name: decoded.name,
      repo: repo,
      checkout: %{id: decoded.checkout_id, path: decoded.path, branch: decoded.branch},
      ownership: decoded.ownership,
      path: decoded.path,
      branch: decoded.branch,
      head: nil,
      present?: File.exists?(decoded.path),
      risk: nil,
      risk_error: nil,
      action: if(decoded.ownership == "borrowed", do: :unlink, else: :remove),
      archive: nil,
      branch_action: decode_branch_action(decoded.branch_action),
      branch_reason: nil
    }
  end

  defp decode_branch_action("delete"), do: :delete
  defp decode_branch_action("force_delete"), do: :force_delete
  defp decode_branch_action(_), do: :keep

  @spec remove(Config.t(), Workspace.t(), keyword()) ::
          {:ok, map()} | {:partial, map(), [map()]} | {:error, Error.t()}
  def remove(%Config{} = config, %Workspace{} = workspace, opts \\ []) do
    with {:ok, plan} <- plan(config, workspace, opts) do
      execute(config, plan, opts)
    end
  end

  @spec risky?(target()) :: boolean()
  def risky?(target) do
    target.risk_error != nil or (target.risk != nil and target.risk.at_risk)
  end

  @spec risky_error(plan()) :: Error.t()
  def risky_error(plan) do
    members =
      Enum.map(plan.risky, fn target ->
        %{
          member: target.name,
          repo: target.repo.slug,
          path: target.path,
          reasons: risk_reasons(target)
        }
      end)

    names = Enum.map_join(members, ", ", & &1.member)

    Error.new(:refused, "workspace has risky members: #{names}",
      hint: "re-run with --force to archive their work under <data>/trash and remove them",
      details: %{members: members}
    )
  end

  defp select_members(workspace, nil), do: {:ok, workspace.members}

  defp select_members(workspace, member_name) do
    case Enum.find(workspace.members, &member_matches?(&1, member_name)) do
      nil ->
        handles =
          Enum.map_join(workspace.members, ", ", fn member ->
            "#{workspace.name}:#{member.name || member.checkout.repository.slug}"
          end)

        {:error,
         Error.new(:not_found, "member not found in #{workspace.name}: #{member_name}",
           hint: "members: #{handles}"
         )}

      member ->
        {:ok, [member]}
    end
  end

  defp member_matches?(member, name) do
    repo = member.checkout.repository

    member.name == name or repo.slug == name or
      (member.checkout.path && Path.basename(member.checkout.path) == name)
  end

  defp workspace_dir(workspace) do
    case workspace.marker_path do
      nil ->
        {:error,
         Error.new(:error, "workspace #{workspace.name} has no marker path",
           hint: "run `gitspace doctor reindex`"
         )}

      marker ->
        {:ok, Path.dirname(marker)}
    end
  end

  defp plan_targets(_config, workspace, workspace_dir, members) do
    members
    |> Enum.reduce_while({:ok, []}, fn member, {:ok, acc} ->
      case plan_target(workspace, workspace_dir, member) do
        {:ok, target} -> {:cont, {:ok, [target | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, targets} -> {:ok, Enum.reverse(targets)}
      error -> error
    end
  end

  defp plan_target(workspace, workspace_dir, member) do
    checkout = member.checkout
    repo = checkout.repository
    path = Path.expand(checkout.path)

    base = %{
      member: member,
      name: member.name || repo.slug,
      repo: repo,
      checkout: checkout,
      ownership: member.ownership,
      path: path,
      branch: checkout.branch,
      head: checkout.head_sha,
      present?: File.exists?(path),
      risk: nil,
      risk_error: nil,
      action: if(member.ownership == "borrowed", do: :unlink, else: :remove),
      archive: nil,
      branch_action: :keep,
      branch_reason: nil
    }

    cond do
      member.ownership == "borrowed" ->
        {:ok, base}

      not within?(path, workspace_dir) ->
        {:error,
         Error.new(:refused, "owned member escapes its workspace: #{path}",
           hint: "run `gitspace doctor` before removing"
         )}

      other_workspaces(member.checkout.id, workspace.id) != [] ->
        names = other_workspaces(member.checkout.id, workspace.id)

        {:error,
         Error.new(:refused, "checkout is also used by: #{Enum.join(names, ", ")}",
           hint: "remove the other workspace memberships first"
         )}

      true ->
        case File.lstat(path) do
          {:ok, %File.Stat{type: :directory}} ->
            case Safety.detect(path, remote: repo.origin_kind != "local") do
              {:ok, risk} -> {:ok, %{base | risk: risk}}
              {:error, reason} -> {:ok, %{base | risk_error: reason}}
            end

          {:ok, %File.Stat{type: :symlink}} ->
            {:ok, %{base | risk_error: :symlink}}

          {:ok, _stat} ->
            {:ok, %{base | risk_error: :not_a_directory}}

          {:error, :enoent} ->
            {:ok, %{base | present?: false}}

          {:error, reason} ->
            {:ok, %{base | risk_error: reason}}
        end
    end
  end

  defp branch_hints(targets) do
    targets
    |> Enum.map(&branch_hint/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(&{&1.repo, &1.name})
    |> Enum.sort_by(&{&1.repo, &1.name})
  end

  defp branch_hint(%{ownership: "owned", branch_action: :keep} = target) do
    cond do
      detached?(target) ->
        nil

      branch = live_branch(target) ->
        base = %{repo: target.repo.slug, name: branch}
        if target.branch_reason, do: Map.put(base, :reason, target.branch_reason), else: base

      true ->
        nil
    end
  end

  defp branch_hint(_target), do: nil

  defp detached?(%{risk: %{detached: detached}}), do: detached
  defp detached?(target), do: target.checkout.detached

  defp live_branch(target) do
    case target.risk do
      %{branch: branch} when is_binary(branch) -> branch
      _ -> target.checkout.branch
    end
  end

  defp branch_deletions(targets) do
    targets
    |> Enum.flat_map(fn
      %{branch_action: action} = target when action in [:delete, :force_delete] ->
        [
          %{
            repo: target.repo.slug,
            name: live_branch(target),
            forced: action == :force_delete
          }
        ]

      _ ->
        []
    end)
    |> Enum.uniq_by(&{&1.repo, &1.name})
    |> Enum.sort_by(&{&1.repo, &1.name})
  end

  defp decide_branch(%{ownership: "owned"} = target, opts) do
    branch = live_branch(target)

    cond do
      detached?(target) or is_nil(branch) ->
        target

      !opts[:delete_branch] ->
        target

      branch == target.repo.default_branch ->
        keep_branch(target, "default branch")

      path = other_worktree(target) ->
        keep_branch(target, "checked out in #{path}")

      is_nil(target.repo.bare_path) or not File.dir?(target.repo.bare_path) ->
        keep_branch(target, "no mirror to inspect")

      reachable_elsewhere?(target) ->
        %{target | branch_action: :delete, branch_reason: nil}

      opts[:force] ->
        %{target | branch_action: :force_delete, branch_reason: "forced"}

      true ->
        keep_branch(target, "has commits that exist only here")
    end
  end

  defp decide_branch(target, _opts), do: target

  defp keep_branch(target, reason), do: %{target | branch_action: :keep, branch_reason: reason}

  defp other_worktree(%{repo: %{bare_path: bare}, branch: branch, path: path})
       when is_binary(bare) and is_binary(branch) do
    case Worktree.list(bare) do
      {:ok, entries} ->
        expected = Path.expand(path)

        Enum.find_value(entries, fn entry ->
          if entry.branch == "refs/heads/#{branch}" and
               entry.prunable != true and
               Path.expand(entry.path) != expected,
             do: entry.path
        end)

      {:error, _} ->
        nil
    end
  end

  defp other_worktree(_target), do: nil

  # Deleting a branch is only safe when its tip is already reachable from a
  # remote-tracking ref, a tag, or another local branch. Otherwise the branch
  # is the only copy and is kept.
  defp reachable_elsewhere?(target) do
    bare = target.repo.bare_path

    with true <- is_binary(bare) and File.dir?(bare),
         sha when is_binary(sha) <- branch_sha(bare, live_branch(target)),
         {:ok, %{stdout: out}} <-
           Gitspace.Git.run(["rev-list", "--count", sha, "--not", "--remotes", "--tags"],
             cd: bare
           ) do
      String.trim(out) == "0" or other_local_branch?(bare, live_branch(target), sha)
    else
      _ -> false
    end
  end

  defp other_local_branch?(bare, branch, sha) do
    case Gitspace.Git.run(["branch", "--contains", sha, "--format=%(refname:short)"], cd: bare) do
      {:ok, %{stdout: out}} ->
        out
        |> String.split("\n", trim: true)
        |> Enum.any?(&(&1 != branch))

      {:error, _} ->
        false
    end
  end

  defp branch_sha(bare, branch) do
    case Gitspace.Git.run(["rev-parse", "--verify", "--quiet", "refs/heads/#{branch}"], cd: bare) do
      {:ok, %{stdout: out}} ->
        case String.trim(out) do
          "" -> nil
          sha -> sha
        end

      {:error, _} ->
        nil
    end
  end

  defp other_workspaces(checkout_id, workspace_id) do
    from(m in WorkspaceMember,
      join: w in assoc(m, :workspace),
      where: m.checkout_id == ^checkout_id,
      where: m.workspace_id != ^workspace_id,
      where: w.state == "active",
      select: w.name
    )
    |> Repo.all()
  end

  defp refuse_risky(_plan, true), do: :ok
  defp refuse_risky(%{risky: []}, _force), do: :ok
  defp refuse_risky(plan, false), do: {:error, risky_error(plan)}

  defp archive_risky(_config, %{risky: []}, _force), do: {:ok, %{}}
  defp archive_risky(_config, _plan, false), do: {:ok, %{}}

  defp archive_risky(config, plan, true) do
    Enum.reduce_while(plan.risky, {:ok, %{}}, fn target, {:ok, acc} ->
      case archive_target(config, plan.workspace, target) do
        {:ok, path} -> {:cont, {:ok, Map.put(acc, target.member.id, path)}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp archive_target(config, workspace, target) do
    cond do
      target.risk_error != nil ->
        {:error,
         Error.new(
           :refused,
           "cannot inspect #{target.path}: #{format_reason(target.risk_error)}",
           hint: "remove this member manually after checking its contents"
         )}

      is_nil(target.risk) or not target.risk.at_risk ->
        {:ok, nil}

      is_nil(target.repo.bare_path) or not File.dir?(target.repo.bare_path) ->
        {:error,
         Error.new(:refused, "mirror for #{target.repo.slug} is missing",
           hint: "cannot anchor the checkout safely"
         )}

      true ->
        trash = trash_dir(config, workspace, target)

        try do
          File.mkdir_p!(trash)

          {:ok, keep_ref, sha} =
            Safety.keep!(target.repo.bare_path, target.path, "#{workspace.name}-#{target.name}")

          write_patch!(target.path, trash)
          write_untracked!(target.path, trash)

          File.write!(
            Path.join(trash, "info.json"),
            Jason.encode!(
              %{
                workspace: workspace.name,
                member: target.name,
                repo: target.repo.slug,
                path: target.path,
                branch: target.branch,
                head: sha,
                keep_ref: keep_ref,
                archived_at: DateTime.utc_now() |> DateTime.to_iso8601()
              },
              pretty: true
            ) <> "\n"
          )

          {:ok, trash}
        rescue
          error ->
            {:error,
             Error.new(:error, "cannot archive #{target.path}: #{Exception.message(error)}",
               hint: "nothing was removed"
             )}
        end
    end
  end

  defp trash_dir(config, workspace, target) do
    stamp =
      DateTime.utc_now()
      |> DateTime.to_iso8601()
      |> String.replace([":", "."], "-")

    Path.join([
      config.data_dir,
      "trash",
      sanitize(workspace.name),
      sanitize(target.name),
      stamp
    ])
  end

  defp write_patch!(worktree, trash) do
    case Gitspace.Git.run(["diff", "--binary", "HEAD"], cd: worktree) do
      {:ok, %{stdout: ""}} -> :ok
      {:ok, %{stdout: patch}} -> File.write!(Path.join(trash, "tracked.patch"), patch)
      {:error, result} -> raise "git diff failed: #{result.stderr}"
    end
  end

  defp write_untracked!(worktree, trash) do
    case Safety.untracked(worktree) do
      {:ok, []} ->
        :ok

      {:ok, paths} ->
        :ok = Safety.archive_untracked!(worktree, Path.join(trash, "untracked.tar.gz"), paths)
        :ok

      {:error, result} ->
        raise "git status failed: #{inspect(result)}"
    end
  end

  defp remove_targets(config, plan, force, archives) do
    Enum.reduce(plan.targets, {[], [], []}, fn target, {removed, failures, deleted} ->
      case remove_target(
             config,
             plan,
             target,
             force,
             Map.get(archives, target.member.id)
           ) do
        {:ok, result, branch} ->
          {[result | removed], failures, prepend_branch(branch, deleted)}

        {:error, error} ->
          {removed, [failure(target, error) | failures], deleted}
      end
    end)
    |> then(fn {removed, failures, deleted} ->
      {Enum.reverse(removed), Enum.reverse(failures), Enum.reverse(deleted)}
    end)
  end

  defp prepend_branch(nil, deleted), do: deleted
  defp prepend_branch(branch, deleted), do: [branch | deleted]

  defp remove_target(_config, plan, %{ownership: "borrowed"} = target, _force, _archive) do
    with :ok <- remove_borrowed_link(plan.workspace_dir, target),
         :ok <- delete_membership(target.member) do
      {:ok, target_result(target, "unlinked", nil), nil}
    end
  end

  defp remove_target(_config, _plan, target, force, archive) do
    result =
      if target.present? and File.dir?(target.path) do
        case Worktree.remove(target.repo.bare_path, target.path, force: force or risky?(target)) do
          {:ok, _} -> :ok
          {:error, git_result} -> {:error, worktree_error(target, git_result)}
        end
      else
        :ok
      end

    with :ok <- result,
         :ok <- delete_membership(target.member),
         :ok <- delete_checkout(target),
         {:ok, deleted} <- delete_target_branch(target) do
      {:ok, target_result(target, "removed", archive), deleted}
    end
  end

  defp delete_target_branch(%{branch_action: action} = target)
       when action in [:delete, :force_delete] do
    branch = live_branch(target)
    bare = target.repo.bare_path

    cond do
      is_nil(branch) or is_nil(bare) or not File.dir?(bare) ->
        {:ok, nil}

      true ->
        # A worktree directory may already be gone while its administrative
        # entry still claims the branch. Git then refuses `branch -D`. Prune
        # only stale entries; live worktrees are unaffected and still block.
        case Worktree.prune(bare) do
          {:error, result} ->
            {:error,
             Error.new(:error, "cannot prune stale worktree entries in #{bare}",
               hint: String.trim(result.stderr),
               details: %{path: bare, branch: branch}
             )}

          {:ok, _} ->
            cond do
              path = other_worktree(target) ->
                {:error,
                 Error.new(:conflict, "branch #{branch} is checked out in #{path}",
                   hint: "remove that worktree before deleting the branch"
                 )}

              is_nil(branch_sha(bare, branch)) ->
                {:ok, nil}

              true ->
                with {:ok, keep_ref} <- maybe_anchor(action, bare, target) do
                  case Gitspace.Git.run(["branch", "-D", branch], cd: bare) do
                    {:ok, _} ->
                      {:ok,
                       %{
                         repo: target.repo.slug,
                         name: branch,
                         forced: action == :force_delete,
                         keep_ref: keep_ref
                       }}

                    {:error, result} ->
                      {:error,
                       Error.new(
                         :error,
                         "cannot delete branch #{target.repo.slug}:#{branch}; branch kept",
                         hint:
                           String.trim(result.stderr) <>
                             "; workspace removal continues and the branch remains available",
                         details: %{path: bare, branch: branch, branch_kept: true}
                       )}
                  end
                end
            end
        end
    end
  end

  defp delete_target_branch(_target), do: {:ok, nil}

  defp maybe_anchor(:force_delete, bare, target), do: anchor_branch(bare, target)
  defp maybe_anchor(_action, _bare, _target), do: {:ok, nil}

  defp anchor_branch(bare, target) do
    branch = live_branch(target)

    case branch_sha(bare, branch) do
      nil ->
        {:ok, nil}

      sha ->
        ref =
          "refs/gitspace/keep/branch/" <>
            sanitize(target.repo.slug) <>
            "/" <> sanitize(branch) <> "/" <> Safety.unique_suffix()

        try do
          :ok = Safety.anchor!(bare, ref, sha)
          {:ok, ref}
        rescue
          error ->
            {:error,
             Error.new(:error, "cannot anchor #{target.repo.slug}:#{branch} before deleting it",
               hint: Exception.message(error),
               details: %{path: bare, branch: branch}
             )}
        end
    end
  end

  defp remove_borrowed_link(dir, target) do
    link = Path.join(dir, target.name)
    expected = Path.expand(target.checkout.path)

    case File.lstat(link) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :symlink}} ->
        case File.read_link(link) do
          {:ok, current} ->
            if Path.expand(current, dir) == expected do
              case File.rm(link) do
                :ok ->
                  :ok

                {:error, reason} ->
                  {:error,
                   Error.new(:error, "cannot remove borrowed link #{link}",
                     hint: :file.format_error(reason) |> to_string()
                   )}
              end
            else
              {:error,
               Error.new(:conflict, "borrowed link points elsewhere: #{link}",
                 hint: "move it aside before removing the member",
                 details: %{link: link, expected: expected, current: current}
               )}
            end

          {:error, reason} ->
            {:error,
             Error.new(:error, "cannot read borrowed link #{link}",
               hint: :file.format_error(reason) |> to_string()
             )}
        end

      {:ok, _stat} ->
        {:error,
         Error.new(:conflict, "borrowed member path is not a symlink: #{link}",
           hint: "move it aside before removing the member"
         )}
    end
  end

  defp delete_membership(member) do
    Repo.delete_all(from(m in WorkspaceMember, where: m.id == ^member.id))
    :ok
  end

  defp delete_checkout(%{ownership: "owned", checkout: checkout}) do
    remaining =
      Repo.aggregate(from(m in WorkspaceMember, where: m.checkout_id == ^checkout.id), :count)

    if remaining == 0 do
      Repo.delete_all(from(c in Checkout, where: c.id == ^checkout.id))
    end

    :ok
  end

  defp delete_checkout(_target), do: :ok

  defp finalize(config, plan, removed, failures, deleted) do
    workspace = plan.workspace

    remaining =
      from(m in WorkspaceMember,
        where: m.workspace_id == ^workspace.id,
        preload: [checkout: :repository]
      )
      |> Repo.all()

    result =
      if remaining == [] do
        tombstone_workspace(
          config,
          workspace,
          plan.workspace_dir,
          removed,
          failures,
          plan.branches,
          deleted
        )
      else
        rewrite_workspace(
          config,
          workspace,
          plan.workspace_dir,
          remaining,
          removed,
          failures,
          plan.branches,
          deleted
        )
      end

    case result do
      {:ok, result} when failures == [] ->
        {:ok, result}

      {:ok, result} ->
        {:partial, result, failures}

      {:error, error} when removed == [] ->
        {:error, error}

      {:error, error} ->
        {:partial, result(plan, removed, failures, false, false, false, deleted),
         failures ++ [failure(%{repo: workspace.name, ownership: "workspace"}, error)]}
    end
  end

  defp tombstone_workspace(config, workspace, dir, removed, failures, branches, deleted) do
    trash = workspace_trash_dir(config, workspace)

    with :ok <- archive_workspace_files(dir, trash),
         :ok <- archive_workspace_marker(dir, trash),
         {:ok, workspace} <- mark_workspace_torn_down(workspace) do
      files_removed = Prune.remove_workspace_files(dir)
      directory_removed = Prune.empty_parents(dir, Path.dirname(dir)) != []
      {project_removed, project_path} = remove_empty_project_dir(config, workspace)

      {:ok,
       result(
         empty_plan(workspace, dir, branches),
         removed,
         failures,
         false,
         true,
         directory_removed,
         deleted
       )
       |> Map.merge(%{
         files_removed: files_removed,
         project_directory_removed: project_removed,
         project_path: project_path
       })}
    end
  end

  defp archive_workspace_marker(dir, trash) do
    marker_path = Path.join(dir, Marker.marker_filename())

    case File.read(marker_path) do
      {:ok, body} ->
        backup = Path.join(trash, Marker.marker_filename())

        with :ok <- AtomicFile.write(backup, body),
             :ok <- remove_marker(marker_path) do
          :ok
        else
          {:error, reason} ->
            {:error,
             Error.new(:error, "cannot archive workspace marker #{marker_path}",
               hint: :file.format_error(reason) |> to_string(),
               details: %{path: marker_path}
             )}
        end

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot read workspace marker #{marker_path}",
           hint: :file.format_error(reason) |> to_string(),
           details: %{path: marker_path}
         )}
    end
  end

  defp archive_workspace_files(dir, trash) do
    Enum.reduce_while(Prune.workspace_files(), :ok, fn name, :ok ->
      path = Path.join(dir, name)

      case File.lstat(path) do
        {:error, :enoent} ->
          {:cont, :ok}

        {:ok, %File.Stat{type: :regular, mode: mode}} ->
          with {:ok, body} <- File.read(path),
               :ok <-
                 AtomicFile.write(Path.join(trash, name), body, mode: Bitwise.band(mode, 0o777)) do
            {:cont, :ok}
          else
            {:error, reason} ->
              {:halt, archive_file_error(path, reason)}
          end

        {:ok, %File.Stat{type: :symlink}} ->
          with {:ok, target} <- File.read_link(path),
               :ok <- AtomicFile.write(Path.join(trash, name <> ".symlink"), target) do
            {:cont, :ok}
          else
            {:error, reason} ->
              {:halt, archive_file_error(path, reason)}
          end

        {:ok, _stat} ->
          {:cont, :ok}

        {:error, reason} ->
          {:halt, archive_file_error(path, reason)}
      end
    end)
  end

  defp archive_file_error(path, reason) do
    {:error,
     Error.new(:error, "cannot archive workspace file #{path}",
       hint: :file.format_error(reason) |> to_string(),
       details: %{path: path}
     )}
  end

  defp remove_marker(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp workspace_trash_dir(config, workspace) do
    stamp =
      DateTime.utc_now()
      |> DateTime.to_iso8601()
      |> String.replace([":", "."], "-")

    Path.join([config.data_dir, "trash", "workspaces", sanitize(workspace.name), stamp])
  end

  defp mark_workspace_torn_down(workspace) do
    workspace
    |> Ecto.Changeset.change(%{state: "torn_down", torn_down_at: DateTime.utc_now()})
    |> Repo.update()
    |> case do
      {:ok, workspace} ->
        {:ok, workspace}

      {:error, changeset} ->
        {:error,
         Error.new(:conflict, "cannot mark workspace torn down",
           details: %{errors: Ecto.Changeset.traverse_errors(changeset, fn {msg, _} -> msg end)}
         )}
    end
  end

  defp rewrite_workspace(config, workspace, dir, remaining, removed, failures, branches, deleted) do
    marker = marker(workspace, dir, remaining)

    try do
      Marker.write!(dir, marker)

      case Workspaces.recover(config, dir, marker) do
        {:ok, _members, []} ->
          {:ok,
           result(
             empty_plan(workspace, dir, branches),
             removed,
             failures,
             false,
             false,
             false,
             deleted
           )}

        {:ok, _members, issues} ->
          {:error,
           Error.new(:partial, "workspace marker written but indexing was incomplete",
             details: %{issues: issues}
           )}

        {:error, error} ->
          {:error, error}
      end
    rescue
      error ->
        {:error,
         Error.new(:error, "cannot rewrite workspace marker: #{Exception.message(error)}",
           hint: "the removed checkouts are gone; run `gitspace doctor reindex`"
         )}
    end
  end

  defp marker(workspace, dir, remaining) do
    {project, topic} = Workspaces.parts(workspace)

    Marker.build(workspace.name,
      project: project,
      topic: topic,
      description: workspace.description,
      labels: Enum.map(workspace.labels, & &1.label),
      snoozed_at: workspace.snoozed_at && DateTime.to_iso8601(workspace.snoozed_at),
      snoozed_until: workspace.snoozed_until && DateTime.to_iso8601(workspace.snoozed_until),
      snooze_reason: workspace.snooze_reason,
      created_at:
        (workspace.inserted_at && DateTime.to_iso8601(workspace.inserted_at)) ||
          DateTime.utc_now() |> DateTime.to_iso8601(),
      members: Enum.map(remaining, &marker_member(&1, dir))
    )
  end

  defp marker_member(member, dir) do
    checkout = member.checkout
    repo = checkout.repository

    base = %{
      "repo" => repo.slug,
      "remote_key" => repo.remote_key,
      "name" => member.name || repo.slug,
      "ownership" => member.ownership,
      "branch" => checkout.branch,
      "ref" => checkout.branch || checkout.head_sha,
      "head" => checkout.head_sha
    }

    case member.ownership do
      "owned" ->
        Map.put(base, "rel_path", Path.relative_to(checkout.path, dir))

      _ ->
        Map.put(base, "path", checkout.path)
    end
  end

  defp empty_plan(workspace, dir, branches) do
    %{
      workspace: workspace,
      workspace_dir: dir,
      targets: [],
      risky: [],
      branches: branches,
      delete_branches: [],
      member: nil
    }
  end

  @spec result(plan(), list(), list(), boolean(), boolean(), boolean(), list()) :: map()
  defp result(plan, removed, failures, dry_run, tombstoned, directory_removed, deleted) do
    workspace = plan.workspace
    {project, topic} = Workspaces.parts(workspace)
    dir = plan.workspace_dir

    %{
      project: project,
      topic: topic,
      workspace: workspace.name,
      path: dir,
      marker_path: Path.join(dir, Marker.marker_filename()),
      member: plan.member,
      dry_run: dry_run,
      tombstoned: tombstoned,
      directory_removed: directory_removed,
      directory_kept: tombstoned and not directory_removed and File.dir?(dir),
      files_removed: [],
      removed: Enum.map(removed, &public_target/1),
      risky: Enum.map(plan.risky, &public_risky/1),
      branches: Map.get(plan, :branches, []),
      deleted_branches: Enum.map(deleted, &public_branch/1),
      project_path: nil,
      project_directory_removed: false,
      failures: Enum.map(failures, &Map.drop(&1, [:error]))
    }
  end

  defp target_result(target, action, archive) do
    %{
      name: target.name,
      repo: target.repo.slug,
      ownership: target.ownership,
      path: target.path,
      branch: target.branch,
      action: action,
      risk: risk_reasons(target),
      archive: archive
    }
  end

  defp public_target(target), do: target

  defp public_branch(branch) when is_map(branch) do
    branch
    |> Map.take([:repo, :name, :forced])
    |> then(fn base ->
      if branch[:keep_ref], do: Map.put(base, :keep_ref, branch.keep_ref), else: base
    end)
  end

  defp public_branch(branch), do: branch

  defp public_risky(target) do
    %{
      member: target.name,
      repo: target.repo.slug,
      path: target.path,
      reasons: risk_reasons(target)
    }
  end

  defp risk_reasons(%{risk_error: reason}) when not is_nil(reason),
    do: ["cannot inspect: #{format_reason(reason)}"]

  defp risk_reasons(%{risk: nil}), do: []

  defp risk_reasons(%{risk: risk}) do
    []
    |> add_reason(risk.unpushed > 0, "#{risk.unpushed} unpushed")
    |> add_reason(risk.dirty > 0, "#{risk.dirty} dirty")
    |> add_reason(risk.untracked > 0, "#{risk.untracked} untracked")
    |> Enum.reverse()
  end

  defp add_reason(reasons, true, reason), do: [reason | reasons]
  defp add_reason(reasons, false, _reason), do: reasons

  defp failure(target, error) do
    repo =
      case target[:repo] do
        %{slug: slug} -> slug
        other -> other
      end

    %{
      member: target[:name] || repo,
      repo: repo,
      code: error.code,
      reason: error.message,
      hint: error.hint,
      error: error
    }
  end

  defp worktree_error(target, result) do
    Error.new(:error, "cannot remove #{target.path}: #{String.trim(result.stderr)}",
      hint: "inspect the directory; it was not removed"
    )
  end

  # A project directory holds the project marker until its last workspace is
  # gone. Remove it then, but never touch a directory that has other content.
  defp remove_empty_project_dir(config, workspace) do
    {project_name, _topic} = Workspaces.parts(workspace)

    with true <- is_binary(project_name),
         {:ok, project} <- Projects.get(config, project_name) do
      Projects.remove_empty_dir(project)
    else
      _ -> {false, nil}
    end
  end

  defp within?(path, dir) do
    dir = Path.expand(dir)
    path == dir or String.starts_with?(path, dir <> "/")
  end

  defp sanitize(value) do
    value
    |> String.replace(~r/[^A-Za-z0-9._-]+/, "-")
    |> String.trim("-")
  end

  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason), do: inspect(reason)
end

defmodule Gitspace.Manifest do
  @moduledoc """
  Machine-readable workspace manifest built from the normal index read model.

  Targets are resolved with `Gitspace.Targets` like `show`, `status` and `ls`.
  Member paths, branches, heads, labels, roles and repository identities come
  from the index read model. Git metadata (`git_dir`/`git_common_dir`) is
  resolved from each checkout's `.git` (file or directory) and `commondir`;
  `ref` and the recorded branch `base` come from the existing workspace marker
  and the recorded branch config (`git config`, so `--trace-git` can trace it).
  """

  alias Gitspace.{Config, Error, Index, Marker, Repo, Targets, Workspaces}
  alias Gitspace.Git.{Refs, Status}
  alias Gitspace.Index.Workspace

  @type t :: map()

  @spec build(Config.t(), String.t()) :: {:ok, t()} | {:error, Error.t()}
  def build(%Config{} = config, target \\ ".") do
    case Targets.workspace_context(config, target) do
      {:ok, {workspace, _member}} ->
        from_workspace(workspace)

      {:error, %Error{code: :not_found} = error} ->
        if empty_index?() do
          {:error, %{error | hint: "run `gitspace doctor reindex`"}}
        else
          {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  @doc "Deterministic workspace shape used by move/fork compatibility checks."
  @spec shape([map()]) :: [map()]
  def shape(members) when is_list(members) do
    members
    |> Enum.map(fn member ->
      %{
        name: member.name,
        repo_identity: member.remote_key || member.repo,
        ownership: member.ownership,
        role: member.role,
        location:
          if(member.ownership == "owned", do: member.rel_path, else: Path.expand(member.path))
      }
    end)
    |> Enum.sort_by(&shape_sort_key/1)
  end

  defp shape_sort_key(member) do
    {
      member.name || "",
      member.repo_identity || "",
      member.ownership || "",
      member.role || "",
      member.location || ""
    }
  end

  defp from_workspace(%Workspace{} = workspace) do
    with {:ok, root} <- workspace_root(workspace),
         marker_members = marker_members(root),
         {:ok, members} <- build_members(workspace, root, marker_members) do
      members = Enum.sort_by(members, &member_sort_key/1)
      {project, topic} = Workspaces.parts(workspace)

      {:ok,
       %{
         workspace: workspace.name,
         project: project,
         topic: topic,
         path: root,
         marker_path: workspace.marker_path,
         labels: workspace.labels |> Enum.map(& &1.label) |> Enum.sort(),
         description: workspace.description,
         members: members,
         shape: shape(members)
       }}
    end
  end

  defp workspace_root(%Workspace{marker_path: marker_path}) when is_binary(marker_path) do
    {:ok, Path.dirname(marker_path)}
  end

  defp workspace_root(%Workspace{name: name}) do
    {:error,
     Error.new(:error, "workspace #{name} has no recorded path",
       hint: "run `gitspace doctor reindex`"
     )}
  end

  defp marker_members(root) do
    case Marker.read(root) do
      {:ok, marker} -> List.wrap(marker["members"])
      {:error, _} -> []
    end
  end

  defp build_members(%Workspace{} = workspace, root, marker_members) do
    workspace.members
    |> Enum.reduce_while({:ok, []}, fn member, {:ok, acc} ->
      case build_member(root, member, marker_members) do
        {:ok, manifest_member} -> {:cont, {:ok, [manifest_member | acc]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, members} -> {:ok, Enum.reverse(members)}
      {:error, _} = error -> error
    end
  end

  defp build_member(root, member, marker_members) do
    checkout = member.checkout
    repo = checkout && checkout.repository
    path = checkout && Path.expand(checkout.path)

    with true <- is_binary(path) || missing_checkout_error(member),
         {:ok, git_dir, git_common_dir} <- git_metadata(path) do
      marker = find_marker_member(root, marker_members, member, repo, path)
      name = member.name || (repo && repo.slug) || Path.basename(path)
      ownership = member.ownership
      branch = checkout.branch

      {:ok,
       %{
         name: name,
         repo: repo && repo.slug,
         remote_key: repo && repo.remote_key,
         ownership: ownership,
         role: member.role,
         rel_path: if(ownership == "owned", do: Path.relative_to(path, Path.expand(root))),
         path: path,
         branch: branch,
         ref: marker_field(marker, "ref") || branch,
         base: recorded_base(path, branch) || marker_field(marker, "base"),
         head_sha: checkout.head_sha,
         git_dir: git_dir,
         git_common_dir: git_common_dir
       }}
    end
  end

  defp missing_checkout_error(%{name: name}) do
    {:error, Error.new(:error, "workspace member #{inspect(name)} has no checkout")}
  end

  defp find_marker_member(root, marker_members, member, repo, path) do
    Enum.find(marker_members, &(marker_member_path(root, &1) == path)) ||
      find_matching_marker(marker_members, member, repo)
  end

  defp find_matching_marker(_marker_members, _member, nil), do: nil

  defp find_matching_marker(marker_members, member, repo) do
    Enum.find(marker_members, fn marker ->
      marker["ownership"] == member.ownership and
        marker["repo"] == repo.slug and
        (is_nil(member.name) or marker["name"] == member.name)
    end)
  end

  defp marker_member_path(root, marker) do
    case marker["ownership"] do
      "owned" ->
        rel = marker["rel_path"] || marker["name"] || marker["repo"]
        if is_binary(rel), do: Path.expand(Path.join(root, rel))

      "borrowed" ->
        if is_binary(marker["path"]), do: Path.expand(marker["path"])

      _ ->
        nil
    end
  end

  defp marker_field(nil, _key), do: nil
  defp marker_field(%{} = marker, key), do: marker[key]
  defp marker_field(_other, _key), do: nil

  defp recorded_base(_path, nil), do: nil

  defp recorded_base(path, branch) when is_binary(branch) do
    Refs.recorded_base_name(path, %Status{branch: branch})
  end

  defp member_sort_key(member) do
    {member.name || "", member.repo || "", member.ownership || "", member.path || ""}
  end

  defp git_metadata(path) do
    dot_git = Path.join(path, ".git")

    cond do
      not File.dir?(path) ->
        {:error,
         Error.new(:not_found, "member checkout not found: #{path}",
           hint: "restore the checkout or run `gitspace doctor reindex`"
         )}

      File.dir?(dot_git) ->
        git_dir = Path.expand(dot_git)
        {:ok, git_dir, common_dir(git_dir)}

      File.regular?(dot_git) ->
        gitfile_metadata(path, dot_git)

      true ->
        {:error,
         Error.new(:not_found, "not a git checkout: #{path}",
           hint: "restore the checkout or run `gitspace doctor reindex`"
         )}
    end
  end

  defp gitfile_metadata(path, dot_git) do
    with {:ok, body} <- File.read(dot_git),
         [_, raw] <- Regex.run(~r/^gitdir:\s*(.+)$/m, body) do
      git_dir = raw |> String.trim() |> Path.expand(path)

      if File.dir?(git_dir) do
        {:ok, git_dir, common_dir(git_dir)}
      else
        {:error,
         Error.new(:not_found, "git directory does not exist for #{path}",
           hint: "restore the checkout or run `gitspace doctor reindex`",
           details: %{git_dir: git_dir}
         )}
      end
    else
      _ ->
        {:error,
         Error.new(:not_found, "invalid .git file in #{path}",
           hint: "restore the checkout or run `gitspace doctor reindex`"
         )}
    end
  end

  defp common_dir(git_dir) do
    case File.read(Path.join(git_dir, "commondir")) do
      {:ok, body} ->
        case String.trim(body) do
          "" -> git_dir
          raw -> raw |> Path.expand(git_dir) |> Path.expand()
        end

      {:error, _} ->
        git_dir
    end
  end

  defp empty_index? do
    Index.started?() and Repo.aggregate(Workspace, :count) == 0
  rescue
    _ -> false
  end
end

defmodule Gitspace.Targets do
  @moduledoc """
  Resolves user-facing targets to index rows.

  Order: `workspace:member`, exact workspace, exact project,
  `project/topic[/member]` against the index, existing path (relative to the
  working directory or to a project root), repository alias, unique substring.
  Ambiguity is an error, never a guess.

  Paths and `project/topic[/member]` are checked before repository aliases so
  that a layout-shaped target addresses one checkout instead of being read as
  a repository selector.
  """

  import Ecto.Query

  alias Gitspace.{Checkouts, Config, Error, Projects, Repo, Repos, Workspaces}
  alias Gitspace.Index.{Checkout, Repository, Workspace, WorkspaceMember}

  @type resolved ::
          {:workspace, Workspace.t()}
          | {:checkout, Checkout.t()}
          | {:member, Workspace.t(), map()}
          | {:repo, Repository.t()}
          | {:project, Projects.t()}

  @spec resolve(Config.t(), String.t()) :: {:ok, resolved()} | {:error, Error.t()}
  def resolve(%Config{} = config, target) do
    target = String.trim(target)

    cond do
      target == "" ->
        {:error, Error.new(:usage, "target is required")}

      String.starts_with?(target, "project:") ->
        target
        |> String.replace_prefix("project:", "")
        |> then(&Projects.get(config, &1))
        |> case do
          {:ok, project} -> {:ok, {:project, project}}
          {:error, error} -> {:error, error}
        end

      String.starts_with?(target, "repo:") ->
        target
        |> String.replace_prefix("repo:", "")
        |> then(&Repos.get(config, &1))
        |> case do
          {:ok, repo} -> {:ok, {:repo, repo}}
          {:error, error} -> {:error, error}
        end

      String.contains?(target, ":") ->
        resolve_member(config, target)

      true ->
        resolve_named(config, target)
    end
  end

  @spec path_for(Config.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def path_for(%Config{} = config, target) do
    with {:ok, resolved} <- resolve(config, target) do
      case resolved do
        {:checkout, checkout} ->
          {:ok, %{path: checkout.path, kind: :checkout, target: target}}

        {:member, workspace, member} ->
          {:ok,
           %{
             path: member.checkout.path,
             kind: :member,
             target: target,
             handle: handle(workspace, member)
           }}

        {:workspace, workspace} ->
          root =
            case workspace.marker_path do
              nil -> nil
              marker -> Path.dirname(marker)
            end

          if root do
            {:ok, %{path: root, kind: :workspace, target: target}}
          else
            {:error,
             Error.new(:error, "workspace #{workspace.name} has no recorded path",
               hint: "run `gitspace doctor reindex`"
             )}
          end

        {:project, project} ->
          {:ok, %{path: project.path, kind: :project, target: target}}

        {:repo, repo} ->
          checkouts = Checkouts.list(config, repo: repo.slug)

          case checkouts do
            [checkout] ->
              {:ok, %{path: checkout.path, kind: :repo, target: target}}

            [] ->
              {:error, Error.new(:not_found, "no indexed checkouts for #{repo.slug}")}

            many ->
              {:error,
               Error.new(:ambiguous, "#{repo.slug} has #{length(many)} checkouts",
                 hint: "use one of:\n" <> Enum.map_join(many, "\n", &("  " <> &1.path))
               )}
          end
      end
    end
  end

  @doc """
  Resolves a target to a workspace and an optional member.

  Multi-checkout commands use this to keep `workspace:member`, a checkout or a
  repository target narrow, while a workspace target means every member.
  """
  @spec workspace_context(Config.t(), String.t()) ::
          {:ok, {Workspace.t(), map() | nil}} | {:error, Error.t()}
  def workspace_context(%Config{} = config, target) do
    with {:ok, resolved} <- resolve(config, target) do
      case resolved do
        {:workspace, workspace} ->
          {:ok, {workspace, nil}}

        {:member, workspace, member} ->
          {:ok, {workspace, member}}

        {:checkout, checkout} ->
          checkout_context(config, checkout)

        {:repo, repo} ->
          repo_context(config, repo)

        {:project, _project} ->
          {:error, Error.new(:usage, "this command needs a workspace target")}
      end
    end
  end

  @doc """
  Strict workspace resolution for workspace commands.

  Accepts a workspace name, topic suffix, `project/topic`, or a path/`.` inside
  the workspace (including a member checkout, which resolves to the containing
  workspace). Explicit member, project and repository targets are wrong target
  types and fail with a usage error instead of silently resolving elsewhere.
  """
  @spec resolve_workspace(Config.t(), String.t()) :: {:ok, Workspace.t()} | {:error, Error.t()}
  def resolve_workspace(%Config{} = config, target) do
    target = String.trim(target)

    cond do
      target == "" ->
        workspace_target_error()

      String.starts_with?(target, "project:") ->
        workspace_target_error()

      String.starts_with?(target, "repo:") ->
        workspace_target_error()

      String.contains?(target, ":") ->
        workspace_target_error()

      true ->
        resolve_workspace_named(config, target)
    end
  end

  @doc """
  Strict workspace-or-member resolution, used by `workspace rm`.

  Explicit member targets (`workspace:member`, `project/topic/member`) return
  `{workspace, member}`; workspace targets and paths/`.` (even inside a member
  checkout) return `{workspace, nil}`. Project/repository targets are usage
  errors; unknown or ambiguous targets are errors.
  """
  @spec resolve_workspace_or_member(Config.t(), String.t()) ::
          {:ok, {Workspace.t(), map() | nil}} | {:error, Error.t()}
  def resolve_workspace_or_member(%Config{} = config, target) do
    target = String.trim(target)

    cond do
      target == "" ->
        workspace_target_error()

      String.starts_with?(target, "project:") ->
        workspace_target_error()

      String.starts_with?(target, "repo:") ->
        workspace_target_error()

      String.contains?(target, ":") ->
        case resolve_member(config, target) do
          {:ok, {:member, workspace, member}} -> {:ok, {workspace, member}}
          {:error, error} -> {:error, error}
        end

      true ->
        case slash_rm_target(config, target) do
          {:ok, workspace, member} ->
            {:ok, {workspace, member}}

          :none ->
            case resolve_workspace(config, target) do
              {:ok, workspace} -> {:ok, {workspace, nil}}
              {:error, error} -> {:error, error}
            end
        end
    end
  end

  @doc """
  Strict project resolution for project commands.

  Accepts a project name, `project:<name>`, a project path, or `.` inside the
  project (also from a workspace/checkout/member below it). Explicit
  workspace, member and repository targets fail with a usage error.
  """
  @spec resolve_project(Config.t(), String.t()) ::
          {:ok, Projects.t()} | {:error, Error.t()}
  def resolve_project(%Config{} = config, target) do
    target = String.trim(target)

    cond do
      target == "" ->
        project_target_error()

      String.starts_with?(target, "project:") ->
        target
        |> String.replace_prefix("project:", "")
        |> then(&Projects.get(config, &1))

      String.starts_with?(target, "repo:") ->
        project_target_error()

      String.contains?(target, ":") ->
        project_target_error()

      true ->
        resolve_project_named(config, target)
    end
  end

  defp workspace_target_error do
    {:error,
     Error.new(:usage, "workspace target required",
       hint: "use a workspace name, project/topic or a path inside the workspace"
     )}
  end

  defp project_target_error do
    {:error,
     Error.new(:usage, "project target required",
       hint: "use a project name, project:<name> or a path inside the project"
     )}
  end

  defp resolve_workspace_named(config, ".") do
    workspace_from_path(config, ".")
  end

  defp resolve_workspace_named(config, target) do
    cond do
      absolute_path?(target) ->
        workspace_from_path(config, target)

      true ->
        case slash_workspace_only(config, target) do
          {:ok, workspace} ->
            {:ok, workspace}

          {:member, _workspace, _member} ->
            workspace_target_error()

          :none ->
            resolve_workspace_relative(config, target)
        end
    end
  end

  defp resolve_workspace_relative(config, target) do
    case Workspaces.get(config, target) do
      {:ok, workspace} ->
        {:ok, workspace}

      {:error, %Error{code: :ambiguous} = error} ->
        {:error, error}

      {:error, _} ->
        case project_for_target(config, target) do
          {:ok, project, segments} when segments != [] ->
            resolve_workspace_layout(config, target, project, segments)

          _ ->
            resolve_workspace_relative_path_or_suffix(config, target)
        end
    end
  end

  defp resolve_workspace_layout(config, target, project, segments) do
    case slash_workspace(config, project, Enum.join(segments, "/")) do
      {:ok, workspace} ->
        {:ok, workspace}

      :none ->
        cond do
          length(segments) > 1 ->
            {topic_segments, [_member]} = Enum.split(segments, -1)

            case slash_workspace(config, project, Enum.join(topic_segments, "/")) do
              {:ok, _workspace} ->
                # A relative path into a workspace SUBDIRECTORY is a path
                # target; project/topic/member (or a checkout path shaped
                # like it) is an explicit member target and wrong here.
                case resolve_existing_path(config, target) do
                  {:ok, {:workspace, resolved}} -> {:ok, resolved}
                  {:ok, _other} -> workspace_target_error()
                  :none -> workspace_target_error()
                end

              :none ->
                workspace_not_found(target, project)
            end

          true ->
            workspace_not_found(target, project)
        end
    end
  end

  defp workspace_not_found(target, project) do
    {:error,
     Error.new(:not_found, "workspace not found: #{target}",
       hint: "run `gitspace workspace ls --project #{project.name}`"
     )}
  end

  defp resolve_workspace_relative_path_or_suffix(config, target) do
    case resolve_existing_path(config, target) do
      {:ok, resolved} ->
        workspace_from_resolved(config, resolved)

      :none ->
        cond do
          match?({:ok, _}, Projects.get(config, target)) ->
            workspace_target_error()

          match?({:ok, _}, Repos.get(config, target)) ->
            workspace_target_error()

          true ->
            resolve_workspace_suffix(config, target)
        end
    end
  end

  defp workspace_from_path(config, target) do
    case resolve_existing_path(config, target) do
      {:ok, resolved} ->
        workspace_from_resolved(config, resolved)

      :none ->
        workspace_from_current(config, target)
    end
  end

  defp workspace_from_current(config, target) do
    path =
      if target == ".", do: Gitspace.EnvSource.cwd!(), else: Path.expand(target)

    cond do
      not File.exists?(path) ->
        {:error,
         Error.new(:not_found, "workspace target not found: #{target}",
           hint: "run `gitspace workspace ls`"
         )}

      true ->
        case Workspaces.current(config, path) do
          {:ok, workspace} ->
            {:ok, workspace}

          {:error, _} ->
            case Projects.current(config, path) do
              {:ok, _project} -> workspace_target_error()
              {:error, _} -> workspace_not_found_plain(target)
            end
        end
    end
  end

  defp workspace_not_found_plain(target) do
    {:error,
     Error.new(:not_found, "workspace target not found: #{target}",
       hint: "run `gitspace workspace ls`"
     )}
  end

  defp workspace_from_resolved(_config, {:workspace, workspace}), do: {:ok, workspace}

  defp workspace_from_resolved(config, {:checkout, checkout}) do
    case checkout_context(config, checkout) do
      {:ok, {workspace, _member}} -> {:ok, workspace}
      {:error, error} -> {:error, error}
    end
  end

  defp workspace_from_resolved(_config, {:member, workspace, _member}), do: {:ok, workspace}

  defp workspace_from_resolved(_config, {:project, _project}), do: workspace_target_error()

  defp workspace_from_resolved(_config, {:repo, _repo}), do: workspace_target_error()

  defp resolve_workspace_suffix(config, target) do
    candidates = workspace_candidates(config)

    matches =
      Enum.filter(candidates, fn candidate -> String.contains?(candidate.label, target) end)

    case Enum.uniq_by(matches, & &1.key) do
      [match] ->
        {:ok, match.value |> elem(1)}

      [] ->
        case Repos.get(config, target) do
          {:ok, _repo} ->
            workspace_target_error()

          {:error, _} ->
            workspace_not_found_plain(target)
        end

      many ->
        labels = many |> Enum.map(& &1.label) |> Enum.uniq() |> Enum.sort()

        {:error,
         Error.new(:ambiguous, "ambiguous workspace target: #{target}",
           hint: "matches: #{Enum.join(labels, ", ")}",
           details: %{matches: labels}
         )}
    end
  end

  defp slash_workspace_only(config, target) do
    unless absolute_path?(target) do
      case project_for_target(config, target) do
        {:ok, project, segments} when segments != [] ->
          case slash_workspace(config, project, Enum.join(segments, "/")) do
            {:ok, workspace} ->
              {:ok, workspace}

            :none when length(segments) > 1 ->
              {topic_segments, [member_name]} = Enum.split(segments, -1)

              case slash_workspace(config, project, Enum.join(topic_segments, "/")) do
                {:ok, workspace} ->
                  case find_member(workspace, member_name) do
                    nil -> :none
                    member -> {:member, workspace, member}
                  end

                :none ->
                  :none
              end

            :none ->
              :none
          end

        _ ->
          :none
      end
    else
      :none
    end
  end

  defp slash_rm_target(config, target) do
    unless absolute_path?(target) do
      case slash_workspace_only(config, target) do
        {:member, workspace, member} ->
          {:ok, workspace, member}

        _ ->
          :none
      end
    else
      :none
    end
  end

  defp resolve_project_named(config, ".") do
    project_from_path(config, Gitspace.EnvSource.cwd!())
  end

  defp resolve_project_named(config, target) do
    cond do
      absolute_path?(target) ->
        project_from_path(config, target)

      layout_target?(config, target) ->
        project_target_error()

      true ->
        case resolve_existing_path(config, target) do
          {:ok, resolved} ->
            project_from_resolved(config, resolved)

          :none ->
            resolve_project_name(config, target)
        end
    end
  end

  defp layout_target?(config, target) do
    match?({:ok, _project, [_ | _]}, project_for_target(config, target))
  end

  defp project_from_path(config, path) do
    case resolve_existing_path(config, path) do
      {:ok, resolved} ->
        project_from_resolved(config, resolved)

      :none ->
        case Projects.current(config, path) do
          {:ok, project} -> {:ok, project}
          {:error, error} -> {:error, error}
        end
    end
  end

  defp project_from_resolved(_config, {:project, project}), do: {:ok, project}

  defp project_from_resolved(config, {:workspace, workspace}) do
    project_for_workspace(config, workspace)
  end

  defp project_from_resolved(config, {:checkout, checkout}) do
    case Projects.current(config, checkout.path) do
      {:ok, project} ->
        {:ok, project}

      {:error, _} ->
        case checkout_context(config, checkout) do
          {:ok, {workspace, _member}} -> project_for_workspace(config, workspace)
          {:error, error} -> {:error, error}
        end
    end
  end

  defp project_from_resolved(config, {:member, workspace, _member}) do
    project_for_workspace(config, workspace)
  end

  defp project_from_resolved(_config, {:repo, _repo}), do: project_target_error()

  defp project_for_workspace(config, workspace) do
    case Workspaces.parts(workspace) do
      {project_name, _topic} when is_binary(project_name) ->
        Projects.get(config, project_name)

      _ ->
        case workspace.marker_path do
          path when is_binary(path) -> project_from_path(config, Path.dirname(path))
          _ -> project_target_error()
        end
    end
  end

  defp resolve_project_name(config, target) do
    case Projects.get(config, target) do
      {:ok, project} ->
        {:ok, project}

      {:error, %Error{code: :not_found}} ->
        cond do
          match?({:ok, _}, Workspaces.get(config, target)) ->
            project_target_error()

          match?({:ok, _}, Repos.get(config, target)) ->
            project_target_error()

          true ->
            {:error,
             Error.new(:not_found, "project not found: #{target}",
               hint: "run `gitspace project ls`"
             )}
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp absolute_path?(target) do
    Path.type(target) == :absolute or String.starts_with?(target, ["./", "../"])
  end

  defp checkout_context(config, %Checkout{} = checkout) do
    names =
      from(m in WorkspaceMember,
        join: w in assoc(m, :workspace),
        where: m.checkout_id == ^checkout.id,
        where: w.state == "active",
        select: w.name
      )
      |> Repo.all()

    case names do
      [name] ->
        with {:ok, workspace} <- Workspaces.get(config, name),
             member when not is_nil(member) <-
               Enum.find(workspace.members, &(&1.checkout_id == checkout.id)) do
          {:ok, {workspace, member}}
        else
          nil ->
            {:error,
             Error.new(:not_found, "#{checkout.path} is not an active workspace member",
               hint: "run `gitspace workspace ls`"
             )}

          {:error, error} ->
            {:error, error}
        end

      [] ->
        {:error,
         Error.new(:not_found, "#{checkout.path} is not an active workspace member",
           hint: "run `gitspace workspace ls`"
         )}

      many ->
        {:error,
         Error.new(:ambiguous, "#{checkout.path} belongs to #{length(many)} workspaces",
           hint: "use a workspace target: #{Enum.join(many, ", ")}"
         )}
    end
  end

  defp repo_context(config, repo) do
    case Checkouts.list(config, repo: repo.slug) do
      [checkout] ->
        checkout_context(config, checkout)

      [] ->
        {:error, Error.new(:not_found, "no indexed checkouts for #{repo.slug}")}

      many ->
        {:error,
         Error.new(:ambiguous, "#{repo.slug} has #{length(many)} checkouts",
           hint: "use a workspace target"
         )}
    end
  end

  defp resolve_member(config, target) do
    case String.split(target, ":", parts: 2) do
      [workspace_name, member_name] ->
        with {:ok, workspace} <- Workspaces.get(config, workspace_name) do
          case find_member(workspace, member_name) do
            nil ->
              handles = Enum.map(workspace.members, &handle(workspace, &1))

              {:error,
               Error.new(:not_found, "member not found: #{target}",
                 hint: "available: #{Enum.join(handles, ", ")}"
               )}

            member ->
              {:ok, {:member, workspace, member}}
          end
        end

      _ ->
        {:error, Error.new(:usage, "invalid target: #{target}")}
    end
  end

  defp resolve_named(config, target) do
    with :error <- exact_workspace(config, target),
         :error <- exact_project(config, target),
         :none <- resolve_slash_target(config, target),
         :none <- resolve_existing_path(config, target) do
      resolve_repo_or_suffix(config, target)
    end
  end

  defp exact_workspace(config, target) do
    case Workspaces.get(config, target) do
      {:ok, workspace} -> {:ok, {:workspace, workspace}}
      {:error, _} -> :error
    end
  end

  defp exact_project(config, target) do
    case Projects.get(config, target) do
      {:ok, project} -> {:ok, {:project, project}}
      {:error, _} -> :error
    end
  end

  # `project/topic[/member]` addresses the index, not just the filesystem:
  # topic directories are slugged (`feature/x` lives in `feature-x`) and a
  # project root may be outside `projects_root`, so a literal path is not
  # always enough. Without this, such a target fell through to the repository
  # alias fallback and listed every checkout of the repository.
  defp resolve_slash_target(config, target) do
    case project_for_target(config, target) do
      {:ok, project, rest} -> resolve_slash_candidates(config, project, rest)
      :error -> :none
    end
  end

  defp project_for_target(config, target) do
    case String.split(target, "/") do
      [project_name | rest] when rest != [] ->
        case Projects.get(config, project_name) do
          {:ok, project} -> {:ok, project, rest}
          {:error, _} -> :error
        end

      _ ->
        :error
    end
  end

  defp resolve_slash_candidates(config, project, segments) do
    case slash_workspace(config, project, Enum.join(segments, "/")) do
      {:ok, workspace} ->
        {:ok, {:workspace, workspace}}

      :none when length(segments) > 1 ->
        {topic_segments, [member_name]} = Enum.split(segments, -1)

        case slash_workspace(config, project, Enum.join(topic_segments, "/")) do
          {:ok, workspace} -> find_slash_member(workspace, member_name)
          :none -> :none
        end

      :none ->
        :none
    end
  end

  defp slash_workspace(config, project, topic) do
    ["#{project.name}@#{topic}", "#{project.name}/#{topic}"]
    |> Enum.find_value(:none, fn name ->
      case Workspaces.get(config, name) do
        {:ok, workspace} -> {:ok, workspace}
        {:error, _} -> nil
      end
    end)
  end

  defp find_slash_member(workspace, member_name) do
    case find_member(workspace, member_name) do
      nil ->
        handles = Enum.map(workspace.members, &handle(workspace, &1))

        {:error,
         Error.new(:not_found, "member not found: #{workspace.name}/#{member_name}",
           hint: "available: #{Enum.join(handles, ", ")}"
         )}

      member ->
        {:ok, {:member, workspace, member}}
    end
  end

  defp resolve_repo_or_suffix(config, target) do
    case project_for_target(config, target) do
      {:ok, %{name: project_name}, _rest} ->
        # `project/...` is layout-shaped. Never let its last segment fall back
        # to a repository selector: that is what turned a mistyped member path
        # into a listing of the whole repository.
        {:error,
         Error.new(:not_found, "no workspace or member at #{target}",
           hint: "run `gitspace ls --project #{project_name}` or use repo:<repository>"
         )}

      :error ->
        case Repos.get(config, target) do
          {:ok, repo} -> {:ok, {:repo, repo}}
          {:error, _} -> resolve_suffix(config, target)
        end
    end
  end

  # An existing directory named by the target wins over an alias match: a
  # `project/topic/member` argument addresses that one checkout. Relative
  # targets are tried against the working directory and against the project
  # roots, so the layout works from any directory.
  defp resolve_existing_path(config, target) do
    config
    |> candidate_paths(target)
    |> Enum.find_value(:none, fn path ->
      case resolve_path(config, path) do
        {:ok, _} = resolved -> resolved
        :none -> nil
      end
    end)
  end

  defp candidate_paths(config, target) do
    expanded = Path.expand(target)

    project_paths =
      case String.split(target, "/", parts: 2) do
        [project_name, rest] when rest != "" ->
          case Projects.get(config, project_name) do
            {:ok, project} -> [Path.expand(Path.join(project.path, rest))]
            {:error, _} -> []
          end

        _ ->
          []
      end

    roots =
      if Path.type(target) == :absolute do
        []
      else
        [Path.expand(Path.join(config.projects_root, target))]
      end

    Enum.uniq([expanded | roots ++ project_paths])
  end

  defp resolve_path(config, path) do
    if File.exists?(path) do
      case checkouts_at_path(config, path) do
        {:ok, checkout} ->
          {:ok, {:checkout, checkout}}

        :none ->
          case resolve_workspace_dir(config, path) do
            {:ok, _} = resolved -> resolved
            nil -> resolve_project_dir(config, path)
          end
      end
    else
      :none
    end
  end

  defp resolve_project_dir(config, path) do
    case Projects.current(config, path) do
      {:ok, project} -> {:ok, {:project, project}}
      {:error, _} -> :none
    end
  end

  defp checkouts_at_path(_config, path) do
    dir = if File.dir?(path), do: path, else: Path.dirname(path)

    case Checkouts.get_by_path(path) do
      {:ok, checkout} ->
        {:ok, checkout}

      {:error, _} ->
        # A path inside (or a file inside) a checkout resolves to its root.
        case Gitspace.Git.run(["rev-parse", "--show-toplevel"], cd: dir) do
          {:ok, %{stdout: top}} ->
            case Checkouts.get_by_path(Path.expand(String.trim(top))) do
              {:ok, checkout} -> {:ok, checkout}
              {:error, _} -> :none
            end

          {:error, _} ->
            :none
        end
    end
  end

  defp resolve_workspace_dir(config, path) do
    dir = if File.dir?(path), do: path, else: Path.dirname(path)

    case Workspaces.current(config, dir) do
      {:ok, workspace} -> {:ok, {:workspace, workspace}}
      {:error, _} -> nil
    end
  end

  defp resolve_suffix(config, target) do
    candidates =
      workspace_candidates(config) ++
        project_candidates(config) ++ repo_candidates(config) ++ checkout_candidates(config)

    matches =
      Enum.filter(candidates, fn candidate -> String.contains?(candidate.label, target) end)

    case Enum.uniq_by(matches, & &1.key) do
      [match] ->
        {:ok, match.value}

      [] ->
        {:error,
         Error.new(:not_found, "unknown target: #{target}",
           hint: "run `gitspace ls` to see indexed checkouts"
         )}

      many ->
        labels = many |> Enum.map(& &1.label) |> Enum.uniq() |> Enum.sort()

        {:error,
         Error.new(:ambiguous, "ambiguous target: #{target}",
           hint: "matches: #{Enum.join(labels, ", ")}",
           details: %{matches: labels}
         )}
    end
  end

  defp workspace_candidates(config) do
    Enum.map(Workspaces.list(config), fn workspace ->
      %{label: workspace.name, key: {:workspace, workspace.id}, value: {:workspace, workspace}}
    end)
  end

  defp project_candidates(config) do
    Enum.map(Projects.list(config), fn project ->
      %{label: project.name, key: {:project, project.name}, value: {:project, project}}
    end)
  end

  defp repo_candidates(config) do
    Enum.map(Repos.list(config), fn %{repo: repo} ->
      %{label: repo.slug, key: {:repo, repo.id}, value: {:repo, repo}}
    end)
  end

  defp checkout_candidates(config) do
    Enum.flat_map(Checkouts.list(config), fn checkout ->
      labels = [checkout.path, Path.basename(checkout.path)] |> Enum.uniq()

      Enum.map(labels, fn label ->
        %{label: label, key: {:checkout, checkout.id}, value: {:checkout, checkout}}
      end)
    end)
  end

  defp find_member(workspace, member_name) do
    Enum.find(workspace.members, fn member ->
      repo_slug = member.checkout.repository && member.checkout.repository.slug

      member.name == member_name or
        repo_slug == member_name or
        Path.basename(member.checkout.path) == member_name
    end)
  end

  @doc "Resolves a target to the repositories it selects."
  @spec repositories(Config.t(), String.t() | [String.t()]) ::
          {:ok, [Repository.t()]} | {:error, Error.t()}
  def repositories(%Config{} = config, target) when is_binary(target) do
    with {:ok, resolved} <- resolve(config, target) do
      repositories_for(config, resolved)
    end
  end

  def repositories(%Config{} = config, targets) when is_list(targets) do
    targets
    |> Enum.reduce_while({:ok, []}, fn target, {:ok, acc} ->
      case repositories(config, target) do
        {:ok, repos} -> {:cont, {:ok, acc ++ repos}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, repos} -> {:ok, Enum.uniq_by(repos, & &1.id)}
      error -> error
    end
  end

  @doc "Repositories selected by an already resolved target."
  @spec repositories_for(Config.t(), resolved()) ::
          {:ok, [Repository.t()]} | {:error, Error.t()}
  def repositories_for(_config, {:workspace, workspace}) do
    workspace.members
    |> Enum.map(&repository(&1.checkout))
    |> collect_repositories()
  end

  def repositories_for(_config, {:member, _workspace, member}) do
    [repository(member.checkout)]
    |> collect_repositories()
  end

  def repositories_for(_config, {:checkout, checkout}) do
    [repository(checkout)]
    |> collect_repositories()
  end

  def repositories_for(_config, {:repo, repo}), do: {:ok, [repo]}

  def repositories_for(config, {:project, project}) do
    with {:ok, repos} <- Projects.resolve_members(config, project) do
      collect_repositories(repos ++ project_config_repo(project))
    end
  end

  defp project_config_repo(%{config_repo: nil}), do: []

  defp project_config_repo(%{config_repo: key}) do
    case Repo.get_by(Repository, remote_key: key) do
      nil -> []
      repo -> [repo]
    end
  end

  defp collect_repositories(repos) do
    repos =
      repos
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.id)

    {:ok, repos}
  end

  @doc "Loaded repository for a checkout or map with repository/repository_id."
  @spec repository(term()) :: Repository.t() | nil
  def repository(%{repository: %Repository{} = repo}), do: repo

  def repository(%{repository_id: id}) when is_binary(id) do
    Repo.get(Repository, id)
  end

  def repository(_), do: nil

  @doc "Repository alias for a checkout, falling back to its path basename."
  @spec repo_alias(term()) :: String.t() | nil
  def repo_alias(checkout) do
    case repository(checkout) do
      %Repository{slug: slug} -> slug
      _ -> path_basename(checkout)
    end
  end

  @doc "Stable member name: explicit name, repository slug, or path basename."
  @spec member_name(term()) :: String.t() | nil
  def member_name(%{checkout: checkout} = member) do
    Map.get(member, :name) || repo_alias(checkout) || path_basename(checkout)
  end

  def member_name(_), do: nil

  @doc "All names a member can be selected by (name and repository alias)."
  @spec member_names(term()) :: [String.t()]
  def member_names(%{checkout: checkout} = member) do
    [Map.get(member, :name), repo_alias(checkout)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  def member_names(_), do: []

  @doc "Workspace member handle as shown in CLI output."
  @spec handle(map() | struct(), term()) :: String.t()
  def handle(%{name: workspace_name}, member) do
    "#{workspace_name}:#{member_name(member)}"
  end

  defp path_basename(%{path: path}) when is_binary(path), do: Path.basename(path)
  defp path_basename(_), do: nil
end

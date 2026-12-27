defmodule Gitspace.CLI.Workspace do
  @moduledoc false

  alias Gitspace.{Config, Create, Env, Error, Hooks, Manifest, Targets, Teardown, Workspaces}
  # CLI adapter for inbox/ls/status; the domain read models are Gitspace.Inventory.
  alias Gitspace.Inventory, as: CoreInventory

  alias Gitspace.CLI.{
    EnvFile,
    Helpers,
    HookOutput,
    Inventory,
    Label,
    Output,
    Progress,
    Prompt,
    Render
  }

  def run(global, args) do
    case args do
      ["new" | rest] -> new(global, rest, :new)
      ["add" | rest] -> new(global, rest, :add)
      ["label" | rest] -> Label.run(global, rest)
      ["env" | rest] -> env(global, rest)
      ["setup" | rest] -> lifecycle(global, rest, :setup)
      ["destroy" | rest] -> lifecycle(global, rest, :destroy)
      ["status" | rest] -> status(global, rest)
      ["ls" | rest] -> list(global, rest)
      ["manifest" | rest] -> manifest(rest)
      ["edit" | rest] -> edit(global, rest)
      ["snooze" | rest] -> snooze(rest)
      ["unsnooze" | rest] -> unsnooze(rest)
      ["rm" | rest] -> remove(global, rest)
      [] -> {:ok, %{help: help()}, &render_help/1}
      ["help"] -> {:ok, %{help: help()}, &render_help/1}
      [other | _] -> {:error, Error.new(:usage, "unknown workspace command: #{other}")}
    end
  end

  defp new(global, args, mode) do
    usage = "gitspace workspace #{mode} [<project>@]<topic> [--own repo]..."

    with {:ok, opts, rest} <- Helpers.parse(args, new_strict()),
         :ok <- reject_new_only_options(mode, opts),
         {:ok, name} <- one_arg(rest, usage),
         {:ok, owned} <- specs(Keyword.get_values(opts, :own), "owned", opts),
         {:ok, borrowed} <- specs(Keyword.get_values(opts, :borrow), "borrowed", opts),
         {:ok, owned, borrowed} <-
           apply_member_aliases(owned, borrowed, Keyword.get_values(opts, :as)),
         :ok <- add_members_present(mode, owned, borrowed),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, name} <- resolve_workspace_target(config, mode, name) do
      create_opts =
        [
          branch: opts[:branch],
          base: opts[:base],
          from: if(mode == :new, do: opts[:from], else: nil),
          as_is: opts[:as_is],
          labels: if(mode == :new, do: Keyword.get_values(opts, :label), else: []),
          fetch: opts[:fetch],
          dry_run: opts[:dry_run],
          setup: opts[:setup],
          no_setup: opts[:setup] == false,
          created_by: "workspace #{mode}",
          on_occupied: occupied_handler(global, opts)
        ] ++ if(mode == :new, do: description_opt(opts), else: [])

      case Create.workspace_new(config, name, owned, borrowed, create_opts) do
        {:ok, result} ->
          {:ok, result, &Render.Workspace.render/1}

        {:partial, result, failures} ->
          {:partial, result, &Render.Workspace.render/1, partial_error(result, failures)}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp reject_new_only_options(:new, _opts), do: :ok

  defp reject_new_only_options(:add, opts) do
    cond do
      Keyword.get_values(opts, :label) != [] ->
        {:error,
         Error.new(:usage, "--label only applies to workspace new",
           hint: "use `gitspace workspace label add <workspace> <label>`"
         )}

      Keyword.has_key?(opts, :description) ->
        {:error,
         Error.new(:usage, "--description only applies to workspace new",
           hint: "use `gitspace workspace edit <workspace> --description D`"
         )}

      Keyword.has_key?(opts, :from) ->
        {:error,
         Error.new(:usage, "--from only applies to workspace new",
           hint:
             "create a new topic from an existing topic with `gitspace workspace new <topic> --from <topic>`"
         )}

      true ->
        :ok
    end
  end

  defp add_members_present(:add, [], []),
    do: {:error, Error.new(:usage, "workspace add needs --own or --borrow")}

  defp add_members_present(_mode, _owned, _borrowed), do: :ok

  defp resolve_workspace_target(_config, :new, name), do: {:ok, name}

  defp resolve_workspace_target(config, :add, name) do
    case Targets.resolve_workspace(config, name) do
      {:ok, workspace} ->
        {:ok, workspace.name}

      {:error, %Error{code: :not_found} = error} ->
        {:error,
         %{
           error
           | message: "workspace not found: #{name}",
             hint: "create it with `gitspace workspace new #{name} ...`"
         }}

      {:error, error} ->
        {:error, error}
    end
  end

  defp new_strict do
    [
      own: :keep,
      borrow: :keep,
      as: :keep,
      branch: :string,
      base: :string,
      from: :string,
      as_is: :boolean,
      label: :keep,
      description: :string,
      fetch: :boolean,
      dry_run: :boolean,
      setup: :boolean
    ] ++ Helpers.global_strict()
  end

  defp description_opt(opts) do
    if Keyword.has_key?(opts, :description) do
      [description: opts[:description]]
    else
      []
    end
  end

  defp specs(values, ownership, opts) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case split_spec(value) do
        {:ok, repo, ref} ->
          branch_mode = spec_branch_mode(ref, ownership, opts)
          spec = %{repo: repo, ref: ref, ownership: ownership, branch_mode: branch_mode}
          {:cont, {:ok, acc ++ [spec]}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  defp spec_branch_mode(ref, "borrowed", _opts), do: if(is_nil(ref), do: :derive, else: :ref)

  defp spec_branch_mode(ref, "owned", opts) do
    if opts[:as_is] do
      if is_nil(ref), do: :default, else: :ref
    else
      :derive
    end
  end

  defp apply_member_aliases(owned, borrowed, values) do
    with {:ok, aliases} <- member_aliases(values),
         {:ok, owned, aliases} <- assign_member_aliases(owned, aliases),
         {:ok, borrowed, aliases} <- assign_member_aliases(borrowed, aliases),
         :ok <- no_unused_aliases(aliases) do
      {:ok, owned, borrowed}
    end
  end

  defp member_aliases(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn value, {:ok, acc} ->
      case String.split(value, "=", parts: 2) do
        [selector, name] when selector != "" and name != "" ->
          if Map.has_key?(acc, selector) do
            {:halt, {:error, Error.new(:usage, "duplicate --as for #{selector}")}}
          else
            {:cont, {:ok, Map.put(acc, selector, name)}}
          end

        _ ->
          {:halt,
           {:error, Error.new(:usage, "invalid --as #{inspect(value)}", hint: "use repo=name")}}
      end
    end)
  end

  defp assign_member_aliases(specs, aliases) do
    Enum.reduce_while(specs, {:ok, [], aliases}, fn spec, {:ok, acc, aliases} ->
      {name, aliases} = Map.pop(aliases, spec.repo)

      spec =
        if is_nil(name) do
          spec
        else
          Map.put(spec, :member_name, name)
        end

      {:cont, {:ok, acc ++ [spec], aliases}}
    end)
  end

  defp no_unused_aliases(aliases) do
    if map_size(aliases) == 0 do
      :ok
    else
      {:error,
       Error.new(:usage, "no such member for --as: #{Enum.join(Map.keys(aliases), ", ")}")}
    end
  end

  defp split_spec(value) do
    case String.split(value, "@", parts: 2) do
      [repo] when repo != "" ->
        {:ok, repo, nil}

      [repo, ref] when repo != "" and ref != "" ->
        {:ok, repo, ref}

      _ ->
        {:error,
         Error.new(:usage, "invalid member #{inspect(value)}", hint: "use repo or repo@ref")}
    end
  end

  defp occupied_handler(global, opts) do
    if not global.json and !opts[:dry_run] and Output.stdout_tty?() do
      &Prompt.occupied/1
    end
  end

  defp partial_error(result, failures) do
    total = length(result.members) + length(failures)
    failed = length(failures)
    names = failures |> Enum.map(& &1.repo) |> Enum.uniq() |> Enum.join(", ")

    message =
      cond do
        result.dry_run ->
          "#{result.workspace} could not be planned completely: #{failed} of #{total} member(s) failed: #{names}"

        result.created ->
          "workspace #{result.workspace} created partially: #{failed} of #{total} member(s) failed: #{names}"

        true ->
          "workspace #{result.workspace} update was partial: #{failed} of #{total} member(s) failed: #{names}"
      end

    Error.new(:partial, message,
      hint: "fix the reported members and re-run; existing members are untouched",
      details: Map.put(result, :failures, Enum.map(failures, &Map.drop(&1, [:error])))
    )
  end

  defp manifest(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <-
           Helpers.single_target(rest, "gitspace workspace manifest [TARGET] [--json]"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- require_index(config),
         :ok <- Helpers.start_index(config),
         {:ok, data} <- Manifest.build(config, target) do
      {:ok, data, &Render.Workspace.render_manifest/1}
    end
  end

  defp require_index(config) do
    if File.regular?(Config.db_path(config)) do
      :ok
    else
      {:error,
       Error.new(:not_found, "gitspace index is not initialized",
         hint: "run `gitspace doctor reindex`"
       )}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, ls_strict()),
         :ok <- Helpers.no_extra_args(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project_filter} <- resolve_project_filter(config, opts[:project]) do
      workspaces =
        config
        |> Workspaces.list()
        |> filter_label(opts[:label])
        |> filter_project(project_filter)
        |> filter_snoozed(opts[:snoozed], opts[:all])

      refreshed =
        if opts[:refresh] do
          checkouts =
            Enum.flat_map(workspaces, fn workspace ->
              workspace.members
              |> Enum.map(& &1.checkout)
              |> Enum.reject(&is_nil/1)
            end)

          CoreInventory.refresh_checkouts(config, checkouts,
            progress: Progress.callback(global, "refreshing")
          )
        else
          %{}
        end

      workspaces = Enum.map(workspaces, &workspace_map(&1, config, refreshed))
      level = Helpers.verbosity_level(global, opts)

      color = Output.color_enabled?(global)

      {:ok, %{workspaces: workspaces, paths: !!opts[:paths]},
       &Render.Workspace.render_list(&1, color, level)}
    end
  end

  defp ls_strict do
    [
      label: :string,
      project: :string,
      all: :boolean,
      snoozed: :boolean,
      paths: :boolean,
      refresh: :boolean,
      verbose: :boolean
    ] ++ Helpers.global_strict()
  end

  defp resolve_project_filter(_config, nil), do: {:ok, nil}

  defp resolve_project_filter(config, target) do
    case Targets.resolve_project(config, target) do
      {:ok, project} -> {:ok, project.name}
      {:error, error} -> {:error, error}
    end
  end

  defp filter_label(workspaces, nil), do: workspaces

  defp filter_label(workspaces, label) do
    Enum.filter(workspaces, fn workspace ->
      Enum.any?(workspace.labels, &(&1.label == label))
    end)
  end

  defp filter_project(workspaces, nil), do: workspaces

  defp filter_project(workspaces, project) do
    Enum.filter(workspaces, fn workspace ->
      workspace.name == project or String.starts_with?(workspace.name, project <> "@")
    end)
  end

  defp filter_snoozed(workspaces, _snoozed, true), do: workspaces
  defp filter_snoozed(workspaces, true, _all), do: Enum.filter(workspaces, &Workspaces.snoozed?/1)

  defp filter_snoozed(workspaces, _snoozed, _all),
    do: Enum.reject(workspaces, &Workspaces.snoozed?/1)

  defp workspace_map(workspace, config, refreshed) do
    owned = Enum.count(workspace.members, &(&1.ownership == "owned"))
    borrowed = Enum.count(workspace.members, &(&1.ownership == "borrowed"))

    checkouts =
      workspace.members
      |> Enum.map(fn member -> Map.get(refreshed, member.checkout_id, member.checkout) end)
      |> Enum.reject(&is_nil/1)

    counts =
      checkouts
      |> CoreInventory.affected_counts(max_age: config.status_max_age)
      |> Map.put(
        :dirty,
        Enum.count(checkouts, fn checkout ->
          (checkout.dirty || 0) > 0 or (checkout.untracked || 0) > 0
        end)
      )

    {project, topic} = Workspaces.parts(workspace)

    member_details =
      Enum.map(workspace.members, fn member ->
        checkout = Map.get(refreshed, member.checkout_id, member.checkout)
        repo = checkout && checkout.repository

        %{
          name:
            member.name || (repo && repo.slug) ||
              (checkout && Path.basename(checkout.path)) || "-",
          repo: repo && repo.slug,
          # The repository's IMMUTABLE identity, not its fetch URL and not the
          # local slug. A consumer that compares two workspaces (which member
          # is the same repository?) needs it: without it every consumer
          # invents an identity from the slug, and a slug is a local alias.
          remote_key: repo && repo.remote_key,
          ownership: member.ownership,
          role: member.role,
          branch: checkout && checkout.branch,
          detached: !!(checkout && checkout.detached),
          head_sha: checkout && checkout.head_sha,
          path: checkout && checkout.path
        }
      end)

    Map.merge(
      %{
        id: workspace.id,
        name: workspace.name,
        project: project,
        topic: topic,
        description: workspace.description,
        labels: Enum.map(workspace.labels, & &1.label),
        snoozed_until: workspace.snoozed_until,
        snooze_reason: workspace.snooze_reason,
        snoozed: Workspaces.snoozed?(workspace),
        members: length(workspace.members),
        member_details: member_details,
        owned: owned,
        borrowed: borrowed,
        marker_path: workspace.marker_path,
        path: workspace.marker_path && Path.dirname(workspace.marker_path),
        inserted_at: workspace.inserted_at
      },
      counts
    )
  end

  defp remove(global, args) do
    with :ok <- validate_destroy_flags(args),
         {:ok, opts, rest} <- Helpers.parse(args, rm_strict()),
         {:ok, target} <- one_arg(rest, "gitspace workspace rm <workspace>[:<member>]"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, {workspace, member}} <- Targets.resolve_workspace_or_member(config, target),
         member_name = member && Targets.member_name(member),
         {:ok, plan} <-
           Teardown.plan(config, workspace,
             member: member_name,
             delete_branch: opts[:delete_branch],
             force: opts[:force]
           ),
         :ok <- precheck_cwd(workspace, member, opts),
         :ok <- precheck_risky(plan, opts) do
      if opts[:dry_run] do
        case Teardown.execute(config, plan, dry_run: true) do
          {:ok, result} ->
            {:ok, result, &Render.Workspace.render_rm/1}

          {:partial, result, failures} ->
            {:partial, result, &Render.Workspace.render_rm/1, rm_partial(failures)}

          {:error, error} ->
            {:error, error}
        end
      else
        question =
          case member_name do
            nil -> "remove workspace #{workspace.name} and its owned checkouts?"
            member -> "remove member #{workspace.name}:#{member}?"
          end

        question = question <> branch_suffix(plan)

        with :ok <- Helpers.require_confirmation(global, opts, question),
             :ok <- maybe_destroy(config, workspace, member_name, opts) do
          case Teardown.execute(config, plan, force: opts[:force]) do
            {:ok, result} ->
              {:ok, result, &Render.Workspace.render_rm/1}

            {:partial, result, failures} ->
              {:partial, result, &Render.Workspace.render_rm/1, rm_partial(failures)}

            {:error, error} ->
              {:error, error}
          end
        end
      end
    end
  end

  defp validate_destroy_flags(args) do
    if "--destroy" in args and "--no-destroy" in args do
      {:error, Error.new(:usage, "--destroy and --no-destroy are mutually exclusive")}
    else
      :ok
    end
  end

  defp rm_strict do
    [
      force: :boolean,
      dry_run: :boolean,
      delete_branch: :boolean,
      destroy: :boolean
    ] ++
      Helpers.global_strict()
  end

  defp lifecycle(_global, args, kind) do
    with {:ok, opts, rest} <- Helpers.parse(args, [force: :boolean] ++ Helpers.global_strict()),
         {:ok, target} <-
           Helpers.single_target(rest, "gitspace workspace setup|destroy [workspace]"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <- Targets.resolve_workspace(config, target),
         :ok <- lifecycle_cwd_check(workspace, kind),
         {:ok, summary} <-
           Hooks.run(config, workspace.name, kind, mode: :explicit, force: !!opts[:force]) do
      {:ok, summary, &HookOutput.render_explicit/1}
    end
  end

  defp lifecycle_cwd_check(_workspace, :setup), do: :ok
  defp lifecycle_cwd_check(workspace, :destroy), do: precheck_destroy_cwd(workspace)

  defp maybe_destroy(_config, _workspace, member, _opts) when not is_nil(member), do: :ok

  defp maybe_destroy(config, workspace, nil, opts) do
    if opts[:destroy] == false do
      :ok
    else
      mode = if opts[:destroy], do: :explicit, else: :auto

      case Hooks.run(config, workspace.name, :destroy, mode: mode) do
        {:ok, summary} ->
          if !!opts[:destroy] or summary.status == :ok or
               Enum.any?(summary.skipped, &String.contains?(&1.reason || "", "not trusted")) do
            HookOutput.render_explicit(summary)
          end

          :ok

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp branch_suffix(plan) do
    deleted = Map.get(plan, :delete_branches, [])
    kept = Map.get(plan, :branches, [])

    [branch_verb(deleted, "deletes"), branch_verb(kept, "keeps")]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> ""
      parts -> " (" <> Enum.join(parts, "; ") <> ")"
    end
  end

  defp branch_verb([], _verb), do: nil
  defp branch_verb([branch], verb), do: "#{verb} branch #{branch_label(branch)}"

  defp branch_verb([first, second], verb) do
    "#{verb} branches #{branch_label(first)}, #{branch_label(second)}"
  end

  defp branch_verb(branches, verb), do: "#{verb} #{length(branches)} branches"

  defp branch_label(%{repo: repo, name: name}), do: "#{repo}:#{name}"

  defp precheck_risky(plan, opts) do
    cond do
      !!opts[:dry_run] or !!opts[:force] -> :ok
      plan.risky == [] -> :ok
      true -> {:error, Teardown.risky_error(plan)}
    end
  end

  # CWD protection is intentionally independent of --force/--yes: destroying
  # the directory you are standing in (or a member checkout containing your
  # shell) is refused unless this is only a dry-run preview.
  defp precheck_cwd(workspace, member, opts) do
    if opts[:dry_run] do
      :ok
    else
      precheck_cwd!(workspace, member)
    end
  end

  defp precheck_cwd!(workspace, nil) do
    if cwd_in_workspace?(workspace) do
      {:error,
       Error.new(:refused, "refusing to remove workspace #{workspace.name} from inside it",
         hint:
           "run from outside the workspace and its member checkouts, or use --dry-run to preview"
       )}
    else
      :ok
    end
  end

  defp precheck_cwd!(workspace, member) do
    if path_within?(cwd(), member.checkout.path) do
      {:error,
       Error.new(
         :refused,
         "refusing to remove member #{Targets.member_name(member)} from inside its checkout",
         hint: "run from outside #{member.checkout.path}, or use --dry-run to preview"
       )}
    else
      _ = workspace
      :ok
    end
  end

  defp precheck_destroy_cwd(workspace) do
    if cwd_in_workspace?(workspace) do
      {:error,
       Error.new(:refused, "refusing to destroy workspace #{workspace.name} from inside it",
         hint: "run from outside the workspace and its member checkouts"
       )}
    else
      :ok
    end
  end

  defp cwd_in_workspace?(workspace) do
    workspace_root =
      case workspace.marker_path do
        path when is_binary(path) -> Path.dirname(path)
        _ -> nil
      end

    workspace_hit =
      is_binary(workspace_root) and path_within?(cwd(), workspace_root)

    member_hit =
      Enum.any?(workspace.members, fn member ->
        path_within?(cwd(), member.checkout.path)
      end)

    workspace_hit or member_hit
  end

  defp cwd, do: Path.expand(Gitspace.EnvSource.cwd!())

  defp path_within?(path, root) when is_binary(root) do
    path = Path.expand(path)
    root = Path.expand(root)
    path == root or String.starts_with?(path, root <> "/")
  end

  defp path_within?(_path, _root), do: false

  defp rm_partial(failures) do
    names = failures |> Enum.map(& &1.repo) |> Enum.uniq() |> Enum.join(", ")

    Error.new(:partial, "workspace removal was partial: #{names}",
      hint: "fix the reported members and re-run",
      details: %{failures: Enum.map(failures, &Map.drop(&1, [:error]))}
    )
  end

  defp env(global, args) do
    case args do
      ["edit" | rest] ->
        edit_env(global, rest)

      ["ls" | rest] ->
        list_env(global, rest)

      ["path" | rest] ->
        path_env(global, rest)

      [] ->
        {:error,
         Error.new(
           :usage,
           "usage: gitspace workspace env edit|ls|path [<workspace>] [--local]"
         )}

      [other | _] ->
        {:error, Error.new(:usage, "unknown workspace env command: #{other}")}
    end
  end

  defp edit_env(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [local: :boolean] ++ Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <-
           env_workspace(rest, config, "gitspace workspace env edit [<workspace>] [--local]"),
         {:ok, paths} <- Env.workspace_paths(workspace),
         {kind, path, mode} = env_file(paths, opts),
         context = Env.edit_context(config, workspace.name),
         context_vars = Env.context_vars(config, workspace.name),
         {:ok, entries} <-
           EnvFile.edit(path, mode: mode, context: context, context_vars: context_vars) do
      {:ok, %{kind: kind, path: path, values: true, entries: entries}, &EnvFile.render_file/1}
    end
  end

  defp list_env(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [local: :boolean] ++ Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <-
           env_workspace(rest, config, "gitspace workspace env ls [<workspace>] [--local]"),
         {:ok, paths} <- Env.workspace_paths(workspace),
         {kind, path, _mode} = env_file(paths, opts),
         context_vars = Env.context_vars(config, workspace.name),
         {:ok, entries} <- Env.file_entries(path, context_vars) do
      level = Helpers.verbosity_level(global, opts)

      {:ok, %{kind: kind, path: path, values: true, entries: entries},
       &EnvFile.render_list(&1, level)}
    end
  end

  defp path_env(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [local: :boolean] ++ Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <-
           env_workspace(rest, config, "gitspace workspace env path [<workspace>] [--local]"),
         {:ok, paths} <- Env.workspace_paths(workspace) do
      {kind, path, _mode} = env_file(paths, opts)
      {:ok, %{kind: kind, path: path}, &EnvFile.render_path/1}
    end
  end

  defp env_file(paths, opts) do
    if opts[:local] do
      {:local, Env.workspace_local_path(paths), 0o600}
    else
      {:env, Env.workspace_env_path(paths), nil}
    end
  end

  defp env_workspace(rest, config, usage) do
    with {:ok, target} <- Helpers.single_target(rest, usage),
         {:ok, workspace} <- Targets.resolve_workspace(config, target) do
      {:ok, workspace}
    end
  end

  defp edit(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, edit_strict()),
         {:ok, target} <- one_arg(rest, "gitspace workspace edit <workspace> [--description D]"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <- Targets.resolve_workspace(config, target),
         {:ok, result} <- Workspaces.edit(config, workspace.name, opts) do
      {:ok, result, &Render.Workspace.render_edit/1}
    end
  end

  defp status(global, args) do
    Inventory.workspace_status(global, args)
  end

  defp edit_strict do
    [description: :string, clear_description: :boolean] ++ Helpers.global_strict()
  end

  defp snooze(args) do
    with {:ok, opts, rest} <- Helpers.parse(args, snooze_strict()),
         {:ok, target} <-
           one_arg(rest, "gitspace workspace snooze <workspace> [--for 7d|--until DATE]"),
         {:ok, until} <- snooze_until(opts),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <- Targets.resolve_workspace(config, target),
         {:ok, result} <- Workspaces.snooze(config, workspace.name, until, reason(opts)) do
      {:ok, result, &Render.Workspace.render_snooze/1}
    end
  end

  defp unsnooze(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- one_arg(rest, "gitspace workspace unsnooze <workspace>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, workspace} <- Targets.resolve_workspace(config, target),
         {:ok, result} <- Workspaces.unsnooze(config, workspace.name) do
      {:ok, result, &Render.Workspace.render_unsnooze/1}
    end
  end

  defp snooze_strict do
    [for: :string, until: :string, reason: :string] ++ Helpers.global_strict()
  end

  defp snooze_until(opts) do
    cond do
      is_binary(opts[:for]) and is_binary(opts[:until]) ->
        {:error, Error.new(:usage, "--for and --until are mutually exclusive")}

      is_binary(opts[:for]) ->
        duration_until(opts[:for])

      is_binary(opts[:until]) ->
        parse_until(opts[:until])

      true ->
        duration_until("7d")
    end
  end

  defp duration_until(value) do
    case Regex.run(~r/^(\d+)([smhdw])$/, String.trim(value)) do
      [_, amount, unit] ->
        seconds =
          String.to_integer(amount) *
            case unit do
              "s" -> 1
              "m" -> 60
              "h" -> 3_600
              "d" -> 86_400
              "w" -> 604_800
            end

        until = DateTime.add(DateTime.utc_now(), seconds, :second)

        if seconds > 0 do
          {:ok, until}
        else
          {:error, Error.new(:usage, "--for must be a positive duration, for example 7d")}
        end

      _ ->
        {:error,
         Error.new(:usage, "invalid --for #{inspect(value)}",
           hint: "use a duration such as 12h, 7d or 2w"
         )}
    end
  end

  defp parse_until(value) do
    value = String.trim(value)
    now = DateTime.utc_now()

    parsed =
      cond do
        match?({:ok, _, _}, DateTime.from_iso8601(value)) ->
          {:ok, datetime, _offset} = DateTime.from_iso8601(value)
          {:ok, datetime}

        match?({:ok, _}, NaiveDateTime.from_iso8601(value)) ->
          {:ok, naive} = NaiveDateTime.from_iso8601(value)
          {:ok, DateTime.from_naive!(naive, "Etc/UTC")}

        match?({:ok, _}, Date.from_iso8601(value)) ->
          {:ok, date} = Date.from_iso8601(value)
          {:ok, DateTime.new!(date, ~T[23:59:59], "Etc/UTC")}

        true ->
          {:error,
           Error.new(:usage, "invalid --until #{inspect(value)}",
             hint: "use 2026-12-31, 2026-12-31T18:00:00Z or a duration with --for"
           )}
      end

    case parsed do
      {:ok, datetime} ->
        if DateTime.compare(datetime, now) == :gt do
          {:ok, datetime}
        else
          {:error, Error.new(:usage, "snooze must end in the future")}
        end

      error ->
        error
    end
  end

  defp reason(opts) do
    case String.trim(opts[:reason] || "") do
      "" -> nil
      reason -> reason
    end
  end

  defp one_arg([arg], _usage), do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp render_help(%{help: help}), do: IO.puts(help)

  @doc false
  def help do
    """
    WORKSPACES AND PROJECTS
      A project is a named set of repositories. A workspace is the on-disk instance
      for one project + topic. `gitspace co` is the normal checkout path; this
      command exists for explicit owned/borrowed member lists, labels, descriptions,
      member directory names and dry runs.

    `workspace add` extends an existing workspace with --own/--borrow members.
    It never creates a workspace; a typo therefore fails instead of silently
    creating a second workspace. `workspace new` remains ensure-only. To attach
    a project's config repository to an existing workspace, pass it as --own.

    `workspace label` manages workspace labels (the only labelable object).

    REMOVAL
      `workspace rm <workspace>` removes every member and tombstones the workspace.
      `workspace rm <workspace>:<member>` removes one membership; removing the last
      one tombstones the workspace. Only explicit member syntax (`<workspace>:<member>`
      or `<project>/<topic>/<member>`) removes one member; paths and `.` always target
      the containing workspace. Removal and `workspace destroy` refuse when the
      current directory is inside the workspace or a member checkout (member removal:
      inside that member); --force/--yes do not bypass this. --dry-run previews from
      anywhere. Borrowed checkouts are unlinked, never deleted.
      Risky owned members are refused unless --force archives their work under
      <data>/trash first. Branches are kept and listed as `branches kept`, in
      --dry-run and after removal. --delete-branch also deletes each owned local
      branch whose commits are already reachable from a remote, a tag or another
      local branch. The default branch and branches checked out elsewhere are
      never deleted. Combined with --force, a branch with commits that exist
      only here is anchored under refs/gitspace/keep/branch/... and then deleted.
      The push target and the remote branch are never touched. When the last
      member is gone the topic directory is removed if it is empty; workspace
      files (.env, .env.local, .envrc, .envrc.local) are removed first, while
      any other file keeps the directory. A project directory that holds only
      its marker is removed too; the project definition stays.

    USAGE
      gitspace workspace new [<project>@]<topic> [--own <repo>[@<ref>]]...
                                    [--borrow <repo>[@<ref>]]... [--from <topic>]
                                    [--branch B] [--base REF] [--as-is]
                                    [--label L]... [--description D]
                                    [--as <repo>=<dir>]... [--fetch] [--dry-run]
                                    [--setup|--no-setup] [--json]
      gitspace workspace add <workspace> [--own <repo>[@<ref>]]...
                                    [--borrow <repo>[@<ref>]]... [--branch B] [--base REF] [--as-is]
                                    [--as <repo>=<dir>]... [--fetch] [--dry-run]
                                    [--setup|--no-setup] [--json]
      gitspace workspace setup [<workspace>] [--force]
      gitspace workspace destroy [<workspace>] [--force]
      gitspace workspace snooze <workspace> [--for 7d|--until DATE] [--reason TEXT]
      gitspace workspace unsnooze <workspace>
      gitspace workspace ls [--project P] [--label L] [--all] [--snoozed]
                            [--refresh] [--verbose|-v|-vv] [--paths] [--json]
      gitspace workspace manifest [TARGET] [--json]
      gitspace workspace label add|rm|set <workspace> ...
      gitspace workspace label ls <workspace> [--verbose|-v|-vv]
      gitspace workspace env edit|ls|path [<workspace>] [--local]
      gitspace workspace env ls [<workspace>] [--local] [--verbose|-v|-vv]
      gitspace workspace edit <workspace> [--description D] [--clear-description]
      gitspace workspace rm <workspace>[:<member>] [--force] [--delete-branch]
                                  [--destroy|--no-destroy] [--dry-run] [--yes] [--json]

    HOOKS
      A member checkout may contain .gitspace/hooks/setup and
      .gitspace/hooks/destroy. They are discovered automatically but run only
      when trusted with `gitspace hooks allow` and allowed by the hooks.auto or
      hooks.destroy ref policy. `workspace setup|destroy` run them explicitly;
      `workspace rm --destroy` runs destroy before a full removal.

    ENVIRONMENT
      Workspace env lives in <workspace>/.env; --local selects
      <workspace>/.env.local (mode 600). `edit` opens $VISUAL/$EDITOR,
      falling back to vi, and requires a terminal. `ls` shows a compact
      KEY/VALUE table by default; -v/--verbose adds the file path header and
      one value block per key, and -vv adds the complete key/value/kind/path
      record. `path` prints the file path for scripts. Without <workspace>, the
      workspace containing the current directory is used. `label ls` prints a
      compact WORKSPACE/LABELS table by default, -v adds labels and description
      as a block, and -vv includes the marker path. Before editing, a generated
      context block with the current file-layer and GITSPACE_* values is
      prepended; secret values are hidden and the next edit replaces the block.

    TARGET
      `vemags@4711` names project and topic; `4711` is a topic whose project is
      inferred from the owned repositories. Topics may contain `/`; `@` is
      reserved and separates project from topic. Workspace commands also accept
      project/topic, paths and `.` inside the workspace or a member checkout (the
      containing workspace); explicit member, project and repository targets are
      rejected with "workspace target required" (workspace rm also accepts explicit
      member targets). Project commands accept project names, project:<name>,
      project paths and `.` inside the project/workspace/member; explicit
      workspace/member/repo targets are rejected with "project target required".

    OWNED MEMBERS
      The branch is derived from the topic using the project template (default
      feature/{topic}) and starts at the project default ref or the repo default.
      The topic is used verbatim in the branch, including '/'; only the
      workspace directory is slugged. --branch overrides the name; --as-is
      checks the ref out unchanged. --from <topic> starts every selected owned
      member from the matching member's current branch in that topic of the same
      project (the source topic must contain every selected owned repo); it
      cannot be combined with explicit --own repo@ref or --as-is. --base records the ref
      the branch rebases onto, which is useful for an existing feature branch;
      it must resolve in every owned member and is rejected for detached
      checkouts. With --from and no --base, the source member's recorded base is
      inherited when present.

    BORROWED MEMBERS
      An existing checkout, symlinked into the workspace at its member name and
      never moved, branched or deleted. Removing the membership removes only the
      symlink. With several checkouts for one repository, select one with repo@ref.

    SNOOZE
      A snoozed workspace is hidden from the inbox and skipped by batch commands
      such as rebase without an explicit target. The default duration is 7 days;
      --until accepts a date or timestamp. Snoozed workspaces show no cached git
      statistics unless they are fresh or explicitly refreshed. An explicit
      workspace target still runs, and rebase --continue/--abort ignores snooze.

    LISTING
      `workspace ls` hides actively snoozed workspaces by default. --all
      includes them, --snoozed lists only them. The default table shows NAME,
      MEMBERS, DIRTY (member checkouts with tracked or untracked changes),
      BEHIND, UNPUSHED, UNMERGED and LABELS. `-v`/`--verbose` prints one block
      per workspace with path, description, member breakdown, labels,
      non-zero changes and optional snooze/stale details. `-vv` prints the
      complete workspace record including member details (name, ownership,
      branch). Zero counts render as a dash; stale or missing status renders
      as `?`. Counters use the cached status; add `--refresh` (or run
      `gitspace ls --refresh`) to update it before printing.

    MANIFEST
      `workspace manifest` prints a machine-readable view of one workspace from
      the normal index/read model, using the same target resolution as show and
      status. It never mutates workspaces, markers or checkouts. Owned paths
      are relative to the workspace root; borrowed paths are absolute. Git
      directories are resolved from each checkout's .git file or directory and
      commondir. A missing or empty index points to `gitspace doctor reindex`.

    MEMBER DIRECTORIES
      Top-level by default. Use --as repo=name to choose a member directory.
      Names are immutable once the member exists.
    """
  end
end

defmodule Gitspace.CLI.Project do
  @moduledoc false

  alias Gitspace.{Env, Error, Inventory, Projects, Repo, Workspaces}
  alias Gitspace.CLI.{EnvFile, Helpers, Output, Progress}

  def run(global, args) do
    case args do
      ["new" | rest] -> new(global, rest)
      ["ls" | rest] -> list(global, rest)
      ["show" | rest] -> show(global, rest)
      ["edit" | rest] -> edit(global, rest)
      ["env" | rest] -> env(global, rest)
      ["secret" | rest] -> secret(global, rest)
      ["config-repo" | rest] -> config_repo(global, rest)
      ["add" | rest] -> add(global, rest)
      ["remove" | rest] -> remove(global, rest)
      ["rm" | rest] -> rm(global, rest)
      [] -> {:ok, %{help: help()}, &render_help/1}
      ["help"] -> {:ok, %{help: help()}, &render_help/1}
      [other | _] -> {:error, Error.new(:usage, "unknown project command: #{other}")}
    end
  end

  defp new(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, new_strict()),
         {:ok, name} <- one_arg(rest, "gitspace project new <name>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <-
           Projects.create(config, name,
             repo: Keyword.get_values(opts, :repo),
             path: opts[:at],
             description: opts[:description],
             branch_template: opts[:branch_template],
             default_ref: opts[:default_ref],
             config_repo: opts[:config_repo]
           ) do
      {:ok, project_map(config, project), &render_show/1}
    end
  end

  defp new_strict do
    [
      repo: :keep,
      at: :string,
      description: :string,
      branch_template: :string,
      default_ref: :string,
      config_repo: :string
    ] ++ Helpers.global_strict()
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, list_strict()),
         :ok <- Helpers.no_extra_args(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      workspaces = Workspaces.list(config)

      workspaces_by_project =
        Enum.group_by(workspaces, fn workspace ->
          case Workspaces.parts(workspace) do
            {nil, topic} -> topic
            {project, _topic} -> project
          end
        end)

      repos = Repo.all(Gitspace.Index.Repository) |> Map.new(&{&1.remote_key, &1})

      projects =
        config
        |> Projects.list()
        |> Enum.map(fn project ->
          project_workspaces = Map.get(workspaces_by_project, project.name, [])

          %{
            name: project.name,
            path: project.path,
            workspaces: length(project_workspaces),
            workspace_names: project_workspaces |> Enum.map(& &1.name) |> Enum.sort(),
            source: project.source,
            description: project.description,
            repos: Enum.map(project.members, &project_ref(repos, &1)),
            config_repo: project_ref(repos, project.config_repo),
            branch_template: project.branch_template,
            default_ref: project.default_ref
          }
        end)

      level = Helpers.verbosity_level(global, opts)

      {:ok, %{projects: projects}, &render_list(&1, level)}
    end
  end

  defp list_strict, do: [verbose: :boolean] ++ Helpers.global_strict()

  defp show(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [refresh: :boolean] ++ Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- project_arg(rest, config, "gitspace project show [<name>]") do
      progress =
        if opts[:refresh], do: Progress.callback(global, "refreshing"), else: nil

      {:ok, project_map(config, project, refresh: opts[:refresh], progress: progress),
       &render_show/1}
    end
  end

  defp config_repo(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, [clear: :boolean] ++ Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project, action} <- config_repo_target(config, rest, opts) do
      case action do
        {:set, selector} ->
          with {:ok, project} <- Projects.set_config_repo(config, project.name, selector) do
            config_repo_result(config, project)
          end

        :clear ->
          with {:ok, project} <- Projects.set_config_repo(config, project.name, nil) do
            config_repo_result(config, project)
          end

        :show ->
          config_repo_result(config, project)
      end
    end
  end

  defp config_repo_target(config, rest, opts) do
    cond do
      opts[:clear] == true and rest == [] ->
        with {:ok, project} <- project_arg([], config, "usage: gitspace project config-repo") do
          {:ok, project, :clear}
        end

      opts[:clear] == true and length(rest) == 1 ->
        with {:ok, project} <- Projects.get(config, hd(rest)) do
          {:ok, project, :clear}
        end

      opts[:clear] ->
        {:error, Error.new(:usage, "usage: gitspace project config-repo [<project>] [--clear]")}

      length(rest) == 0 ->
        with {:ok, project} <- project_arg([], config, "usage: gitspace project config-repo") do
          {:ok, project, :show}
        end

      length(rest) == 1 ->
        with {:ok, project} <- Projects.get(config, hd(rest)) do
          {:ok, project, :show}
        end

      length(rest) == 2 ->
        with {:ok, project} <- Projects.get(config, hd(rest)) do
          {:ok, project, {:set, Enum.at(rest, 1)}}
        end

      true ->
        {:error, Error.new(:usage, "usage: gitspace project config-repo <project> <repo>")}
    end
  end

  defp config_repo_result(_config, project) do
    repos = Repo.all(Gitspace.Index.Repository) |> Map.new(&{&1.remote_key, &1})

    {:ok,
     %{
       project: project.name,
       config_repo: project_ref(repos, project.config_repo)
     }, &render_config_repo/1}
  end

  defp project_ref(_repos, nil), do: nil

  defp project_ref(repos, key) do
    case Map.get(repos, key) do
      nil ->
        %{remote_key: key, slug: nil, remote_url: nil, missing: true}

      repo ->
        %{remote_key: key, slug: repo.slug, remote_url: repo.remote_url, missing: false}
    end
  end

  defp env(global, args) do
    case args do
      ["edit" | rest] -> edit_file(global, rest, :env)
      ["ls" | rest] -> list_file(global, rest, :env)
      ["path" | rest] -> path_file(global, rest, :env)
      [] -> {:error, Error.new(:usage, "usage: gitspace project env edit|ls|path [<project>]")}
      [other | _] -> {:error, Error.new(:usage, "unknown project env command: #{other}")}
    end
  end

  defp secret(global, args) do
    case args do
      ["edit" | rest] -> edit_file(global, rest, :secret)
      ["ls" | rest] -> list_file(global, rest, :secret)
      ["path" | rest] -> path_file(global, rest, :secret)
      [] -> {:error, Error.new(:usage, "usage: gitspace project secret edit|ls|path [<project>]")}
      [other | _] -> {:error, Error.new(:usage, "unknown project secret command: #{other}")}
    end
  end

  defp edit_file(_global, args, kind) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- project_arg(rest, config, "gitspace project #{kind} edit [<project>]"),
         {:ok, paths} <- Env.project_paths(config, project.name),
         path = file_path(paths, kind),
         context = edit_context(config, project, kind),
         context_vars = edit_context_vars(config, project, kind),
         {:ok, entries} <-
           EnvFile.edit(path,
             mode: file_mode(kind),
             context: context,
             context_vars: context_vars
           ) do
      {:ok, %{kind: kind, path: path, values: kind == :env, entries: entries},
       &EnvFile.render_file/1}
    end
  end

  defp list_file(global, args, kind) do
    with {:ok, opts, rest} <- Helpers.parse(args, [values: :boolean] ++ Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- project_arg(rest, config, "gitspace project #{kind} ls [<project>]"),
         {:ok, paths} <- Env.project_paths(config, project.name),
         path = file_path(paths, kind),
         context_vars = Env.context_vars(config, "project:#{project.name}"),
         {:ok, entries} <- Env.file_entries(path, context_vars) do
      show_values = kind == :env or !!opts[:values]
      entries = if show_values, do: entries, else: Enum.map(entries, &%{key: &1.key})
      level = Helpers.verbosity_level(global, opts)

      {:ok, %{kind: kind, path: path, values: show_values, entries: entries},
       &EnvFile.render_list(&1, level)}
    end
  end

  defp path_file(_global, args, kind) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- project_arg(rest, config, "gitspace project #{kind} path [<project>]"),
         {:ok, paths} <- Env.project_paths(config, project.name) do
      {:ok, %{kind: kind, path: file_path(paths, kind)}, &EnvFile.render_path/1}
    end
  end

  defp file_path(paths, :env), do: Env.project_env_path(paths)
  defp file_path(paths, :secret), do: Env.project_secret_path(paths)

  defp file_mode(:secret), do: 0o600
  defp file_mode(:env), do: nil

  defp edit_context(_config, _project, :secret), do: []

  defp edit_context(config, project, :env),
    do: Env.edit_context(config, "project:#{project.name}")

  defp edit_context_vars(_config, _project, :secret), do: nil

  defp edit_context_vars(config, project, :env),
    do: Env.context_vars(config, "project:#{project.name}")

  defp edit(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, edit_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <-
           project_arg(
             rest,
             config,
             "gitspace project edit [<name>] [--description D] [--clear-description]"
           ),
         {:ok, description} <- edited_description(project.description, opts),
         {:ok, project} <- Projects.update(config, project.name, %{description: description}) do
      {:ok, %{project: project.name, path: project.path, description: project.description},
       &render_edit/1}
    end
  end

  defp edit_strict do
    [description: :string, clear_description: :boolean] ++ Helpers.global_strict()
  end

  defp edited_description(existing, opts) do
    cond do
      opts[:clear_description] == true and Keyword.has_key?(opts, :description) ->
        {:error,
         Error.new(:usage, "--clear-description and --description are mutually exclusive")}

      opts[:clear_description] ->
        {:ok, nil}

      Keyword.has_key?(opts, :description) ->
        case String.trim(opts[:description]) do
          "" -> {:ok, nil}
          description -> {:ok, description}
        end

      true ->
        {:ok, existing}
    end
  end

  defp render_edit(data) do
    IO.puts("edited project #{data.project}")
    IO.puts("  path:        #{data.path}")
    IO.puts("  description: #{data.description || "(none)"}")
  end

  defp add(_global, args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, name, repos} <- name_and_repos(rest, "gitspace project add <name> <repo>..."),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- Projects.add_members(config, name, repos) do
      {:ok, project_map(config, project), &render_changed/1}
    end
  end

  defp remove(_global, args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, name, repos} <- name_and_repos(rest, "gitspace project remove <name> <repo>..."),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- Projects.remove_members(config, name, repos) do
      {:ok, project_map(config, project), &render_changed/1}
    end
  end

  defp rm(_global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, rm_strict()),
         {:ok, name} <- one_arg(rest, "gitspace project rm <name>"),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, project} <- Projects.get(config, name),
         :ok <- maybe_ensure_no_workspaces(config, project, opts[:force]),
         workspaces = Enum.count(Workspaces.list(config), &workspace_in_project?(&1, project)),
         :ok <- Projects.delete(config, project.name) do
      {directory_removed, _path} = maybe_remove_directory(project, opts)

      {:ok,
       %{
         project: project.name,
         path: project.path,
         workspaces_kept: workspaces,
         forced: !!opts[:force],
         directory_removed: directory_removed
       }, &render_removed/1}
    end
  end

  defp rm_strict do
    [force: :boolean, keep_directory: :boolean] ++ Helpers.global_strict()
  end

  defp maybe_remove_directory(project, opts) do
    if opts[:keep_directory] do
      {false, project.path}
    else
      Projects.remove_empty_dir(project)
    end
  end

  defp maybe_ensure_no_workspaces(_config, _project, true), do: :ok

  defp maybe_ensure_no_workspaces(config, project, _force),
    do: ensure_no_workspaces(config, project)

  defp ensure_no_workspaces(config, project) do
    case Enum.filter(Workspaces.list(config), &workspace_in_project?(&1, project)) do
      [] ->
        :ok

      workspaces ->
        names = Enum.map(workspaces, & &1.name)

        {:error,
         Error.new(:refused, "project #{project.name} still has workspaces",
           hint: "tear them down first: " <> Enum.join(names, ", "),
           details: %{workspaces: names}
         )}
    end
  end

  defp project_map(config, project, opts \\ []) do
    workspaces = Enum.filter(Workspaces.list(config), &workspace_in_project?(&1, project))

    if opts[:refresh] do
      checkouts =
        Enum.flat_map(workspaces, fn workspace ->
          workspace.members
          |> Enum.map(& &1.checkout)
          |> Enum.reject(&is_nil/1)
        end)

      Inventory.refresh_checkouts(config, checkouts, progress: opts[:progress])
    end

    repos = Repo.all(Gitspace.Index.Repository) |> Map.new(&{&1.remote_key, &1})

    members =
      Enum.map(project.members, fn key ->
        case Map.get(repos, key) do
          nil ->
            %{remote_key: key, slug: nil, missing: true}

          repo ->
            %{remote_key: key, slug: repo.slug, remote_url: repo.remote_url, missing: false}
        end
      end)

    %{
      name: project.name,
      path: project.path,
      description: project.description,
      branch_template: project.branch_template,
      default_ref: project.default_ref,
      source: project.source,
      members: members,
      config_repo: project_ref(repos, project.config_repo),
      workspaces:
        Enum.map(workspaces, fn workspace ->
          %{name: workspace.name, marker_path: workspace.marker_path}
        end)
    }
  end

  defp workspace_in_project?(workspace, project) do
    workspace.name == project.name or String.starts_with?(workspace.name, project.name <> "@")
  end

  defp name_and_repos([name | repos], _usage) when name != "" and repos != [] do
    {:ok, name, repos}
  end

  defp name_and_repos(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp one_arg([arg], _usage), do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp project_arg([name], config, _usage), do: Projects.get(config, name)
  defp project_arg([], config, _usage), do: Projects.current(config)

  defp project_arg(_rest, _config, usage),
    do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp render_list(%{projects: projects}, level) do
    cond do
      level >= 2 ->
        projects
        |> Enum.map(&complete_block/1)
        |> print_blocks()

      level == 1 ->
        projects
        |> Enum.map(&overview_block/1)
        |> print_blocks()

      true ->
        Output.table(
          ["NAME", "WORKSPACES", "PATH"],
          Enum.map(projects, &[&1.name, &1.workspaces, &1.path])
        )
    end
  end

  defp print_blocks([]), do: IO.puts("(none)")
  defp print_blocks(blocks), do: IO.puts(Enum.join(blocks, "\n\n"))

  defp overview_block(project) do
    fields =
      [{"path", project.path}] ++
        optional_field("description", project.description) ++
        [{"repos", {:repos, project.repos}}] ++
        optional_field("config repo", project.config_repo && repo_label(project.config_repo)) ++
        optional_field("branch template", project.branch_template) ++
        optional_field("default ref", project.default_ref) ++
        optional_field("source", if(project.source != "explicit", do: project.source)) ++
        [{"workspaces", Integer.to_string(project.workspaces)}]

    render_block(project.name, fields, Output.columns())
  end

  defp optional_field(_label, nil), do: []
  defp optional_field(_label, ""), do: []
  defp optional_field(label, value), do: [{label, value}]

  defp complete_block(project) do
    fields = [
      {"path", project.path},
      {"description", project.description || "-"},
      {"source", project.source},
      {"config repo", complete_repo_section(project.config_repo)},
      {"repos", complete_repo_section(project.repos)},
      {"branch template", project.branch_template || "-"},
      {"default ref", project.default_ref || "-"},
      {"workspaces", complete_workspaces_section(project.workspace_names)}
    ]

    render_block(project.name, fields, Output.columns())
  end

  defp render_block(title, fields, columns) do
    label_width = fields |> Enum.map(fn {label, _value} -> String.length(label) end) |> Enum.max()

    rendered =
      Enum.flat_map(fields, fn {label, value} ->
        case value do
          {:repos, repos} ->
            lines = wrap_repo_list(repos, max(columns - (label_width + 4), 10))
            render_field(label, label_width, lines)

          {:nested, lines} ->
            ["  #{label}:"] ++ Enum.map(lines, fn line -> "    " <> line end)

          value when is_binary(value) ->
            render_field(label, label_width, String.split(value, "\n"))
        end
      end)

    Enum.join([title | rendered], "\n")
  end

  defp render_field(label, label_width, [first | rest]) do
    prefix = "  " <> String.pad_trailing(label <> ":", label_width + 1) <> " "
    continuation = String.duplicate(" ", label_width + 4)
    [prefix <> first | Enum.map(rest, &(continuation <> &1))]
  end

  defp complete_repo_section(nil), do: "-"
  defp complete_repo_section([]), do: "-"

  defp complete_repo_section(repos) when is_list(repos) do
    {:nested, repo_detail_lines(repos)}
  end

  defp complete_repo_section(repo) when is_map(repo) do
    complete_repo_section([repo])
  end

  defp repo_detail_lines(repos) do
    width =
      repos
      |> Enum.map(&repo_name/1)
      |> Enum.map(&String.length/1)
      |> Enum.max(fn -> 0 end)

    Enum.map(repos, fn repo ->
      String.pad_trailing(repo_name(repo), width) <> "  " <> repo_location(repo)
    end)
  end

  defp complete_workspaces_section([]), do: "-"
  defp complete_workspaces_section(names), do: {:nested, names}

  defp repo_name(%{slug: slug}) when is_binary(slug), do: slug
  defp repo_name(%{remote_key: key}) when is_binary(key), do: key
  defp repo_name(_repo), do: "-"

  defp repo_location(%{missing: true}), do: "(missing)"
  defp repo_location(%{remote_url: url}) when is_binary(url) and url != "", do: url
  defp repo_location(%{remote_url: ""}), do: "(local)"
  defp repo_location(_repo), do: "(no remote)"

  defp repo_label(%{missing: true, remote_key: key}), do: "#{key} (missing)"
  defp repo_label(%{slug: slug}) when is_binary(slug), do: slug
  defp repo_label(%{remote_key: key}), do: key

  defp wrap_repo_list([], _width), do: ["-"]

  defp wrap_repo_list(repos, width) do
    labels = Enum.map(repos, &repo_label/1)
    last = length(labels) - 1

    tokens =
      labels
      |> Enum.with_index()
      |> Enum.map(fn {label, index} -> if index < last, do: label <> ",", else: label end)

    wrap_tokens(tokens, max(width, 10))
  end

  defp wrap_tokens(tokens, width) do
    {lines, current} =
      Enum.reduce(tokens, {[], nil}, fn token, {lines, current} ->
        cond do
          is_nil(current) ->
            {lines, token}

          String.length(current) + 1 + String.length(token) <= width ->
            {lines, current <> " " <> token}

          true ->
            {[current | lines], token}
        end
      end)

    Enum.reverse([current | lines])
    |> Enum.reject(&is_nil/1)
  end

  defp render_show(project) do
    IO.puts("#{project.name}")
    IO.puts("  path:       #{project.path}")
    IO.puts("  source:     #{project.source}")

    if project.description do
      IO.puts("  description: #{project.description}")
    end

    if project.branch_template do
      IO.puts("  branch:     #{project.branch_template}")
    end

    if project.default_ref do
      IO.puts("  default:    #{project.default_ref}")
    end

    if project.config_repo do
      ref = project.config_repo

      IO.puts(
        "  config repo: #{ref.slug || ref.remote_key}#{if ref.missing, do: " (missing)", else: ""}"
      )
    end

    IO.puts("")

    Output.table(
      ["MEMBER", "REMOTE", "STATE"],
      Enum.map(project.members, fn member ->
        [
          member.slug || "-",
          member.remote_key,
          if(member.missing, do: "missing", else: "ok")
        ]
      end)
    )

    if project.workspaces != [] do
      IO.puts("")
      IO.puts("workspaces:")

      Enum.each(project.workspaces, fn workspace ->
        IO.puts("  #{workspace.name}")
      end)
    end
  end

  defp render_config_repo(%{project: project, config_repo: nil}) do
    IO.puts("#{project}: no config repository")
  end

  defp render_config_repo(%{project: project, config_repo: config_repo}) do
    name = config_repo.slug || config_repo.remote_key
    state = if config_repo.missing, do: " (missing)", else: ""
    IO.puts("#{project}: config repository #{name}#{state}")
    if config_repo.remote_url, do: IO.puts("  remote: #{config_repo.remote_url}")
  end

  defp render_changed(project) do
    IO.puts("updated project #{project.name}")
    IO.puts("  path:    #{project.path}")
    IO.puts("  members: #{length(project.members)}")
  end

  defp render_removed(data) do
    directory = if data[:directory_removed], do: "directory removed", else: "directory kept"
    IO.puts("removed project #{data.project}")
    IO.puts("  path: #{data.path} (#{directory})")

    if data.workspaces_kept > 0 do
      IO.puts(
        "  workspaces kept: #{data.workspaces_kept} (run `gitspace doctor reindex` to report them as orphans)"
      )
    end
  end

  defp render_help(%{help: help}), do: IO.puts(help)

  @doc false
  def help do
    """
    USAGE
      gitspace project new <name> [--repo <alias>]... [--at <path>]
                                [--description D] [--branch-template T]
                                [--default-ref REF] [--config-repo <repo>] [--json]
      gitspace project config-repo [<project>] [--clear]
      gitspace project config-repo <project> <repo>
      gitspace project ls [-v|-vv|--verbose] [--json]
      gitspace project show [<name>] [--refresh] [--json]
      gitspace project edit [<name>] [--description D] [--clear-description] [--json]
      gitspace project add <name> <repo>...
      gitspace project remove <name> <repo>...
      gitspace project rm <name> [--force] [--keep-directory] [--json]
      gitspace project env edit|ls|path [<name>]
      gitspace project env ls [<name>] [--verbose|-v|-vv]
      gitspace project secret edit|ls|path [<name>] [--values]
      gitspace project secret ls [<name>] [--values] [--verbose|-v|-vv]

    ENVIRONMENT
      Project env lives in <project.path>/.env; project secrets live in
      <project.path>/.env.secrets (mode 600). `edit` opens $VISUAL/$EDITOR,
      falling back to vi, and requires a terminal. `ls` shows values for env,
      resolved in the project context; secrets show keys only unless --values
      is given. `path` prints the file path for scripts. Without <name>, the
      project containing the current directory is used. `env ls` and `secret
      ls` are compact tables (KEY/VALUE or secret KEY) by default; -v/--verbose
      adds the file path header and one value block per key, and -vv adds the
      complete key/value/kind/path record. Verbosity never reveals secret values
      without --values. Before editing, a generated context block with the
      current file-layer and GITSPACE_* values is prepended; secret values are
      hidden and the next edit replaces the block.

    PATHS
      By default a project lives at projects.root/<name>. --at names the
      project directory itself; it is used verbatim and must end with <name>.

    MEMBERSHIP
      A project is a named set of registered repositories. `add` and `remove`
      change future checkouts only; existing workspaces are never moved.
      `project ls` prints a compact table (name, workspace count, path).
      `-v`/`--verbose` prints one block per project with wrapped repositories,
      config repository, branch template, default ref, description (when set),
      implicit source and workspace count. `-vv` prints the complete definition:
      every field including unset values as `-`, one repository per line with
      its clone URL, config repository with URL, and workspace names.
      `project ls` describes definitions only; live checkout status lives in
      `gitspace ls`, `workspace ls` and `status`.

    CONFIG REPO
      A project can reference one dedicated repository as its versioned
      gitspace config. It is checked out as an owned workspace member with role
      config, follows the topic branch like other members and is not part of
      the normal project member list. Its .gitspace/hooks and .gitspace/tasks
      apply workspace-wide to the non-config members; local member .gitspace
      definitions override config-repo definitions of the same name/kind.
      Changing it on an existing project affects new workspaces; attach it to
      an existing workspace with `workspace add <workspace> --own <config-repo>`.
      Secrets stay in project/workspace env files, not in the config repo.

    REMOVING
      `project rm` refuses while workspaces exist. It removes the definition and
      a directory that holds nothing but the project marker; --keep-directory
      leaves that directory in place. `--force` removes only the definition and
      keeps every checkout directory in place.
    """
  end
end

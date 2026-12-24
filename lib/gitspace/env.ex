defmodule Gitspace.Env do
  @moduledoc """
  Resolves dotenv layers for a project, workspace or checkout.

  Layer order, lowest to highest:

    * the process environment
    * `<project.path>/.env`
    * `<checkout.path>/.env`
    * `<workspace>/.env`
    * `<project.path>/.env.secrets`
    * `<checkout.path>/.env.local`
    * `<workspace>/.env.local`
    * `GITSPACE_*` context variables

  Secrets therefore override same-named non-secrets, files override the
  process environment, and `GITSPACE_*` are reserved and always win.
  Security-sensitive loader and shell-startup variables (`LD_PRELOAD`,
  `LD_LIBRARY_PATH`, `LD_AUDIT`, `BASH_ENV`, `ENV`, `SHELLOPTS`, `BASHOPTS`,
  `PROMPT_COMMAND`, `PS4`) are rejected in dotenv files; `PATH` remains
  intentionally overridable. Dotenv interpolation only sees an allowlisted
  subset of the process environment (`PATH`, `HOME`, `USER`, `LOGNAME`,
  `TMPDIR`, `LANG`, `TERM`, `LC_*`, `XDG_*`) plus `GITSPACE_*` and earlier
  dotenv layers, so checked-out files cannot expand arbitrary parent secrets
  such as `${AWS_SECRET_ACCESS_KEY}`.
  """

  import Ecto.Query

  alias Gitspace.{
    Checkouts,
    Config,
    EnvSource,
    Error,
    Marker,
    Projects,
    Repo,
    Targets,
    Workspaces
  }

  alias Gitspace.Index.{Checkout, Repository, Workspace, WorkspaceMember}

  @key_regex ~r/^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=/m
  @reserved "GITSPACE_"
  @blocked_keys ~w(LD_PRELOAD LD_LIBRARY_PATH LD_AUDIT BASH_ENV ENV SHELLOPTS BASHOPTS PROMPT_COMMAND PS4)
  @interpolatable_process_keys ~w(PATH HOME USER LOGNAME TMPDIR LANG TERM)
  @context_sources [
    "project .env",
    "repo .env",
    "workspace .env",
    "project .env.secrets",
    "repo .env.local",
    "workspace .env.local",
    "gitspace"
  ]
  @secret_sources ["project .env.secrets", "repo .env.local", "workspace .env.local"]

  @type entry :: %{key: String.t(), value: String.t(), source: String.t()}
  @type resolved :: %{
          path: Path.t() | nil,
          context: %{String.t() => String.t()},
          entries: [entry()],
          files: [Path.t()],
          layers: [Path.t()],
          envrc_locals: [Path.t()],
          watch: [Path.t()],
          warnings: [String.t()]
        }

  @spec resolve(Config.t(), String.t(), keyword()) :: {:ok, resolved()} | {:error, Error.t()}
  def resolve(%Config{} = config, target, opts \\ []) do
    with {:ok, resolved} <- Targets.resolve(config, target),
         {:ok, ctx} <- context(config, resolved) do
      project_files = project_files(ctx.project)
      checkout_files = checkout_files(ctx.checkout)
      workspace_files = workspace_files(ctx.workspace)

      layer_entries = [
        {"project .env", project_files[:env]},
        {"repo .env", checkout_files[:env]},
        {"workspace .env", workspace_files[:env]},
        {"project .env.secrets", project_files[:secrets]},
        {"repo .env.local", checkout_files[:local]},
        {"workspace .env.local", workspace_files[:local]}
      ]

      layer_paths =
        layer_entries
        |> Enum.map(fn {_label, path} -> path end)
        |> Enum.filter(&is_binary/1)

      layers =
        layer_entries
        |> Enum.filter(fn {_label, path} -> is_binary(path) and File.exists?(path) end)

      layers = if opts[:no_env], do: [], else: layers
      context = gitspace_vars(ctx)
      process = process_env()
      # A project target has no topic, member or repo. Keep those references
      # literal instead of failing so the project environment stays inspectable.
      base = Map.merge(interpolation_base(), context)

      envrc_locals = envrc_locals(ctx)

      with {:ok, values, sources, files} <- load_layers(layers, base),
           entries <- entries(values, sources, context, process) do
        {:ok,
         %{
           path: ctx.path,
           context: context,
           entries: entries,
           files: files,
           layers: layer_paths,
           envrc_locals: envrc_locals,
           watch:
             (watch_files(ctx, project_files, checkout_files, workspace_files) ++ envrc_locals)
             |> Enum.uniq()
             |> Enum.sort(),
           warnings: []
         }}
      end
    end
  end

  @doc "The env and secret file paths for a project."
  @spec project_paths(Config.t(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def project_paths(%Config{} = config, project_name) do
    with {:ok, project} <- Projects.get(config, project_name) do
      {:ok, project_files(project)}
    end
  end

  @doc "The env and local file paths for a workspace."
  @spec workspace_paths(Workspace.t()) :: {:ok, map()} | {:error, Error.t()}
  def workspace_paths(%Workspace{} = workspace) do
    case workspace_dir(workspace) do
      nil ->
        {:error,
         Error.new(:error, "workspace #{workspace.name} has no recorded path",
           hint: "run `gitspace doctor reindex`"
         )}

      path ->
        {:ok, %{env: Path.join(path, ".env"), local: Path.join(path, ".env.local")}}
    end
  end

  @doc """
  Returns the file-layer and `GITSPACE_*` entries shown above an env file in
  the editor.

  Secret values are replaced by `<hidden>`. The process environment is not
  included.
  """
  @spec edit_context(Config.t(), String.t()) :: [entry()]
  def edit_context(%Config{} = config, target) do
    case resolve(config, target) do
      {:ok, data} ->
        data.entries
        |> Enum.filter(&(&1.source in @context_sources))
        |> Enum.map(fn entry ->
          if entry.source in @secret_sources do
            %{entry | value: "<hidden>"}
          else
            entry
          end
        end)

      {:error, _} ->
        []
    end
  end

  @doc "Returns the `GITSPACE_*` context values for a target, or an empty map."
  @spec context_vars(Config.t(), String.t()) :: %{String.t() => String.t()}
  def context_vars(%Config{} = config, target) do
    with {:ok, resolved} <- Targets.resolve(config, target),
         {:ok, ctx} <- context(config, resolved) do
      gitspace_vars(ctx)
    else
      _ -> %{}
    end
  end

  @doc "Reads one project env or secret file for display."
  @spec file_entries(Path.t(), map() | nil) ::
          {:ok, [%{key: String.t(), value: String.t()}]} | {:error, Error.t()}
  def file_entries(path, context \\ nil) do
    case File.read(path) do
      {:ok, body} ->
        keys = keys_defined(body)

        with :ok <- validate_keys(keys, path) do
          display(path, body, keys, context)
        end

      {:error, :enoent} ->
        {:ok, []}

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot read #{path}", hint: :file.format_error(reason) |> to_string())}
    end
  end

  defp display(path, body, keys, context) do
    case parse(body, interpolation_base(context)) do
      {:ok, parsed} ->
        entries =
          keys
          |> Enum.map(fn key -> %{key: key, value: Map.get(parsed, key, "")} end)
          |> Enum.sort_by(& &1.key)

        {:ok, entries}

      {:error, message} ->
        {:error, parse_error(path, message)}
    end
  end

  @doc "Path used for project env display."
  @spec project_env_path(map()) :: Path.t()
  def project_env_path(paths), do: paths.env

  @doc "Path used for project secret display."
  @spec project_secret_path(map()) :: Path.t()
  def project_secret_path(paths), do: paths.secrets

  @doc "Path used for workspace env display."
  @spec workspace_env_path(map()) :: Path.t()
  def workspace_env_path(paths), do: paths.env

  @doc "Path used for workspace local env display."
  @spec workspace_local_path(map()) :: Path.t()
  def workspace_local_path(paths), do: paths.local

  defp context(_config, {:project, project}) do
    {:ok, %{project: project, workspace: nil, member: nil, checkout: nil, path: project.path}}
  end

  defp context(config, {:workspace, workspace}) do
    with {:ok, project} <- project_for(config, workspace),
         {:ok, path} <- workspace_path(workspace) do
      {:ok,
       %{
         project: project,
         workspace: workspace,
         member: nil,
         checkout: nil,
         path: path
       }}
    end
  end

  defp context(config, {:member, workspace, member}) do
    with {:ok, project} <- project_for(config, workspace) do
      {:ok,
       %{
         project: project,
         workspace: workspace,
         member: member,
         checkout: member.checkout,
         path: member.checkout.path
       }}
    end
  end

  defp context(config, {:checkout, checkout}) do
    case memberships(checkout.id) do
      [] ->
        {:ok,
         %{project: nil, workspace: nil, member: nil, checkout: checkout, path: checkout.path}}

      [member] ->
        workspace = member.workspace

        with {:ok, project} <- project_for(config, workspace) do
          {:ok,
           %{
             project: project,
             workspace: workspace,
             member: member,
             checkout: checkout,
             path: checkout.path
           }}
        end

      many ->
        {:error,
         Error.new(:ambiguous, "#{checkout.path} is a member of #{length(many)} workspaces",
           hint: "use a workspace:member target to choose the env context"
         )}
    end
  end

  defp context(config, {:repo, repo}) do
    case Checkouts.list(config, repo: repo.slug) do
      [checkout] ->
        context(config, {:checkout, checkout})

      [] ->
        {:error,
         Error.new(:not_found, "no indexed checkouts for #{repo.slug}",
           hint: "create one with `gitspace checkout #{repo.slug} --topic ...`"
         )}

      many ->
        {:error,
         Error.new(:ambiguous, "#{repo.slug} has #{length(many)} checkouts",
           hint: "use a workspace:member or checkout target"
         )}
    end
  end

  defp context(_config, _resolved) do
    {:error,
     Error.new(
       :usage,
       "env needs a project, workspace, workspace:member, checkout or repo target"
     )}
  end

  defp project_for(config, workspace) do
    case Workspaces.parts(workspace) do
      {name, _topic} when is_binary(name) -> Projects.get(config, name)
      _ -> {:error, Error.new(:error, "workspace #{workspace.name} has no project")}
    end
  end

  defp workspace_path(workspace) do
    case workspace_dir(workspace) do
      nil ->
        {:error,
         Error.new(:error, "workspace #{workspace.name} has no recorded path",
           hint: "run `gitspace doctor reindex`"
         )}

      path ->
        {:ok, path}
    end
  end

  defp workspace_dir(%Workspace{marker_path: marker}) when is_binary(marker),
    do: Path.expand(Path.dirname(marker))

  defp workspace_dir(_workspace), do: nil

  defp config_repo_path(%Workspace{members: members}) when is_list(members) do
    case Enum.find(members, &(&1.role == "config")) do
      %WorkspaceMember{checkout: %Checkout{path: path}} when is_binary(path) -> abs_path(path)
      _ -> nil
    end
  end

  defp config_repo_path(%Workspace{id: id}) when is_binary(id) do
    from(m in WorkspaceMember,
      join: c in assoc(m, :checkout),
      where: m.workspace_id == ^id and m.role == "config",
      select: c.path
    )
    |> Repo.one()
    |> abs_path()
  end

  defp config_repo_path(_workspace), do: nil

  defp project_path(%Projects{path: path}) when is_binary(path), do: Path.expand(path)

  defp project_path(_project), do: nil

  defp abs_path(path) when is_binary(path), do: Path.expand(path)

  defp abs_path(_path), do: nil

  defp memberships(checkout_id) do
    from(m in WorkspaceMember,
      join: w in assoc(m, :workspace),
      where: m.checkout_id == ^checkout_id,
      where: w.state == "active",
      preload: [:workspace]
    )
    |> Repo.all()
  end

  defp project_files(nil), do: %{}

  defp project_files(%Projects{path: path}) when is_binary(path) do
    %{env: Path.join(path, ".env"), secrets: Path.join(path, ".env.secrets")}
  end

  defp checkout_files(nil), do: %{}

  defp checkout_files(%Checkout{path: path}) when is_binary(path) do
    %{env: Path.join(path, ".env"), local: Path.join(path, ".env.local")}
  end

  defp workspace_files(nil), do: %{}

  defp workspace_files(%Workspace{marker_path: marker}) when is_binary(marker) do
    path = Path.dirname(marker)
    %{env: Path.join(path, ".env"), local: Path.join(path, ".env.local")}
  end

  defp watch_files(ctx, project_files, checkout_files, workspace_files) do
    project = Map.values(project_files)

    repo =
      cond do
        map_size(checkout_files) > 0 ->
          Map.values(checkout_files)

        match?(%Workspace{}, ctx.workspace) ->
          Enum.flat_map(ctx.workspace.members, fn member ->
            member.checkout |> checkout_files() |> Map.values()
          end)

        true ->
          []
      end

    marker =
      case ctx.workspace do
        %Workspace{marker_path: path} when is_binary(path) -> [path]
        _ -> []
      end

    (project ++ repo ++ Map.values(workspace_files) ++ marker)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Local shell hooks sourced by the generated `.envrc`, in deterministic
  # layer order matching `.env.local`: project, member checkout/repo, workspace.
  defp envrc_locals(ctx) do
    project =
      case ctx.project do
        %Projects{path: path} when is_binary(path) -> Path.join(path, ".envrc.local")
        _ -> nil
      end

    checkout =
      case ctx.checkout do
        %Checkout{path: path} when is_binary(path) -> Path.join(path, ".envrc.local")
        _ -> nil
      end

    workspace =
      case ctx.workspace do
        %Workspace{} = ws ->
          case workspace_dir(ws) do
            nil -> nil
            path -> Path.join(path, ".envrc.local")
          end

        _ ->
          nil
      end

    [project, checkout, workspace]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp gitspace_vars(ctx) do
    {topic, project_name} =
      case ctx.workspace do
        %Workspace{} = workspace ->
          {project, topic} = Workspaces.parts(workspace)
          {topic, project}

        _ ->
          {nil, ctx.project && ctx.project.name}
      end

    repo =
      case ctx.checkout do
        %Checkout{repository: %Repository{} = repo} -> repo
        %Checkout{repository_id: id} when is_binary(id) -> Repo.get(Repository, id)
        _ -> nil
      end

    member_name =
      case ctx.member do
        %WorkspaceMember{} = member -> member.name || (repo && repo.slug)
        _ -> nil
      end

    labels = workspace_labels(ctx.workspace)

    %{
      "GITSPACE_PROJECT" => project_name,
      "GITSPACE_TOPIC" => topic,
      "GITSPACE_WORKSPACE" => ctx.workspace && ctx.workspace.name,
      "GITSPACE_MEMBER" => member_name,
      "GITSPACE_REPO" => repo && repo.slug,
      "GITSPACE_BRANCH" => ctx.checkout && ctx.checkout.branch,
      "GITSPACE_PATH" => abs_path(ctx.path),
      "GITSPACE_PROJECT_PATH" => project_path(ctx.project),
      "GITSPACE_WORKSPACE_PATH" => workspace_dir(ctx.workspace),
      "GITSPACE_CONFIG_REPO" => config_repo_path(ctx.workspace),
      "GITSPACE_IDENTITY" => repo && repo.remote_key,
      "GITSPACE_BASE" => workspace_base(ctx.workspace),
      "GITSPACE_ID" => workspace_id(ctx.workspace),
      "GITSPACE_LABELS" => labels && Jason.encode!(labels),
      "GITSPACE_ROLE" => role_from_labels(labels)
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) or value == "" end)
    |> Map.new(fn {key, value} -> {key, to_string(value)} end)
  end

  defp workspace_labels(%Workspace{labels: labels}) when is_list(labels) do
    labels
    |> Enum.map(fn
      %{label: label} when is_binary(label) -> label
      label when is_binary(label) -> label
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp workspace_labels(_workspace), do: nil

  # Deterministic role priority: sorted labels, first non-empty role:<value>.
  # This matches the coding agent's fallback precedence for env-provided labels.
  defp role_from_labels(labels) when is_list(labels) do
    Enum.find_value(labels, fn label ->
      case String.split(label, ":", parts: 2) do
        ["role", value] when value != "" -> value
        _ -> nil
      end
    end)
  end

  defp role_from_labels(_labels), do: nil

  defp workspace_base(%Workspace{marker_path: marker_path}) when is_binary(marker_path) do
    case Marker.read(Path.dirname(marker_path)) do
      {:ok, %{"members" => members}} ->
        members
        |> Enum.map(& &1["ref"])
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()
        |> case do
          [ref] -> ref
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp workspace_base(_workspace), do: nil

  defp workspace_id(%Workspace{name: name}) when is_binary(name) do
    :crypto.hash(:sha256, name)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 10)
  end

  defp workspace_id(_workspace), do: nil

  @doc false
  @spec process_env() :: %{String.t() => String.t()}
  def process_env do
    env = EnvSource.all()

    if burrito_runtime?(env) do
      env =
        env
        |> Map.reject(fn {key, _value} -> burrito_runtime_var?(key) end)

      case env["PATH"] do
        nil ->
          env

        path ->
          cleaned =
            path
            |> String.split(":")
            |> Enum.reject(&String.contains?(&1, "/.burrito/"))
            |> Enum.join(":")

          Map.put(env, "PATH", cleaned)
      end
    else
      env
    end
  end

  @doc false
  @spec child_process_env() :: %{String.t() => String.t() | nil}
  def child_process_env do
    all = EnvSource.all()
    cleaned = process_env()
    removed = Map.new(Map.keys(all) -- Map.keys(cleaned), fn key -> {key, nil} end)
    Map.merge(removed, cleaned)
  end

  # A Burrito-wrapped gitspace sets these variables for its own embedded
  # release. They must not leak into tasks/hooks/exec/shell children: a child
  # `mix` or `elixir` would otherwise try to boot from the extracted gitspace
  # payload and fail looking for its bootfile. Only strip when we are actually
  # running under Burrito; normal Erlang/Elixir release shells legitimately
  # use ROOTDIR/BINDIR/RELEASE_*.
  defp burrito_runtime?(env) do
    env["__BURRITO"] not in [nil, ""] or
      (env["PATH"] || "")
      |> String.split(":")
      |> Enum.any?(&String.contains?(&1, "/.burrito/"))
  end

  defp burrito_runtime_var?(key) do
    key in ["__BURRITO", "ROOTDIR", "BINDIR"] or
      String.starts_with?(key, "__BURRITO_") or
      String.starts_with?(key, "RELEASE_")
  end

  defp interpolation_base(context \\ nil) do
    placeholders =
      Map.new(
        [
          "GITSPACE_PROJECT",
          "GITSPACE_TOPIC",
          "GITSPACE_WORKSPACE",
          "GITSPACE_MEMBER",
          "GITSPACE_REPO",
          "GITSPACE_BRANCH",
          "GITSPACE_PATH",
          "GITSPACE_PROJECT_PATH",
          "GITSPACE_WORKSPACE_PATH",
          "GITSPACE_CONFIG_REPO",
          "GITSPACE_IDENTITY",
          "GITSPACE_BASE",
          "GITSPACE_ID",
          "GITSPACE_LABELS",
          "GITSPACE_ROLE"
        ],
        fn key -> {key, "${#{key}}"} end
      )

    base = Map.merge(interpolation_process_env(), placeholders)

    case context do
      %{} = context -> Map.merge(base, context)
      _ -> base
    end
  end

  defp interpolation_process_env do
    process_env()
    |> Enum.filter(fn {key, _value} ->
      key in @interpolatable_process_keys or
        String.starts_with?(key, "LC_") or
        String.starts_with?(key, "XDG_")
    end)
    |> Map.new()
  end

  defp load_layers(layers, base) do
    Enum.reduce_while(layers, {:ok, %{}, %{}, []}, fn {source, path},
                                                      {:ok, values, sources, files} ->
      case load_layer(source, path, base, values) do
        {:ok, new_values} ->
          values = Map.merge(values, new_values)
          new_sources = Map.new(new_values, fn {key, _} -> {key, source} end)
          sources = Map.merge(sources, new_sources)
          {:cont, {:ok, values, sources, [path | files]}}

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, values, sources, files} -> {:ok, values, sources, Enum.reverse(files)}
      {:error, error} -> {:error, error}
    end
  end

  defp validate_keys(keys, path, source \\ nil)

  defp validate_keys(keys, path, source) do
    cond do
      Enum.any?(keys, &String.starts_with?(&1, @reserved)) ->
        label = if source, do: " in #{source}", else: ""

        {:error,
         Error.new(:invalid_config, "reserved GITSPACE_ variable#{label}",
           hint: "remove GITSPACE_* assignments from #{path}"
         )}

      blocked = Enum.find(keys, &(&1 in @blocked_keys)) ->
        {:error,
         Error.new(:invalid_config, "blocked security-sensitive variable #{blocked} in #{path}",
           hint:
             "remove #{blocked} from #{path}; gitspace refuses dotenv values for loader and shell startup variables"
         )}

      true ->
        :ok
    end
  end

  @doc false
  @spec blocked_key?(String.t()) :: boolean()
  def blocked_key?(key), do: key in @blocked_keys

  defp load_layer(source, path, base, values) do
    case File.read(path) do
      {:ok, body} ->
        keys = keys_defined(body)

        with :ok <- validate_keys(keys, path, source) do
          interp_base = Map.merge(values, base)

          case parse(body, interp_base) do
            {:ok, parsed} ->
              {:ok, Map.new(keys, fn key -> {key, Map.get(parsed, key, "")} end)}

            {:error, message} ->
              {:error, parse_error(path, message)}
          end
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot read #{path}", hint: :file.format_error(reason) |> to_string())}
    end
  end

  @doc false
  def refuse_shell(_cmd, _args, _opts), do: {"", 1}

  defp parse(body, base) do
    Dotenvy.Parser.parse(body, base, sys_cmd_fn: &__MODULE__.refuse_shell/3)
  end

  defp keys_defined(body) do
    @key_regex
    |> Regex.scan(body, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  defp entries(values, sources, context, process) do
    keys =
      (Map.keys(values) ++ Map.keys(context))
      |> Enum.uniq()

    Enum.map(keys, fn key ->
      cond do
        Map.has_key?(context, key) ->
          %{key: key, value: context[key], source: "gitspace"}

        Map.has_key?(values, key) ->
          %{key: key, value: Map.get(values, key, ""), source: Map.get(sources, key, "?")}

        Map.has_key?(process, key) ->
          %{key: key, value: process[key], source: "process"}

        true ->
          %{key: key, value: "", source: "?"}
      end
    end)
    |> Enum.sort_by(& &1.key)
  end

  defp parse_error(path, message) do
    hint =
      if String.contains?(message, "Command ") do
        "command substitution is not allowed in dotenv files"
      else
        nil
      end

    Error.new(:invalid_config, "cannot parse #{path}: #{message}", hint: hint)
  end
end

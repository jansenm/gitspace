defmodule Gitspace.Tasks do
  @moduledoc """
  Repository-defined tasks and their cross-repository dependencies.

  Tasks live in `.gitspace/tasks/<name>` (an executable script) and in
  `.gitspace/tasks.toml` (a `run` command plus metadata). Scripts win over a
  TOML `run` command, but TOML still contributes dependencies and descriptions.

  Dependencies are declared in the dependent task:

      [tasks.build]
      run = "mvn install"
      wants = ["vemagshub"]          # optional: build it first when present
      needs = ["shared-protos"]      # required: fail when absent

  A bare repository name means the same task name; `repo:task` names a
  different task. Both `.gitspace/tasks` and `.gitspace/tasks.toml` are
  repository code and must be trusted before they execute.
  """

  import Bitwise, only: [band: 2]

  alias Gitspace.{Config, Error, Scripts, Targets, Trust}
  alias Gitspace.Index.Workspace

  @task_dir ".gitspace/tasks"
  @toml_file ".gitspace/tasks.toml"
  @trust_path ".gitspace/tasks"
  @name ~r/^[A-Za-z0-9._-][A-Za-z0-9._:-]*$/

  defstruct [
    :name,
    :repo,
    :identity,
    :origin,
    :member,
    :checkout,
    :script,
    :command,
    :description,
    :source,
    :path,
    :hash,
    :trusted,
    :executable,
    :source_checkout,
    wants: [],
    needs: []
  ]

  @type t :: %__MODULE__{
          name: String.t(),
          repo: String.t() | nil,
          identity: String.t(),
          origin: :local | :config,
          member: String.t(),
          checkout: Path.t(),
          script: Path.t() | nil,
          command: String.t() | nil,
          description: String.t() | nil,
          source: :script | :toml,
          path: Path.t() | nil,
          hash: String.t() | nil,
          trusted: boolean(),
          executable: boolean(),
          source_checkout: Path.t() | nil,
          wants: [String.t()],
          needs: [String.t()]
        }

  @type plan :: %{
          workspace: Workspace.t(),
          task: String.t(),
          roots: [term()],
          nodes: %{term() => t()},
          order: [term()],
          deps: %{term() => [term()]},
          skipped: [map()]
        }

  @spec discover(Config.t(), String.t()) ::
          {:ok, %{workspace: Workspace.t(), tasks: [t()]}} | {:error, Error.t()}
  def discover(%Config{} = config, target) do
    with {:ok, {workspace, member}} <- Targets.workspace_context(config, target) do
      targets = target_members(workspace, member)
      config_member = Enum.find(workspace.members, &(&1.role == "config"))

      targets
      |> Enum.reduce_while({:ok, []}, fn current, {:ok, acc} ->
        with {:ok, local} <- discover_member(config, current),
             {:ok, inherited} <- discover_config_tasks(config, config_member, current) do
          tasks = merge_by_name(inherited, local)
          {:cont, {:ok, acc ++ tasks}}
        else
          {:error, error} -> {:halt, {:error, error}}
        end
      end)
      |> case do
        {:ok, tasks} -> {:ok, %{workspace: workspace, member: member, tasks: tasks}}
        error -> error
      end
    end
  end

  defp target_members(workspace, nil), do: Enum.reject(workspace.members, &(&1.role == "config"))
  defp target_members(_workspace, %{role: "config"}), do: []
  defp target_members(_workspace, member), do: [member]

  defp discover_config_tasks(_config, nil, _target), do: {:ok, []}

  defp discover_config_tasks(config, config_member, target) do
    discover_tasks_source(config, config_member, target, :config)
  end

  defp merge_by_name(inherited, local) do
    local_names = MapSet.new(local, & &1.name)

    (Enum.reject(inherited, &MapSet.member?(local_names, &1.name)) ++ local)
    |> Enum.sort_by(& &1.name)
  end

  @doc "Trusts every task definition in the target."
  @spec allow(Config.t(), String.t()) :: {:ok, [t()]} | {:error, Error.t()}
  def allow(%Config{} = config, target) do
    with {:ok, %{tasks: tasks}} <- discover(config, target) do
      tasks
      |> Enum.uniq_by(& &1.identity)
      |> Enum.reduce_while({:ok, []}, fn task, {:ok, allowed} ->
        if is_binary(task.hash) do
          case Trust.allow(config, task.identity, @trust_path, task.hash) do
            :ok -> {:cont, {:ok, [task | allowed]}}
            {:error, error} -> {:halt, {:error, error}}
          end
        else
          {:halt,
           {:error,
            Error.new(
              :refused,
              "cannot trust tasks for #{task.repo || task.member}: task definitions are unreadable or contain symlinks",
              hint: "remove symlinks from #{Path.join(task.checkout, ".gitspace")}"
            )}}
        end
      end)
      |> case do
        {:ok, allowed} -> {:ok, Enum.reverse(allowed)}
        error -> error
      end
    end
  end

  @doc "Revokes trust for every repository with tasks in the target."
  @spec revoke(Config.t(), String.t()) :: {:ok, [t()]} | {:error, Error.t()}
  def revoke(%Config{} = config, target) do
    with {:ok, %{tasks: tasks}} <- discover(config, target) do
      tasks
      |> Enum.uniq_by(& &1.identity)
      |> Enum.each(fn task -> Trust.revoke(config, task.identity, @trust_path) end)

      {:ok, tasks}
    end
  end

  @doc "Builds the dependency plan for one task in the target."
  @spec plan(Config.t(), String.t(), String.t(), keyword()) ::
          {:ok, plan()} | {:error, Error.t()}
  def plan(%Config{} = config, target, task_name, opts \\ []) do
    with {:ok, %{workspace: workspace, member: member, tasks: tasks}} <- discover(config, target),
         {:ok, nodes} <- index(tasks),
         by_repo = tasks |> Enum.reject(&is_nil(&1.repo)) |> Enum.group_by(& &1.repo, & &1.member),
         {:ok, roots} <- roots(workspace, member, nodes, task_name, opts) do
      state = %{
        nodes: nodes,
        by_repo: by_repo,
        visited: MapSet.new(),
        visiting: MapSet.new(),
        stack: [],
        order: [],
        deps: %{},
        skipped: [],
        excluded: name_set(opts[:exclude]),
        no_deps: !!opts[:no_deps]
      }

      case visit_all(roots, state) do
        {:ok, state} ->
          {:ok,
           %{
             workspace: workspace,
             task: task_name,
             roots: roots,
             nodes: nodes,
             order: Enum.reverse(state.order),
             deps: state.deps,
             skipped: Enum.reverse(state.skipped)
           }}

        error ->
          error
      end
    end
  end

  @doc """
  Runs a plan.

  The caller renders the summary and decides the exit code. Execution stops at
  the first failure unless `keep_going: true`; tasks that depend on a failed
  task are skipped. With `jobs > 1`, independent tasks of one dependency level
  run concurrently.
  """
  @spec run(Config.t(), plan(), keyword()) :: map()
  def run(%Config{} = config, plan, opts \\ []) do
    jobs = max(opts[:jobs] || 1, 1)
    args = opts[:args] || []
    keep_going = !!opts[:keep_going]
    print = Keyword.get(opts, :print, true)
    capture? = opts[:output] == :capture or jobs > 1

    result =
      if jobs > 1 do
        run_parallel(config, plan, args, jobs, keep_going, print)
      else
        run_sequential(config, plan, args, keep_going, print, capture?)
      end

    %{
      ran: Enum.reverse(result.ran),
      failed: Enum.reverse(result.failed),
      skipped: Enum.reverse(result.skipped)
    }
  end

  defp run_sequential(config, plan, args, keep_going, print, capture?) do
    mode = if capture?, do: :capture, else: :stream

    Enum.reduce_while(
      plan.order,
      initial_state(plan),
      fn key, acc ->
        task = Map.fetch!(plan.nodes, key)

        cond do
          failed_dependency?(plan, key, acc.failed_keys) ->
            acc = add_failed(acc, task, "dependency failed", nil)
            if keep_going, do: {:cont, acc}, else: {:halt, acc}

          true ->
            if print and mode == :stream, do: IO.puts("== #{task.member}:#{task.name}")
            task_args = if key in plan.roots, do: args, else: []

            case execute(config, plan.workspace, task, task_args, mode) do
              {:ok, output} ->
                if print and mode == :capture, do: print_output(task, output)
                {:cont, add_ran(acc, task, output)}

              {:failure, reason, output} ->
                if print and mode == :capture, do: print_output(task, output)
                acc = add_failed(acc, task, reason, output)

                if keep_going, do: {:cont, acc}, else: {:halt, acc}
            end
        end
      end
    )
  end

  defp run_parallel(config, plan, args, jobs, keep_going, print) do
    plan
    |> levels()
    |> Enum.reduce_while(initial_state(plan), fn keys, acc ->
      {blocked, runnable} =
        Enum.split_with(keys, &failed_dependency?(plan, &1, acc.failed_keys))

      acc =
        Enum.reduce(blocked, acc, fn key, acc ->
          add_failed(acc, Map.fetch!(plan.nodes, key), "dependency failed", nil)
        end)

      {acc, failed?} = run_level(config, plan, runnable, args, jobs, print, acc)

      if failed? and not keep_going do
        {:halt, acc}
      else
        {:cont, acc}
      end
    end)
  end

  defp run_level(config, plan, keys, args, jobs, print, acc) do
    results =
      keys
      |> Task.async_stream(
        fn key ->
          task = Map.fetch!(plan.nodes, key)
          task_args = if key in plan.roots, do: args, else: []

          try do
            {key, execute(config, plan.workspace, task, task_args, :capture)}
          rescue
            error -> {key, {:failure, Exception.message(error), nil}}
          catch
            kind, reason -> {key, {:failure, "#{kind}: #{inspect(reason)}", nil}}
          end
        end,
        max_concurrency: jobs,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn
        {:ok, result} -> result
        {:exit, reason} -> {:exit, reason}
      end)

    Enum.reduce(results, {acc, false}, fn
      {key, {:ok, output}}, {acc, failed?} ->
        task = Map.fetch!(plan.nodes, key)
        if print, do: print_output(task, output)
        {add_ran(acc, task, output), failed?}

      {key, {:failure, reason, output}}, {acc, _failed?} ->
        task = Map.fetch!(plan.nodes, key)
        if print, do: print_output(task, output)
        {add_failed(acc, task, reason, output), true}

      {:exit, reason}, {acc, _failed?} ->
        failure = %{
          member: "-",
          task: "-",
          reason: "task process exited: #{inspect(reason)}",
          output: nil
        }

        {%{acc | failed: [failure | acc.failed]}, true}
    end)
  end

  defp levels(plan) do
    levels =
      Enum.reduce(plan.order, %{}, fn key, levels ->
        deps = Map.get(plan.deps, key, [])
        level = 1 + Enum.max(Enum.map(deps, &Map.get(levels, &1, 0)), fn -> 0 end)
        Map.put(levels, key, level)
      end)

    plan.order
    |> Enum.group_by(&Map.fetch!(levels, &1))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp initial_state(plan) do
    %{ran: [], failed: [], skipped: Enum.reverse(plan.skipped), failed_keys: MapSet.new()}
  end

  defp add_ran(acc, task, output) do
    entry = %{
      member: task.member,
      task: task.name,
      source: Atom.to_string(task.source),
      path: task.path,
      output: output
    }

    %{acc | ran: [entry | acc.ran]}
  end

  defp add_failed(acc, task, reason, output) do
    entry = %{
      member: task.member,
      task: task.name,
      source: Atom.to_string(task.source),
      path: task.path,
      reason: reason,
      output: output
    }

    %{
      acc
      | failed: [entry | acc.failed],
        failed_keys: MapSet.put(acc.failed_keys, {task.member, task.name})
    }
  end

  defp print_output(task, output) do
    IO.puts("== #{task.member}:#{task.name}")

    if is_binary(output) and output != "" do
      IO.write(output)
      unless String.ends_with?(output, "\n"), do: IO.write("\n")
    end
  end

  defp discover_member(%Config{} = config, member) do
    discover_tasks_source(config, member, member, :local)
  end

  defp discover_tasks_source(%Config{} = config, source_member, target_member, origin) do
    source_checkout = source_member.checkout
    target_checkout = target_member.checkout
    source_repo = source_checkout.repository
    target_repo = target_checkout.repository
    root = source_checkout.path
    script_dir = Path.join(root, @task_dir)
    toml_path = Path.join(root, @toml_file)

    identity =
      case origin do
        :config -> (source_repo && source_repo.remote_key) || root
        :local -> (target_repo && target_repo.remote_key) || target_checkout.path
      end

    member_name =
      target_member.name || (target_repo && target_repo.slug) ||
        Path.basename(target_checkout.path)

    repo_name = target_repo && target_repo.slug

    with :ok <- ensure_gitspace_dir(root),
         {:ok, entries} <- read_toml(toml_path),
         {:ok, scripts} <- scripts(script_dir) do
      hash =
        case hash(root) do
          :invalid -> nil
          value -> value
        end

      trusted = is_binary(hash) and Trust.trusted?(config, identity, @trust_path, hash)

      names =
        entries
        |> Map.keys()
        |> Kernel.++(Map.keys(scripts))
        |> Enum.uniq()
        |> Enum.sort()

      tasks =
        Enum.map(names, fn name ->
          entry = Map.get(entries, name, %{})
          script = Map.get(scripts, name)
          command = entry["run"]

          %__MODULE__{
            name: name,
            repo: repo_name,
            identity: identity,
            origin: origin,
            member: member_name,
            checkout: target_checkout.path,
            source_checkout: root,
            script: script,
            command: command,
            description: entry["description"],
            source: if(script, do: :script, else: :toml),
            path: script || toml_path,
            hash: hash,
            trusted: trusted,
            executable: if(script, do: executable?(script), else: true),
            wants: entry["wants"] || [],
            needs: entry["needs"] || []
          }
        end)

      case Enum.find(tasks, &(is_nil(&1.script) and is_nil(&1.command))) do
        nil ->
          {:ok, tasks}

        task ->
          {:error,
           Error.new(:invalid_config, "task #{task.name} has no script and no run command",
             hint: "add .gitspace/tasks/#{task.name} or [tasks.#{task.name}] run = ..."
           )}
      end
    end
  end

  defp read_toml(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        with {:ok, body} <- File.read(path),
             {:ok, data} <- decode_toml(body, path),
             {:ok, tasks} <- tasks_table(data, path) do
          validate_tasks(tasks, path)
        end

      {:error, :enoent} ->
        {:ok, %{}}

      {:ok, %File.Stat{type: :symlink}} ->
        {:error,
         Error.new(:invalid_config, "task definition is a symlink: #{path}",
           hint: "use a regular file for .gitspace/tasks.toml"
         )}

      {:ok, _stat} ->
        {:error, Error.new(:invalid_config, "task definition is not a regular file: #{path}")}

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot read #{path}", hint: :file.format_error(reason) |> to_string())}
    end
  end

  defp decode_toml(body, path) do
    case TomlElixir.decode(body) do
      {:ok, data} when is_map(data) ->
        {:ok, data}

      {:ok, _other} ->
        {:error, Error.new(:invalid_config, "invalid tasks file: #{path}")}

      {:error, reason} ->
        {:error, Error.new(:invalid_config, "cannot parse #{path}", hint: to_string(reason))}
    end
  rescue
    error ->
      {:error, Error.new(:invalid_config, "cannot parse #{path}", hint: Exception.message(error))}
  end

  defp tasks_table(data, path) do
    case Map.get(data, "tasks", %{}) do
      tasks when is_map(tasks) ->
        {:ok, tasks}

      _other ->
        {:error,
         Error.new(:invalid_config, "tasks must be a table in #{path}",
           hint: "use [tasks.<name>]"
         )}
    end
  end

  defp validate_tasks(tasks, path) do
    Enum.reduce_while(tasks, {:ok, %{}}, fn {name, entry}, {:ok, acc} ->
      with :ok <- validate_name(name, path),
           :ok <- validate_entry(name, entry, path) do
        {:cont, {:ok, Map.put(acc, name, entry)}}
      else
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp validate_name(name, path) do
    if is_binary(name) and name not in [".", ".."] and Regex.match?(@name, name) do
      :ok
    else
      {:error,
       Error.new(:invalid_config, "invalid task name #{inspect(name)} in #{path}",
         hint:
           "use letters, digits, dots, colons, underscores and dashes; do not start with a colon"
       )}
    end
  end

  defp validate_entry(name, entry, path) when is_map(entry) do
    with :ok <- optional_string(entry, "run", name, path),
         :ok <- optional_string(entry, "description", name, path),
         :ok <- dependency_list(entry, "wants", name, path),
         :ok <- dependency_list(entry, "needs", name, path) do
      :ok
    end
  end

  defp validate_entry(name, _entry, path) do
    {:error,
     Error.new(:invalid_config, "task #{name} must be a table in #{path}",
       hint: "use [tasks.#{name}]"
     )}
  end

  defp optional_string(entry, key, name, path) do
    case Map.get(entry, key) do
      nil ->
        :ok

      value when is_binary(value) ->
        :ok

      _other ->
        {:error, Error.new(:invalid_config, "tasks.#{name}.#{key} must be a string in #{path}")}
    end
  end

  defp dependency_list(entry, key, name, path) do
    case Map.get(entry, key) do
      nil ->
        :ok

      values when is_list(values) ->
        if Enum.all?(values, &is_binary/1) do
          :ok
        else
          {:error,
           Error.new(:invalid_config, "tasks.#{name}.#{key} must be a list of strings in #{path}")}
        end

      _other ->
        {:error,
         Error.new(:invalid_config, "tasks.#{name}.#{key} must be a list of strings in #{path}")}
    end
  end

  defp scripts(dir) do
    case File.lstat(dir) do
      {:error, :enoent} ->
        {:ok, %{}}

      {:ok, %File.Stat{type: :symlink}} ->
        {:error,
         Error.new(:invalid_config, "task directory is a symlink: #{dir}",
           hint: "remove the symlink and use a regular .gitspace/tasks directory"
         )}

      {:ok, %File.Stat{type: :directory}} ->
        case File.ls(dir) do
          {:ok, names} ->
            Enum.reduce_while(Enum.sort(names), {:ok, %{}}, fn name, {:ok, acc} ->
              path = Path.join(dir, name)

              case File.lstat(path) do
                {:ok, %File.Stat{type: :symlink}} ->
                  {:halt,
                   {:error,
                    Error.new(:invalid_config, "task script is a symlink: #{path}",
                      hint: "use a regular executable file"
                    )}}

                {:ok, %File.Stat{type: :regular}} ->
                  cond do
                    String.starts_with?(name, ".") ->
                      {:cont, {:ok, acc}}

                    not Regex.match?(@name, name) or name in [".", ".."] ->
                      {:halt,
                       {:error,
                        Error.new(:invalid_config, "invalid task script name: #{path}",
                          hint:
                            "use letters, digits, dots, colons, underscores and dashes; do not start with a colon"
                        )}}

                    true ->
                      {:cont, {:ok, Map.put(acc, name, path)}}
                  end

                {:ok, _stat} ->
                  {:cont, {:ok, acc}}

                {:error, :enoent} ->
                  {:cont, {:ok, acc}}

                {:error, reason} ->
                  {:halt,
                   {:error,
                    Error.new(:error, "cannot read #{path}",
                      hint: :file.format_error(reason) |> to_string()
                    )}}
              end
            end)

          {:error, :enoent} ->
            {:ok, %{}}

          {:error, reason} ->
            {:error,
             Error.new(:error, "cannot read #{dir}",
               hint: :file.format_error(reason) |> to_string()
             )}
        end

      {:ok, _stat} ->
        {:error, Error.new(:invalid_config, "task directory is not a directory: #{dir}")}

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot inspect #{dir}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  end

  defp hash(root) do
    toml_path = Path.join(root, @toml_file)
    tasks_dir = Path.join(root, @task_dir)

    with {:ok, toml_files} <- existing_regular_file(toml_path, @toml_file),
         {:ok, task_files} <- collect_files(tasks_dir, @task_dir, []) do
      files = (toml_files ++ task_files) |> Enum.sort_by(fn {relative, _path} -> relative end)

      if files == [] do
        nil
      else
        data =
          Enum.map_join(files, "\0", fn {relative, path} ->
            relative <> "\0" <> File.read!(path)
          end)

        :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
      end
    else
      _ -> :invalid
    end
  rescue
    _ -> :invalid
  end

  @doc false
  @spec unchanged?(t()) :: boolean()
  def unchanged?(%__MODULE__{} = task) do
    source = task.source_checkout || task.checkout

    is_binary(task.hash) and hash(source) == task.hash and
      (is_nil(task.script) or regular_file?(task.script))
  end

  defp ensure_gitspace_dir(root) do
    path = Path.join(root, ".gitspace")

    case File.lstat(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:ok, %File.Stat{type: :symlink}} ->
        {:error,
         Error.new(:invalid_config, "task definition directory is a symlink: #{path}",
           hint: "remove the symlink"
         )}

      {:ok, _stat} ->
        {:error, Error.new(:invalid_config, "task definition path is not a directory: #{path}")}

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot inspect #{path}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  end

  defp existing_regular_file(path, relative) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> {:ok, [{relative, path}]}
      {:error, :enoent} -> {:ok, []}
      _ -> {:error, :invalid}
    end
  end

  defp collect_files(dir, relative, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce_while(Enum.sort(names), {:ok, acc}, fn name, {:ok, acc} ->
          path = Path.join(dir, name)
          rel = Path.join(relative, name)

          case File.lstat(path) do
            {:ok, %File.Stat{type: :directory}} ->
              case collect_files(path, rel, acc) do
                {:ok, acc} -> {:cont, {:ok, acc}}
                {:error, reason} -> {:halt, {:error, reason}}
              end

            {:ok, %File.Stat{type: :regular}} ->
              {:cont, {:ok, [{rel, path} | acc]}}

            {:ok, %File.Stat{type: :symlink}} ->
              {:halt, {:error, :symlink}}

            _ ->
              {:cont, {:ok, acc}}
          end
        end)

      {:error, :enoent} ->
        {:ok, acc}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} -> band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp index(tasks) do
    Enum.reduce_while(tasks, {:ok, %{}}, fn task, {:ok, acc} ->
      key = {task.member, task.name}

      if Map.has_key?(acc, key) do
        {:halt,
         {:error,
          Error.new(:conflict, "duplicate task #{task.member}:#{task.name}",
            hint: "a script and a tasks.toml entry may share a name, but not two members"
          )}}
      else
        {:cont, {:ok, Map.put(acc, key, task)}}
      end
    end)
  end

  defp roots(workspace, member_filter, nodes, task_name, opts) do
    selected = selected_members(workspace, member_filter, opts)

    missing =
      Enum.reject(selected, fn member ->
        Map.has_key?(nodes, {member_name(workspace, member), task_name})
      end)

    cond do
      selected == [] ->
        {:error, Error.new(:not_found, "no selected members")}

      !!opts[:require_all] and missing != [] ->
        names = Enum.map_join(missing, ", ", &member_name(workspace, &1))

        {:error,
         Error.new(:not_found, "no #{task_name} task in: #{names}",
           hint: "define the task or drop --require-all"
         )}

      true ->
        roots =
          selected
          |> Enum.map(fn member -> {member_name(workspace, member), task_name} end)
          |> Enum.filter(&Map.has_key?(nodes, &1))

        cond do
          roots != [] ->
            {:ok, roots}

          nodes == %{} ->
            {:error,
             Error.new(:not_found, "no tasks defined in #{workspace.name}",
               hint: "add .gitspace/tasks/<name> or .gitspace/tasks.toml in a checkout"
             )}

          true ->
            available =
              nodes |> Map.keys() |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort()

            {:error,
             Error.new(:not_found, "no #{task_name} task in #{workspace.name}",
               hint: "available: #{Enum.join(available, ", ")}"
             )}
        end
    end
  end

  defp selected_members(workspace, member_filter, opts) do
    only = name_set(opts[:only])
    excluded = name_set(opts[:exclude])

    members =
      cond do
        member_filter && member_filter.role == "config" -> []
        member_filter -> [member_filter]
        true -> Enum.reject(workspace.members, &(&1.role == "config"))
      end

    Enum.filter(members, fn member ->
      names = member_names(workspace, member)

      not Enum.any?(names, &MapSet.member?(excluded, &1)) and
        (MapSet.size(only) == 0 or Enum.any?(names, &MapSet.member?(only, &1)))
    end)
  end

  defp member_name(_workspace, member) do
    member.name || (member.checkout.repository && member.checkout.repository.slug) ||
      Path.basename(member.checkout.path)
  end

  defp member_names(_workspace, member) do
    [member.name, member.checkout.repository && member.checkout.repository.slug]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp name_set(nil), do: MapSet.new()

  defp name_set(values) when is_list(values) do
    values
    |> Enum.flat_map(&normalize_names/1)
    |> MapSet.new()
  end

  defp name_set(value), do: value |> normalize_names() |> MapSet.new()

  defp normalize_names(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp normalize_names(_value), do: []

  defp visit_all(keys, state) do
    Enum.reduce_while(keys, {:ok, state}, fn key, {:ok, state} ->
      case visit(key, state) do
        {:ok, state} -> {:cont, {:ok, state}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp visit(key, state) do
    cond do
      MapSet.member?(state.visited, key) ->
        {:ok, state}

      MapSet.member?(state.visiting, key) ->
        cycle = Enum.reverse([key | state.stack])
        path = Enum.map_join(cycle, " -> ", fn {member, task} -> "#{member}:#{task}" end)

        {:error,
         Error.new(:conflict, "task dependency cycle",
           hint: path,
           details: %{cycle: path}
         )}

      true ->
        task = Map.fetch!(state.nodes, key)

        state = %{
          state
          | visiting: MapSet.put(state.visiting, key),
            stack: [key | state.stack]
        }

        with {:ok, deps, skipped} <- resolve_deps(task, state),
             state = %{state | skipped: Enum.reverse(skipped) ++ state.skipped},
             {:ok, state} <- visit_all(deps, state) do
          {:ok,
           %{
             state
             | visited: MapSet.put(state.visited, key),
               visiting: MapSet.delete(state.visiting, key),
               stack: tl(state.stack),
               order: [key | state.order],
               deps: Map.put(state.deps, key, deps)
           }}
        end
    end
  end

  defp resolve_deps(%{name: name} = task, state) do
    if state.no_deps do
      {:ok, [], []}
    else
      with {:ok, required, required_skipped} <-
             resolve_list(task, task.needs, name, :required, state),
           {:ok, optional, optional_skipped} <-
             resolve_list(task, task.wants, name, :optional, state) do
        {:ok, Enum.uniq(required ++ optional), required_skipped ++ optional_skipped}
      end
    end
  end

  defp resolve_list(_task, values, _current, _kind, _state) when values in [nil, []],
    do: {:ok, [], []}

  defp resolve_list(task, values, current, kind, state) do
    Enum.reduce_while(values, {:ok, [], []}, fn value, {:ok, keys, skipped} ->
      case parse_dependency(value, current, task) do
        {:ok, repo, dep_task} ->
          case resolve_dependency(repo, dep_task, state) do
            {:ok, key} ->
              if excluded?(key, state) do
                dependency_unavailable(kind, value, task, "member is excluded", keys, skipped)
              else
                {:cont, {:ok, [key | keys], skipped}}
              end

            :not_found ->
              dependency_unavailable(kind, value, task, "not in this workspace", keys, skipped)

            :task_missing ->
              dependency_unavailable(kind, value, task, "has no #{dep_task} task", keys, skipped)

            {:ambiguous, members} ->
              {:halt,
               {:error,
                Error.new(:ambiguous, "dependency #{value} is ambiguous in #{task.member}",
                  hint: "matches: #{Enum.join(members, ", ")}"
                )}}
          end

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, keys, skipped} -> {:ok, Enum.reverse(keys), Enum.reverse(skipped)}
      error -> error
    end
  end

  defp dependency_unavailable(:required, value, task, reason, _keys, _skipped) do
    {:halt,
     {:error,
      Error.new(
        :not_found,
        "missing required task dependency #{value} for #{task.member}:#{task.name}",
        hint: reason
      )}}
  end

  defp dependency_unavailable(:optional, value, task, reason, keys, skipped) do
    {:cont,
     {:ok, keys,
      [%{member: task.member, task: task.name, dependency: value, reason: reason} | skipped]}}
  end

  defp parse_dependency(value, current, task) do
    case String.split(value, ":", parts: 2) do
      [repo] when repo != "" ->
        {:ok, repo, current}

      [repo, dep_task] when repo != "" and dep_task != "" ->
        if Regex.match?(@name, dep_task) do
          {:ok, repo, dep_task}
        else
          {:error,
           Error.new(
             :invalid_config,
             "invalid task dependency #{inspect(value)} in #{task.member}",
             hint: "use repo or repo:task"
           )}
        end

      _ ->
        {:error,
         Error.new(:invalid_config, "invalid task dependency #{inspect(value)} in #{task.member}",
           hint: "use repo or repo:task"
         )}
    end
  end

  defp resolve_dependency(name, task_name, state) do
    direct = {name, task_name}

    cond do
      Map.has_key?(state.nodes, direct) ->
        {:ok, direct}

      members = Map.get(state.by_repo, name, []) ->
        case Enum.uniq(members) do
          [] ->
            :not_found

          [member] ->
            key = {member, task_name}
            if Map.has_key?(state.nodes, key), do: {:ok, key}, else: :task_missing

          many ->
            {:ambiguous, many}
        end
    end
  end

  defp excluded?(key, state) do
    {member, _task} = key
    task = Map.fetch!(state.nodes, key)
    names = [member, task.repo] |> Enum.reject(&is_nil/1)
    Enum.any?(names, &MapSet.member?(state.excluded, &1))
  end

  defp failed_dependency?(plan, key, failed_keys) do
    plan.deps
    |> Map.get(key, [])
    |> Enum.any?(&MapSet.member?(failed_keys, &1))
  end

  defp execute(config, workspace, task, args, mode) do
    cond do
      task.script && not task.executable ->
        {:failure, "script is not executable (chmod +x #{task.script})", nil}

      not task.trusted ->
        {:failure,
         "task is not trusted; review it and run `gitspace tasks allow #{workspace.name}`", nil}

      not unchanged?(task) ->
        {:failure,
         "task definition changed after discovery; review it and run `gitspace tasks allow #{workspace.name}` again",
         nil}

      true ->
        case Scripts.env(config, "#{workspace.name}:#{task.member}", extra_env(task)) do
          {:ok, env} ->
            result =
              if task.script do
                Scripts.run_script(task.script, args,
                  cd: task.checkout,
                  env: env,
                  output: mode
                )
              else
                Scripts.run_command(task.command, args,
                  cd: task.checkout,
                  env: env,
                  output: mode
                )
              end

            case result do
              {:ok, 0} -> {:ok, nil}
              {:ok, 0, output} -> {:ok, output}
              {:ok, status} -> {:failure, "exited with status #{status}", nil}
              {:ok, status, output} -> {:failure, "exited with status #{status}", output}
              {:error, error} -> {:failure, error.message, nil}
            end

          {:error, error} ->
            {:failure, error.message, nil}
        end
    end
  end

  defp extra_env(task) do
    %{
      "GITSPACE_TASK" => task.name,
      "GITSPACE_TASK_SOURCE" => Atom.to_string(task.source),
      "GITSPACE_TASK_PATH" => task.path || ""
    }
  end
end

defmodule Gitspace.Hooks do
  @moduledoc """
  Discover, trust and run repository lifecycle hooks.

  Hooks live in `.gitspace/hooks/setup` and `.gitspace/hooks/destroy` inside a
  member checkout. A project's dedicated config repository may provide hooks
  for the workspace, either generically at `.gitspace/hooks/<kind>` or scoped
  per target repository at `.gitspace/hooks/<repo>/<kind>`; local member hooks
  override config hooks of the same kind. Hooks are executable files in any
  language. Discovery is automatic; execution depends on a local content hash
  and the configured ref policy.
  """

  import Bitwise, only: [band: 2]
  import Ecto.Query, only: [from: 2]

  alias Gitspace.{Checkouts, Config, Error, Marker, Repo, Scripts, Targets, Trust, Workspaces}
  alias Gitspace.Index.{Checkout, Workspace, WorkspaceMember}

  @hook_dir ".gitspace/hooks"
  @kinds [:setup, :destroy]

  @type hook :: %{
          kind: :setup | :destroy,
          repo: String.t(),
          identity: String.t(),
          origin: :local | :config,
          member: String.t(),
          checkout: Path.t(),
          source_checkout: Path.t() | nil,
          path: Path.t(),
          dir: String.t(),
          hash: String.t(),
          trusted: boolean(),
          executable: boolean()
        }

  @type summary :: %{
          kind: :setup | :destroy,
          status: :ok | :skipped | :none,
          ran: [map()],
          skipped: [map()],
          reason: String.t() | nil
        }

  @doc "Discovers setup and destroy hooks for a workspace target."
  @spec discover(Config.t(), String.t()) ::
          {:ok, %{workspace: Workspace.t(), hooks: [hook()]}} | {:error, Error.t()}
  def discover(%Config{} = config, target) do
    with {:ok, {workspace, target_member}} <- workspace_context(config, target) do
      config_member = Enum.find(workspace.members, &(&1.role == "config"))

      hooks =
        workspace.members
        |> Enum.reject(&(&1.role == "config"))
        |> Enum.flat_map(fn member ->
          local = discover_for(config, member, member, :local)
          inherited = discover_for(config, config_member, member, :config)
          merge_by_kind(inherited, local)
        end)

      {:ok, %{workspace: workspace, member: target_member, hooks: hooks}}
    end
  end

  defp discover_for(_config, nil, _target, :config), do: []

  defp discover_for(config, source_member, target_member, origin) do
    source_checkout = source_member.checkout
    target_checkout = target_member.checkout
    source_repo = source_checkout.repository
    target_repo = target_checkout.repository

    case safe_hooks_dir(source_checkout.path) do
      {:ok, dir} ->
        hash =
          case hash_dir(dir) do
            value when is_binary(value) -> value
            _ -> nil
          end

        identity =
          case origin do
            :config -> (source_repo && source_repo.remote_key) || source_checkout.path
            :local -> (target_repo && target_repo.remote_key) || target_checkout.path
          end

        repo_name = (target_repo && target_repo.slug) || Path.basename(target_checkout.path)

        member_name =
          target_member.name ||
            ((target_repo && target_repo.slug) || Path.basename(target_checkout.path))

        Enum.flat_map(@kinds, fn kind ->
          case hook_path(dir, kind, origin, target_member) do
            nil ->
              []

            path ->
              [
                %{
                  kind: kind,
                  repo: repo_name,
                  identity: identity,
                  origin: origin,
                  member: member_name,
                  checkout: target_checkout.path,
                  source_checkout: source_checkout.path,
                  path: path,
                  dir: @hook_dir,
                  hash: hash,
                  trusted: is_binary(hash) and Trust.trusted?(config, identity, @hook_dir, hash),
                  executable: executable?(path)
                }
              ]
          end
        end)

      _ ->
        []
    end
  end

  # Config-repo hooks may be scoped to one target repository by a directory
  # named after the member or repository alias. A scoped hook overrides the
  # generic config hook for that repo; local member hooks override both.
  defp hook_path(dir, kind, :config, target_member) do
    kind_name = Atom.to_string(kind)

    scoped =
      target_member
      |> target_names()
      |> Enum.map(&Path.join([dir, &1, kind_name]))
      |> Enum.find(&regular_file?/1)

    scoped || generic_hook_path(dir, kind_name)
  end

  defp hook_path(dir, kind, :local, _target_member) do
    generic_hook_path(dir, Atom.to_string(kind))
  end

  defp generic_hook_path(dir, kind_name) do
    path = Path.join(dir, kind_name)
    if regular_file?(path), do: path
  end

  defp target_names(%{checkout: checkout} = member) do
    [
      Map.get(member, :name),
      checkout.repository && checkout.repository.slug,
      Path.basename(checkout.path)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp merge_by_kind(inherited, local) do
    local_kinds = MapSet.new(local, & &1.kind)
    Enum.reject(inherited, &MapSet.member?(local_kinds, &1.kind)) ++ local
  end

  @doc "Trusts every discovered hook in the target's workspaces."
  @spec allow(Config.t(), String.t()) :: {:ok, [hook()]} | {:error, Error.t()}
  def allow(%Config{} = config, target) do
    with {:ok, %{hooks: hooks}} <- discover(config, target) do
      hooks
      |> Enum.uniq_by(&{&1.identity, &1.dir})
      |> Enum.reduce_while({:ok, []}, fn hook, {:ok, allowed} ->
        if is_binary(hook.hash) do
          case Trust.allow(config, hook.identity, hook.dir, hook.hash) do
            :ok -> {:cont, {:ok, [hook | allowed]}}
            {:error, error} -> {:halt, {:error, error}}
          end
        else
          {:halt,
           {:error,
            Error.new(
              :refused,
              "cannot trust hook from #{hook.repo}: hook directory is unreadable or contains symlinks",
              hint:
                "remove symlinks from #{Path.join(hook.source_checkout || hook.checkout, @hook_dir)}"
            )}}
        end
      end)
      |> case do
        {:ok, allowed} -> {:ok, Enum.reverse(allowed)}
        {:error, error} -> {:error, error}
      end
    end
  end

  @doc "Revokes trust for every repository with a hook in the target."
  @spec revoke(Config.t(), String.t()) :: {:ok, [hook()]} | {:error, Error.t()}
  def revoke(%Config{} = config, target) do
    with {:ok, %{hooks: hooks}} <- discover(config, target) do
      hooks
      |> Enum.uniq_by(& &1.identity)
      |> Enum.each(fn hook -> Trust.revoke(config, hook.identity) end)

      {:ok, hooks}
    end
  end

  @doc "Runs setup or destroy hooks for a workspace target."
  @spec run(Config.t(), String.t(), :setup | :destroy, keyword()) ::
          {:ok, summary()} | {:error, Error.t()}
  def run(%Config{} = config, target, kind, opts \\ []) do
    with {:ok, %{workspace: workspace, hooks: hooks}} <- discover(config, target) do
      hooks = Enum.filter(hooks, &(&1.kind == kind))
      mode = opts[:mode] || :explicit

      cond do
        hooks == [] ->
          {:ok, summary(kind, :none, [], [], nil)}

        mode == :auto and not (!!opts[:force]) and not policy_allows?(config, workspace, kind) ->
          reason = policy_reason(config, workspace, kind)
          skipped = Enum.map(hooks, &skip(&1, reason))
          {:ok, summary(kind, :skipped, [], skipped, reason)}

        true ->
          execute_all(config, workspace, hooks, kind, mode, opts)
      end
    end
  end

  @doc """
  Runs setup automatically after a workspace was created or changed.

  The ref policy still applies. `--setup` bypasses the ref policy but still
  requires a trusted hook.
  """
  @spec auto_setup(Config.t(), String.t(), keyword()) ::
          {:ok, summary()} | {:error, Error.t()}
  def auto_setup(%Config{} = config, target, opts \\ []) do
    cond do
      opts[:no_setup] ->
        {:ok, summary(:setup, :skipped, [], [], "--no-setup")}

      not (!!opts[:created] or !!opts[:changed] or !!opts[:setup]) ->
        {:ok, summary(:setup, :skipped, [], [], "workspace unchanged")}

      opts[:setup] ->
        run(config, target, :setup, mode: :explicit)

      true ->
        run(config, target, :setup, mode: :auto)
    end
  end

  @doc "Returns the content hash for a hook directory, or nil when it has no files."
  @spec hash_dir(Path.t()) :: String.t() | nil | :invalid
  def hash_dir(dir) do
    case collect_files(dir, "", []) do
      {:ok, []} ->
        nil

      {:ok, files} ->
        files = Enum.sort_by(files, fn {relative, _path} -> relative end)

        data =
          Enum.map_join(files, "\0", fn {relative, path} ->
            relative <> "\0" <> File.read!(path)
          end)

        :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

      {:error, _reason} ->
        :invalid
    end
  rescue
    _ -> :invalid
  end

  @doc false
  @spec unchanged?(hook()) :: boolean()
  def unchanged?(hook) do
    source = hook[:source_checkout] || hook.checkout

    is_binary(hook.hash) and
      case safe_hooks_dir(source) do
        {:ok, dir} ->
          inside? = Path.dirname(hook.path) == dir or String.starts_with?(hook.path, dir <> "/")
          inside? and regular_file?(hook.path) and hash_dir(dir) == hook.hash

        _ ->
          false
      end
  end

  defp safe_hooks_dir(checkout) do
    gitspace_dir = Path.join(checkout, ".gitspace")
    hooks_dir = Path.join(gitspace_dir, "hooks")

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(gitspace_dir) do
      case File.lstat(hooks_dir) do
        {:ok, %File.Stat{type: :directory}} -> {:ok, hooks_dir}
        {:error, :enoent} -> :none
        _ -> :invalid
      end
    else
      {:error, :enoent} -> :none
      _ -> :invalid
    end
  end

  defp collect_files(dir, relative, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce_while(Enum.sort(names), {:ok, acc}, fn name, {:ok, acc} ->
          path = Path.join(dir, name)
          rel = if(relative == "", do: name, else: Path.join(relative, name))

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

  @doc "Whether the current ref policy would allow automatic execution."
  @spec allowed_by_policy?(Config.t(), String.t(), :setup | :destroy) :: boolean()
  def allowed_by_policy?(%Config{} = config, target, kind) do
    case workspace_context(config, target) do
      {:ok, {workspace, _member}} -> policy_allows?(config, workspace, kind)
      _ -> false
    end
  end

  @doc "Ref-policy decision for a workspace hook kind, including the reason when blocked."
  @spec policy_status(Config.t(), Workspace.t(), :setup | :destroy) ::
          %{allowed: boolean(), reason: String.t() | nil}
  def policy_status(%Config{} = config, %Workspace{} = workspace, kind) do
    allowed = policy_allows?(config, workspace, kind)
    reason = if allowed, do: nil, else: policy_reason(config, workspace, kind)
    %{allowed: allowed, reason: reason}
  end

  @doc "Whether a ref matches one of the comma-separated patterns."
  @spec ref_allowed?(String.t() | nil, String.t()) :: boolean()
  def ref_allowed?(nil, _patterns), do: false

  def ref_allowed?(ref, patterns) do
    patterns
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.any?(fn pattern -> glob_match?(pattern, ref) end)
  end

  defp execute_all(config, workspace, hooks, kind, mode, opts) do
    result =
      Enum.reduce_while(hooks, %{ran: [], skipped: [], error: nil}, fn hook, acc ->
        cond do
          not hook.executable ->
            if mode == :explicit do
              {:halt,
               %{
                 acc
                 | error:
                     Error.new(:error, "#{kind} hook is not executable: #{hook.path}",
                       hint: "chmod +x #{hook.path}"
                     )
               }}
            else
              {:cont, %{acc | skipped: [skip(hook, "not executable") | acc.skipped]}}
            end

          not hook.trusted and not (!!opts[:force]) ->
            if mode == :explicit do
              {:halt,
               %{
                 acc
                 | error:
                     Error.new(:refused, "#{kind} hook is not trusted: #{hook.repo}",
                       hint:
                         "review #{hook.path}, then run `gitspace hooks allow #{workspace.name}`"
                     )
               }}
            else
              {:cont, %{acc | skipped: [skip(hook, "hook content not trusted") | acc.skipped]}}
            end

          true ->
            if !!opts[:force] and not hook.trusted do
              IO.puts(:stderr, "warning: running untrusted #{kind} hook: #{hook.path}")
            end

            if unchanged?(hook) do
              case execute_hook(config, workspace, hook) do
                {:ok, _} -> {:cont, %{acc | ran: [hook_summary(hook) | acc.ran]}}
                {:error, error} -> {:halt, %{acc | error: error}}
              end
            else
              {:halt,
               %{
                 acc
                 | error:
                     Error.new(:refused, "#{kind} hook changed after discovery: #{hook.path}",
                       hint:
                         "review the hook and run `gitspace hooks allow #{workspace.name}` again"
                     )
               }}
            end
        end
      end)

    case result.error do
      nil ->
        status = if result.skipped == [], do: :ok, else: :skipped
        {:ok, summary(kind, status, Enum.reverse(result.ran), Enum.reverse(result.skipped), nil)}

      error ->
        {:error, error}
    end
  end

  defp execute_hook(config, workspace, hook) do
    extra = %{
      "GITSPACE_HOOK" => Atom.to_string(hook.kind),
      "GITSPACE_HOOK_REPO" => hook.repo,
      "GITSPACE_HOOK_PATH" => hook.path,
      "GITSPACE_WORKSPACE_PATH" =>
        (workspace.marker_path && Path.dirname(workspace.marker_path)) || workspace.name
    }

    with {:ok, env} <- Scripts.env(config, "#{workspace.name}:#{hook.member}", extra) do
      IO.puts(:stderr, "running #{hook.kind} hook: #{hook.repo} (#{hook.path})")

      case System.cmd(hook.path, [],
             cd: hook.checkout,
             env: env,
             into: IO.stream(:stderr, :line),
             stderr_to_stdout: true
           ) do
        {_, 0} ->
          {:ok, hook}

        {_, status} ->
          {:error,
           Error.new(:error, "#{hook.kind} hook #{hook.path} exited with status #{status}",
             hint: "fix the hook or re-run with --no-setup",
             details: %{repo: hook.repo, member: hook.member, status: status}
           )}
      end
    end
  end

  defp workspace_context(config, target) do
    case Targets.resolve(config, target) do
      {:ok, {:workspace, workspace}} ->
        {:ok, {workspace, nil}}

      {:ok, {:member, workspace, member}} ->
        {:ok, {workspace, member}}

      {:ok, {:checkout, checkout}} ->
        workspace_for_checkout(config, checkout)

      {:ok, {:repo, repo}} ->
        case Checkouts.list(config, repo: repo.slug) do
          [checkout] ->
            workspace_for_checkout(config, checkout)

          [] ->
            {:error,
             Error.new(:not_found, "no indexed checkouts for #{repo.slug}",
               hint: "create one with `gitspace checkout #{repo.slug} --topic ...`"
             )}

          many ->
            {:error,
             Error.new(:ambiguous, "#{repo.slug} has #{length(many)} checkouts",
               hint: "use a workspace target"
             )}
        end

      {:ok, {:project, _project}} ->
        {:error, Error.new(:usage, "hooks need a workspace target")}

      {:error, error} ->
        {:error, error}
    end
  end

  defp workspace_for_checkout(config, %Checkout{} = checkout) do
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
        with {:ok, workspace} <- Workspaces.get(config, name) do
          member = Enum.find(workspace.members, &(&1.checkout_id == checkout.id))
          {:ok, {workspace, member}}
        end

      [] ->
        {:error,
         Error.new(:not_found, "#{checkout.path} is not an active workspace member",
           hint: "run `gitspace workspace ls`"
         )}

      many ->
        {:error,
         Error.new(:ambiguous, "#{checkout.path} belongs to #{length(many)} workspaces",
           hint: "use a workspace target"
         )}
    end
  end

  defp policy_allows?(config, workspace, kind) do
    case policy(config, kind) do
      "always" ->
        true

      "manual" ->
        false

      "trusted-refs" ->
        refs = workspace_refs(workspace, config.hooks_ref)

        refs != [] and
          Enum.all?(refs, fn ref -> ref_allowed?(ref, config.hooks_trusted_refs) end)
    end
  end

  defp policy_reason(config, workspace, kind) do
    case policy(config, kind) do
      "manual" ->
        "hooks.#{kind} is manual"

      "always" ->
        nil

      "trusted-refs" ->
        refs = workspace_refs(workspace, config.hooks_ref)
        "refs not trusted: #{Enum.join(refs, ", ")}"
    end
  end

  defp policy(config, :setup), do: config.hooks_auto
  defp policy(config, :destroy), do: config.hooks_destroy

  defp workspace_refs(%Workspace{} = workspace, "head") do
    Enum.map(workspace.members, fn member -> member.checkout.branch end)
  end

  defp workspace_refs(%Workspace{marker_path: nil}, "base"), do: []

  defp workspace_refs(%Workspace{} = workspace, "base") do
    case Marker.read(Path.dirname(workspace.marker_path)) do
      {:ok, %{"members" => members}} ->
        members
        |> Enum.map(& &1["ref"])
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  defp glob_match?(pattern, value) do
    regex =
      pattern
      |> Regex.escape()
      |> String.replace("\\*", ".*")
      |> String.replace("\\?", ".")

    Regex.match?(Regex.compile!("^" <> regex <> "$"), value)
  end

  defp executable?(path) do
    case File.stat(path) do
      {:ok, %{mode: mode}} -> band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp summary(kind, status, ran, skipped, reason) do
    %{kind: kind, status: status, ran: ran, skipped: skipped, reason: reason}
  end

  defp hook_summary(hook) do
    %{repo: hook.repo, member: hook.member, path: hook.path}
  end

  defp skip(hook, reason) do
    hook_summary(hook) |> Map.put(:reason, reason)
  end
end

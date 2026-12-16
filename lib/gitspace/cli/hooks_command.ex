defmodule Gitspace.CLI.HooksCommand do
  @moduledoc false

  alias Gitspace.{Error, Hooks, Trust}
  alias Gitspace.CLI.{Helpers, Output}

  def run(global, args) do
    case args do
      ["ls" | rest] -> list(rest)
      ["allow" | rest] -> allow(global, rest)
      ["revoke" | rest] -> revoke(rest)
      ["help"] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [] -> {:error, Error.new(:usage, "usage: gitspace hooks ls|allow|revoke [target]")}
      [other | _] -> {:error, Error.new(:usage, "unknown hooks command: #{other}")}
    end
  end

  defp list(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{workspace: workspace, hooks: hooks}} <- Hooks.discover(config, target) do
      rows =
        Enum.map(hooks, fn hook ->
          %{
            repo: hook.repo,
            member: hook.member,
            kind: Atom.to_string(hook.kind),
            hash: short_hash(hook.hash),
            trusted: hook.trusted and hook.executable,
            executable: hook.executable,
            policy: Hooks.allowed_by_policy?(config, workspace.name, hook.kind)
          }
        end)

      {:ok, %{workspace: workspace.name, hooks: rows}, &render_list/1}
    end
  end

  defp allow(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{hooks: hooks}} <- Hooks.discover(config, target) do
      if hooks == [] do
        {:ok, %{hooks: []}, &render_allow/1}
      else
        question = approval_question(hooks, Trust.entries(config))

        with :ok <- Helpers.require_confirmation(global, opts, question),
             {:ok, allowed} <- Hooks.allow(config, target) do
          {:ok, %{hooks: allowed}, &render_allow/1}
        end
      end
    end
  end

  @doc false
  def approval_question(hooks, trust_entries \\ []) do
    repos = hooks |> Enum.map(& &1.repo) |> Enum.uniq() |> Enum.sort()

    details =
      Enum.map_join(hooks, "\n", fn hook ->
        previous = Trust.previous_hash(trust_entries, hook.identity, hook.dir, hook.hash)

        state =
          cond do
            is_nil(hook.hash) -> " (unreadable or symlinked)"
            previous -> " (changed from #{short_hash(previous)})"
            hook.trusted -> " (already trusted)"
            true -> " (untrusted)"
          end

        "  #{hook.repo} #{hook.kind} #{hook.path} #{hash_label(hook.hash)}#{state}"
      end)

    "trust #{length(hooks)} hook(s) from #{Enum.join(repos, ", ")}? " <>
      "they execute repository code with your user environment and all workspace secrets.\n" <>
      details
  end

  defp hash_label(hash) when is_binary(hash), do: "sha256:#{hash}"
  defp hash_label(_hash), do: "-"

  defp revoke(args) do
    with {:ok, _opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, hooks} <- Hooks.revoke(config, target) do
      {:ok, %{hooks: hooks}, &render_revoke/1}
    end
  end

  defp target([]), do: {:ok, "."}
  defp target([target]), do: {:ok, target}

  defp target(_rest) do
    {:error, Error.new(:usage, "usage: gitspace hooks ls|allow|revoke [target]")}
  end

  defp render_list(%{hooks: []}) do
    IO.puts("no hooks")
  end

  defp render_list(%{workspace: workspace, hooks: hooks}) do
    IO.puts(workspace)

    Output.table(
      ["REPO", "MEMBER", "KIND", "HASH", "TRUST", "REF"],
      Enum.map(hooks, fn hook ->
        trust =
          cond do
            not hook.executable -> "not executable"
            hook.trusted -> "trusted"
            true -> "untrusted"
          end

        [
          hook.repo,
          hook.member,
          hook.kind,
          hook.hash,
          trust,
          if(hook.policy, do: "allowed", else: "blocked")
        ]
      end)
    )
  end

  defp render_allow(%{hooks: []}) do
    IO.puts("no hooks to trust")
  end

  defp render_allow(%{hooks: hooks}) do
    hooks
    |> Enum.uniq_by(&{&1.identity, &1.dir})
    |> Enum.each(fn hook ->
      IO.puts("trusted #{hook.repo} #{hook.dir} #{short_hash(hook.hash)}")
    end)
  end

  defp render_revoke(%{hooks: []}) do
    IO.puts("no hooks to revoke")
  end

  defp render_revoke(%{hooks: hooks}) do
    hooks
    |> Enum.map(& &1.repo)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.each(fn repo -> IO.puts("revoked #{repo}") end)
  end

  defp short_hash(nil), do: "-"
  defp short_hash(hash), do: String.slice(hash, 0, 12)

  defp help do
    """
    USAGE
      gitspace hooks ls [target]
      gitspace hooks allow [target]
      gitspace hooks revoke [target]

    REPOSITORY HOOKS
      A member checkout may contain .gitspace/hooks/setup and
      .gitspace/hooks/destroy. A project's dedicated config repository may
      provide workspace-wide hooks at those paths, or scope a hook to one
      repository at .gitspace/hooks/<repo>/setup|destroy. A scoped config hook
      overrides the generic config hook for that repository; local member hooks
      override both. Hooks must be executable. Gitspace discovers them but runs
      a hook only when its directory hash is trusted and the hooks.auto or
      hooks.destroy policy allows the current refs.

      `hooks allow` prints each hook's kind, path and directory hash before
      asking for confirmation, then trusts the current hash. Review the code
      first: hooks run with your user, your process environment, the workspace
      environment and its secrets. A changed hook requires another allow.
    """
  end
end

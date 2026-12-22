defmodule Gitspace.CLI.HooksCommand do
  @moduledoc false

  alias Gitspace.{Error, Hooks, Trust}
  alias Gitspace.CLI.{Helpers, Output}

  def run(global, args) do
    case args do
      ["ls" | rest] -> list(global, rest)
      ["allow" | rest] -> allow(global, rest)
      ["revoke" | rest] -> revoke(rest)
      ["help"] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [] -> {:error, Error.new(:usage, "usage: gitspace hooks ls|allow|revoke [target]")}
      [other | _] -> {:error, Error.new(:usage, "unknown hooks command: #{other}")}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, target} <- target(rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, %{workspace: workspace, member: target_member, hooks: hooks}} <-
           Hooks.discover(config, target) do
      hooks = filter_member(hooks, target_member)

      rows =
        Enum.map(hooks, fn hook ->
          policy = Hooks.policy_status(config, workspace, hook.kind)

          %{
            identity: hook.identity,
            repo: hook.repo,
            member: hook.member,
            kind: Atom.to_string(hook.kind),
            origin: Atom.to_string(hook.origin),
            checkout: hook.checkout,
            source_checkout: hook.source_checkout,
            path: hook.path,
            dir: hook.dir,
            hash: hook.hash,
            trusted: hook.trusted,
            executable: hook.executable,
            policy: policy.allowed,
            policy_reason: policy.reason
          }
        end)

      level = Helpers.verbosity_level(global, opts)

      {:ok,
       %{
         workspace: workspace.name,
         hooks: rows,
         verbose: level > 0,
         verbose_level: level
       }, &render_list/1}
    end
  end

  defp filter_member(hooks, nil), do: hooks

  defp filter_member(hooks, member),
    do: Enum.filter(hooks, &(&1.checkout == member.checkout.path))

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

  defp render_list(%{workspace: workspace, hooks: hooks} = data) do
    IO.puts(workspace)

    case list_level(data) do
      2 ->
        hooks
        |> Enum.map(&hook_block(&1, 2))
        |> print_blocks()

      1 ->
        hooks
        |> Enum.map(&hook_block(&1, 1))
        |> print_blocks()

      _ ->
        render_list_table(hooks)
    end
  end

  defp list_level(data) do
    cond do
      is_integer(Map.get(data, :verbose_level)) -> Map.get(data, :verbose_level)
      Map.get(data, :verbose) -> 1
      true -> 0
    end
  end

  defp render_list_table(hooks) do
    Output.table(
      ["MEMBER", "KIND", "ORIGIN", "TRUST", "POLICY"],
      Enum.map(hooks, fn hook ->
        [hook.member, hook.kind, hook.origin, trust_label(hook), policy_label(hook)]
      end)
    )
  end

  defp hook_block(hook, 1) do
    fields =
      optional_field("origin", if(hook.origin == "config", do: hook.origin)) ++
        [
          {"path", hook.path || "-"},
          {"trust", trust_label(hook)}
        ] ++
        optional_field("policy", blocked_policy(hook))

    render_block("#{hook.member} #{hook.kind}", fields)
  end

  defp hook_block(hook, 2) do
    fields = [
      {"identity", hook.identity || "-"},
      {"repo", hook.repo || "-"},
      {"member", hook.member || "-"},
      {"kind", hook.kind || "-"},
      {"origin", hook.origin || "-"},
      {"checkout", hook.checkout || "-"},
      {"source checkout", hook.source_checkout || "-"},
      {"path", hook.path || "-"},
      {"dir", hook.dir || "-"},
      {"hash", hook.hash || "-"},
      {"trusted", yes_no(hook.trusted)},
      {"executable", yes_no(hook.executable)},
      {"policy", policy_label(hook)},
      {"policy reason", hook.policy_reason || "-"}
    ]

    render_block("#{hook.member} #{hook.kind}", fields)
  end

  defp trust_label(%{executable: false}), do: "not executable"
  defp trust_label(%{trusted: true}), do: "trusted"
  defp trust_label(_hook), do: "untrusted"

  defp policy_label(%{policy: true}), do: "allowed"
  defp policy_label(_hook), do: "blocked"

  defp blocked_policy(%{policy: true}), do: nil

  defp blocked_policy(%{policy_reason: reason})
       when is_binary(reason) and reason != "" do
    "blocked (#{String.trim_trailing(reason, ": ")})"
  end

  defp blocked_policy(_hook), do: "blocked"

  defp yes_no(true), do: "yes"
  defp yes_no(_value), do: "no"

  defp render_block(title, fields) do
    label_width = fields |> Enum.map(fn {label, _value} -> String.length(label) end) |> Enum.max()

    rendered =
      Enum.flat_map(fields, fn {label, value} ->
        render_field(label, label_width, String.split(to_string(value), "\n"))
      end)

    Enum.join([title | rendered], "\n")
  end

  defp render_field(label, label_width, [first | rest]) do
    prefix = "  " <> String.pad_trailing(label <> ":", label_width + 1) <> " "
    continuation = String.duplicate(" ", label_width + 4)
    [prefix <> first | Enum.map(rest, &(continuation <> &1))]
  end

  defp print_blocks([]), do: IO.puts("(none)")
  defp print_blocks(blocks), do: IO.puts(Enum.join(blocks, "\n\n"))

  defp optional_field(_label, nil), do: []
  defp optional_field(_label, ""), do: []
  defp optional_field(label, value), do: [{label, value}]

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
      gitspace hooks ls [target] [--verbose|-v|-vv]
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

      `hooks ls` is compact by default: member, kind, origin (local or config),
      trust state and policy state. A member target filters the list to that
      member's hooks. -v/--verbose adds the definition path, an explicit config
      origin and the blocked policy reason; -vv adds identity, checkout/source
      paths, directory and the full hash.

      `hooks allow` prints each hook's kind, path and directory hash before
      asking for confirmation, then trusts the current hash. Review the code
      first: hooks run with your user, your process environment, the workspace
      environment and its secrets. A changed hook requires another allow.
    """
  end
end

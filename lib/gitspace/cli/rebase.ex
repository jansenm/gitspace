defmodule Gitspace.CLI.Rebase do
  @moduledoc false

  alias Gitspace.{Checkouts, Error, Projects, RebaseJournal, Repos, Targets, Workspaces}
  alias Gitspace.CLI.{Helpers, Progress}
  alias Gitspace.Git
  alias Gitspace.Git.{Operation, Rebase, Status}
  alias Gitspace.Index.Repository

  def run(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, strict()),
         opts = include_snoozed_opt(opts, global),
         :ok <- validate_options(opts, rest),
         {:ok, mode} <- mode(opts),
         :ok <- confirm_batch_abort(global, opts, mode, rest),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         :ok <- prepare_journal(config, mode),
         journal = journal(mode, config),
         {:ok, entries} <- entries(config, rest, mode, journal, opts),
         {:ok, fetch_errors} <- fetch(config, entries, opts) do
      progress = Progress.callback(global, "rebasing")
      total = length(entries)

      {results, journal_error} =
        entries
        |> Enum.with_index(1)
        |> Enum.map_reduce(nil, fn {entry, index}, journal_error ->
          Progress.notify(progress, {:start, index, total, entry.handle})
          result = execute(entry, mode, fetch_errors, journal, opts) |> refresh(config)
          Progress.notify(progress, progress_event(index, total, entry, result))

          error =
            journal_error ||
              case record_result(config, mode, result) do
                :ok -> nil
                {:error, error} -> error
              end

          {result, error}
        end)

      data = %{
        mode: mode,
        fetched: !!opts[:fetch],
        entries: Enum.map(results, &Map.drop(&1, [:checkout, :repo_struct]))
      }

      if journal_error do
        {:partial, data, &render/1, journal_error}
      else
        respond(data)
      end
    end
  end

  defp prepare_journal(config, :start) do
    RebaseJournal.save(config, %{
      "started_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "entries" => []
    })
  end

  defp prepare_journal(_config, _mode), do: :ok

  defp include_snoozed_opt(opts, global) do
    if global.include_snoozed, do: Keyword.put(opts, :include_snoozed, true), else: opts
  end

  defp journal(mode, config) when mode in [:abort, :continue], do: RebaseJournal.load(config)
  defp journal(_mode, _config), do: nil

  defp strict do
    [
      continue: :boolean,
      abort: :boolean,
      fetch: :boolean,
      all: :boolean,
      project: :keep,
      verify: :boolean,
      ff: :boolean,
      autostash: :boolean,
      autosquash: :boolean,
      upstream: :boolean
    ] ++ Helpers.global_strict()
  end

  defp validate_options(opts, rest) do
    cond do
      opts[:continue] && opts[:abort] ->
        {:error, Error.new(:usage, "--continue and --abort are mutually exclusive")}

      opts[:fetch] && (opts[:continue] || opts[:abort]) ->
        {:error, Error.new(:usage, "--fetch only applies when starting a rebase")}

      (Keyword.has_key?(opts, :verify) or
         Keyword.has_key?(opts, :ff) or
         Keyword.has_key?(opts, :autostash) or
         Keyword.has_key?(opts, :autosquash) or
         Keyword.has_key?(opts, :upstream)) and
          (opts[:continue] || opts[:abort]) ->
        {:error,
         Error.new(
           :usage,
           "--verify/--no-verify, --ff/--no-ff, --autostash/--no-autostash, " <>
             "--autosquash/--no-autosquash and --upstream only apply when starting a rebase"
         )}

      opts[:all] && Keyword.has_key?(opts, :project) ->
        {:error, Error.new(:usage, "--all and --project are mutually exclusive")}

      opts[:all] && rest != [] ->
        {:error, Error.new(:usage, "--all does not take a target")}

      Keyword.has_key?(opts, :project) && rest != [] ->
        {:error, Error.new(:usage, "--project does not take targets")}

      true ->
        :ok
    end
  end

  defp mode(opts) do
    cond do
      opts[:continue] -> {:ok, :continue}
      opts[:abort] -> {:ok, :abort}
      true -> {:ok, :start}
    end
  end

  defp confirm_batch_abort(global, opts, :abort, []) do
    Helpers.require_confirmation(global, opts, "abort every in-progress rebase?")
  end

  defp confirm_batch_abort(_global, _opts, _mode, _rest), do: :ok

  defp entries(config, rest, mode, journal, opts) do
    include_snoozed? = !!opts[:include_snoozed] or mode in [:continue, :abort]
    projects = Keyword.get_values(opts, :project)

    cond do
      projects != [] ->
        projects
        |> Enum.map(&entries_for_project(config, &1, mode, include_snoozed?))
        |> combine_entries()

      rest != [] ->
        rest
        |> Enum.map(fn target -> target_entries(config, target, mode, opts) end)
        |> combine_entries()

      true ->
        all_entries(config, mode, journal, include_snoozed?)
    end
  end

  defp target_entries(config, target, mode, opts) do
    with {:ok, resolved} <- Targets.resolve(config, target) do
      resolved_entries(config, resolved, mode, opts)
    end
  end

  defp combine_entries(results) do
    Enum.reduce_while(results, {:ok, []}, fn
      {:ok, entries}, {:ok, acc} -> {:cont, {:ok, acc ++ entries}}
      {:error, error}, _acc -> {:halt, {:error, error}}
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.uniq_by(entries, & &1.path)}
      {:error, error} -> {:error, error}
    end
  end

  defp all_entries(config, mode, journal, include_snoozed?) do
    checkouts = Checkouts.list(config, kind: "worktree", source: "managed")
    had_checkouts? = checkouts != []

    checkouts =
      if include_snoozed? do
        checkouts
      else
        Enum.reject(checkouts, &MapSet.member?(snoozed_checkout_ids(config), &1.id))
      end

    checkouts =
      cond do
        mode == :continue ->
          Enum.filter(checkouts, &Operation.rebase?(Operation.read(&1.path)))

        mode == :abort ->
          paths = journal_paths(journal)

          Enum.filter(
            checkouts,
            &(Operation.rebase?(Operation.read(&1.path)) or MapSet.member?(paths, &1.path))
          )

        true ->
          checkouts
      end

    if checkouts == [] and had_checkouts? and not include_snoozed? do
      {:error,
       Error.new(:not_found, "all workspaces are snoozed",
         hint: "use --include-snoozed to rebase them anyway"
       )}
    else
      {:ok, Enum.map(checkouts, &entry_for_checkout/1)}
    end
  end

  defp snoozed_checkout_ids(config) do
    config
    |> Workspaces.list()
    |> Enum.filter(&Workspaces.snoozed?/1)
    |> Enum.flat_map(fn workspace -> Enum.map(workspace.members, & &1.checkout_id) end)
    |> MapSet.new()
  end

  defp entries_for_project(config, name, mode, include_snoozed?) do
    with {:ok, project} <- Projects.get(config, name) do
      workspaces =
        config
        |> Workspaces.list()
        |> Enum.filter(fn workspace ->
          elem(Workspaces.parts(workspace), 0) == project.name
        end)
        |> then(fn workspaces ->
          if include_snoozed? or mode in [:continue, :abort] do
            workspaces
          else
            Enum.reject(workspaces, &Workspaces.snoozed?/1)
          end
        end)

      cond do
        workspaces == [] ->
          {:error,
           Error.new(:not_found, "project #{project.name} has no active, unsnoozed workspaces",
             hint:
               "create one with `gitspace co #{project.name} --topic ...` or use --include-snoozed"
           )}

        true ->
          entries =
            workspaces
            |> Enum.flat_map(fn workspace ->
              Enum.map(workspace.members, &entry_for_member(workspace, &1))
            end)
            |> Enum.uniq_by(& &1.path)

          entries =
            if mode in [:continue, :abort] do
              Enum.map(entries, &maybe_skip(&1, mode))
            else
              entries
            end

          {:ok, entries}
      end
    end
  end

  defp resolved_entries(config, {:project, project}, mode, opts) do
    entries_for_project(
      config,
      project.name,
      mode,
      !!opts[:include_snoozed] or mode in [:continue, :abort]
    )
  end

  defp resolved_entries(_config, {:workspace, workspace}, mode, _opts) do
    entries =
      Enum.map(workspace.members, fn member ->
        entry_for_member(workspace, member)
      end)

    entries =
      if mode in [:continue, :abort] do
        Enum.map(entries, &maybe_skip(&1, mode))
      else
        entries
      end

    {:ok, entries}
  end

  defp resolved_entries(_config, {:member, workspace, member}, mode, _opts) do
    if member.ownership == "borrowed" do
      {:error,
       Error.new(:refused, "#{workspace.name}:#{Targets.member_name(member)} is borrowed",
         hint: "borrowed checkouts are never rebased"
       )}
    else
      entry = entry_for_member(workspace, member)
      {:ok, [maybe_skip(entry, mode)]}
    end
  end

  defp resolved_entries(_config, {:checkout, checkout}, mode, _opts) do
    {:ok, [maybe_skip(entry_for_checkout(checkout), mode)]}
  end

  defp resolved_entries(config, {:repo, repo}, mode, _opts) do
    case Checkouts.list(config, repo: repo.slug) do
      [checkout] ->
        {:ok, [maybe_skip(entry_for_checkout(checkout), mode)]}

      [] ->
        {:error,
         Error.new(:not_found, "no indexed checkouts for #{repo.slug}",
           hint: "create one with `gitspace checkout #{repo.slug} --topic ...`"
         )}

      many ->
        {:error,
         Error.new(:ambiguous, "#{repo.slug} has #{length(many)} checkouts",
           hint: "use a workspace, workspace:member or checkout to rebase"
         )}
    end
  end

  defp resolved_entries(_config, _resolved, _mode, _opts) do
    {:error,
     Error.new(
       :usage,
       "rebase needs a workspace, workspace:member, checkout or unambiguous repo target"
     )}
  end

  defp entry_for_member(workspace, member) do
    %{
      handle: Targets.handle(workspace, member),
      path: member.checkout.path,
      ownership: member.ownership,
      checkout: member.checkout,
      repo_struct: Targets.repository(member.checkout),
      repo: Targets.repo_alias(member.checkout),
      skip: nil
    }
  end

  defp entry_for_checkout(checkout) do
    %{
      handle: Targets.repo_alias(checkout),
      path: checkout.path,
      ownership: nil,
      checkout: checkout,
      repo_struct: Targets.repository(checkout),
      repo: Targets.repo_alias(checkout),
      skip: nil
    }
  end

  defp maybe_skip(entry, mode) when mode in [:continue, :abort] do
    if entry.ownership != "borrowed" and not rebase_in_progress?(entry) do
      Map.put(entry, :skip, "no rebase in progress")
    else
      entry
    end
  end

  defp maybe_skip(entry, _mode), do: entry

  defp rebase_in_progress?(entry) do
    Operation.rebase?(Operation.read(entry.path))
  end

  defp fetch(config, entries, opts) do
    if opts[:fetch] do
      do_fetch(config, entries)
    else
      {:ok, %{}}
    end
  end

  defp do_fetch(config, entries) do
    entries
    |> Enum.map(& &1.repo_struct)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
    |> Enum.reduce(%{}, fn repo, errors ->
      cond do
        is_nil(repo.bare_path) ->
          # External checkouts have their own remote; there is no mirror to fetch.
          errors

        true ->
          case Repos.fetch(config, repo) do
            {:ok, _} -> errors
            {:error, error} -> Map.put(errors, repo.id, error.message)
          end
      end
    end)
    |> then(&{:ok, &1})
  end

  defp execute(entry, :abort, _fetch_errors, journal, _opts) do
    operation = Operation.read(entry.path)

    cond do
      entry.ownership == "borrowed" ->
        skipped(entry, "borrowed")

      not File.dir?(entry.path) ->
        failed(entry, :error, "checkout directory is missing", nil)

      operation && Operation.rebase?(operation) ->
        execute_rebase(entry, :abort, [])

      operation ->
        skipped(entry, Operation.describe(operation))

      true ->
        case RebaseJournal.entry(journal, entry.path) do
          nil -> skipped(entry, "no rebase in progress and no recorded rebase")
          record -> rollback(entry, record)
        end
    end
  end

  defp execute(entry, mode, fetch_errors, _journal, opts) do
    operation = Operation.read(entry.path)

    cond do
      entry.ownership == "borrowed" ->
        skipped(entry, "borrowed")

      not File.dir?(entry.path) ->
        failed(entry, :error, "checkout directory is missing", nil)

      fetch_error = fetch_errors[repo_id(entry)] ->
        failed(entry, :error, "fetch failed: #{fetch_error}", "run `gitspace repo fetch` first")

      entry.skip ->
        skipped(entry, entry.skip)

      mode == :start and operation != nil ->
        skipped(entry, Operation.describe(operation))

      true ->
        execute_rebase(entry, mode, opts)
    end
  end

  defp rollback(entry, record) do
    old = record["old_head"]
    new = record["new_head"]
    branch = record["branch"]

    cond do
      is_nil(old) ->
        skipped(entry, "no recorded pre-rebase head")

      is_nil(new) ->
        skipped(entry, "the recorded rebase did not complete")

      old == new ->
        skipped(entry, "nothing to roll back")

      true ->
        rollback_clean(entry, old, new, branch)
    end
  end

  defp rollback_clean(entry, old, new, branch) do
    case Status.read(entry.path) do
      {:error, reason} ->
        failed(entry, :error, error_text(reason), nil)

      {:ok, status} ->
        cond do
          status.head != new ->
            skipped(entry, "HEAD moved since the rebase; not rolling back")

          status.dirty > 0 or status.untracked > 0 ->
            skipped(entry, "working tree has changes; not rolling back")

          true ->
            reset(entry, old, new, branch)
        end
    end
  end

  defp reset(entry, old, new, branch) do
    ref = anchor(entry.path, old)

    case Git.run(["reset", "--hard", old], cd: entry.path) do
      {:ok, _} ->
        # The restored head is reachable from the branch again; the anchor has
        # done its job and must not accumulate.
        _ = Git.run(["update-ref", "-d", ref], cd: entry.path)

        Map.merge(base(entry), %{
          status: :rolled_back,
          branch: branch,
          old_head: new,
          new_head: old,
          commits: nil,
          step: nil,
          total: nil,
          files: [],
          hint: nil
        })

      {:error, result} ->
        failed(
          entry,
          :error,
          last_line(result.stdout <> result.stderr),
          "git reset --hard failed; pre-rebase head kept at #{ref}"
        )
    end
  end

  defp anchor(path, head) do
    ref =
      "refs/gitspace/keep/rebase/" <>
        Integer.to_string(System.system_time(:second)) <>
        "-" <>
        Integer.to_string(System.unique_integer([:positive])) <>
        "-" <> String.slice(head, 0, 12)

    _ = Git.run(["update-ref", ref, head], cd: path)
    ref
  end

  defp repo_id(%{repo_struct: %Repository{id: id}}), do: id
  defp repo_id(_entry), do: nil

  defp execute_rebase(entry, mode, opts) do
    result =
      case mode do
        :start -> Rebase.start(entry.path, opts)
        :continue -> Rebase.continue(entry.path)
        :abort -> Rebase.abort(entry.path)
      end

    case result do
      {:ok, result} ->
        Map.merge(base(entry), Map.drop(result, [:output]))

      {:error, failure} ->
        Map.merge(base(entry), %{
          status: :failed,
          kind: failure.kind,
          error: failure.message,
          hint: failure.hint
        })
    end
  end

  defp skipped(entry, reason) do
    %{
      handle: entry.handle,
      path: entry.path,
      repo: entry.repo,
      ownership: entry.ownership,
      status: :skipped,
      reason: reason,
      checkout: entry.checkout
    }
  end

  defp failed(entry, kind, message, hint) do
    %{
      handle: entry.handle,
      path: entry.path,
      repo: entry.repo,
      ownership: entry.ownership,
      status: :failed,
      kind: kind,
      error: message,
      hint: hint,
      checkout: entry.checkout
    }
  end

  defp refresh(%{checkout: checkout} = entry, config) do
    _ = Checkouts.refresh(config, checkout)
    entry
  end

  defp refresh(entry, _config), do: entry

  defp progress_event(index, total, entry, %{status: :conflict} = result) do
    progress =
      if is_integer(result[:step]) and is_integer(result[:total]),
        do: "conflict (#{result.step}/#{result.total})",
        else: "conflict"

    {:error, index, total, entry.handle, progress}
  end

  defp progress_event(index, total, entry, %{status: :failed} = result) do
    {:error, index, total, entry.handle, result[:error] || "failed"}
  end

  defp progress_event(index, total, entry, %{status: :skipped, reason: reason}) do
    {:skip, index, total, entry.handle, reason}
  end

  defp progress_event(index, total, entry, _result) do
    {:ok, index, total, entry.handle}
  end

  defp respond(%{entries: entries} = data) do
    failures = Enum.filter(entries, &(&1.status in [:conflict, :failed]))

    cond do
      failures == [] ->
        {:ok, data, &render/1}

      length(entries) == 1 ->
        failure = hd(failures)
        code = if failure.status == :conflict, do: :conflict, else: failure[:kind] || :refused

        {:partial, data, &render/1,
         Error.new(code, failure_message(failure),
           hint: failure[:hint],
           details: data
         )}

      true ->
        {:partial, data, &render/1,
         Error.new(:partial, "#{length(failures)} rebase(s) need attention",
           hint: Enum.map_join(failures, ", ", & &1.handle),
           details: data
         )}
    end
  end

  defp failure_message(%{status: :conflict} = entry) do
    files = length(List.wrap(entry[:files]))
    "rebase conflict for #{entry.handle} (#{files} file(s))"
  end

  defp failure_message(entry), do: "#{entry.handle}: #{entry[:error] || "rebase failed"}"

  defp render(%{entries: entries, mode: mode}) do
    if entries == [] do
      IO.puts(empty_text(mode))
    else
      Enum.each(entries, fn entry ->
        IO.puts("#{entry.handle}  #{entry.path}")
        render_entry(entry)
        IO.puts("")
      end)
    end
  end

  defp empty_text(:start), do: "(no managed worktrees)"
  defp empty_text(_mode), do: "(no rebase in progress)"

  defp render_entry(entry) do
    if entry[:branch], do: IO.puts("  branch:   #{entry.branch}")
    if entry[:upstream], do: IO.puts("  upstream: #{entry.upstream}")
    IO.puts("  result:   #{result_text(entry)}")

    if entry[:files] not in [nil, []] do
      IO.puts("  files:    #{Enum.join(entry.files, ", ")}")
    end

    if entry[:hint], do: IO.puts("  hint:     #{entry.hint}")
  end

  defp result_text(%{status: :rebased} = entry) do
    "rebased" <> commits_text(entry) <> heads_text(entry)
  end

  defp result_text(%{status: :up_to_date}), do: "up to date"

  defp result_text(%{status: :conflict} = entry) do
    progress =
      if is_integer(entry[:step]) and is_integer(entry[:total]),
        do: " (#{entry.step}/#{entry.total})",
        else: ""

    "conflict#{progress}"
  end

  defp result_text(%{status: :aborted} = entry), do: "aborted" <> heads_text(entry)
  defp result_text(%{status: :rolled_back} = entry), do: "rolled back" <> heads_text(entry)
  defp result_text(%{status: :skipped, reason: reason}), do: "skipped (#{reason})"
  defp result_text(%{status: :failed, error: error}), do: "failed — #{error}"
  defp result_text(entry), do: inspect(entry.status)

  defp commits_text(%{commits: commits}) when is_integer(commits) and commits > 0 do
    if commits == 1, do: " 1 commit", else: " #{commits} commits"
  end

  defp commits_text(_entry), do: ""

  defp heads_text(%{old_head: old, new_head: new}) when is_binary(old) and is_binary(new) do
    " (#{short(old)} -> #{short(new)})"
  end

  defp heads_text(%{new_head: new}) when is_binary(new), do: " (-> #{short(new)})"
  defp heads_text(_entry), do: ""

  defp short(sha), do: String.slice(sha, 0, 7)

  defp base(entry) do
    %{
      handle: entry.handle,
      path: entry.path,
      repo: entry.repo,
      ownership: entry.ownership,
      checkout: entry.checkout
    }
  end

  defp last_line(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, ["warning:", "hint:"]))
    |> List.last()
    |> case do
      nil -> "git reset --hard failed"
      line -> line |> String.replace_prefix("error: ", "") |> String.replace_prefix("fatal: ", "")
    end
  end

  defp journal_paths(nil), do: MapSet.new()

  defp journal_paths(journal) do
    journal
    |> Map.get("entries", [])
    |> Enum.map(& &1["path"])
    |> MapSet.new()
  end

  defp record_result(config, :start, result) do
    case Map.get(result, :old_head) do
      head when is_binary(head) ->
        RebaseJournal.record(config, result.path, %{
          "repo" => result[:repo],
          "branch" => result[:branch],
          "old_head" => head,
          "new_head" => result[:new_head],
          "status" => Atom.to_string(result.status)
        })

      _ ->
        :ok
    end
  end

  defp record_result(config, :continue, %{status: :rebased} = result) do
    RebaseJournal.record(config, result.path, %{
      "branch" => result[:branch],
      "new_head" => result[:new_head],
      "status" => "rebased"
    })
  end

  defp record_result(config, :continue, %{status: :conflict} = result) do
    RebaseJournal.record(config, result.path, %{"status" => "conflict"})
  end

  defp record_result(_config, _mode, _result), do: :ok

  defp error_text(%{stderr: stderr}) when is_binary(stderr) and stderr != "",
    do: String.trim(stderr)

  defp error_text(other), do: inspect(other)
end

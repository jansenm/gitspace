defmodule Gitspace.CLI.Keep do
  @moduledoc false

  alias Gitspace.{Error, Keep, Projects, Targets}
  alias Gitspace.CLI.{Helpers, Output}
  alias Gitspace.Index.Repository

  def run(global, args) do
    case args do
      ["ls" | rest] -> list(global, rest)
      ["prune" | rest] -> prune(global, rest)
      ["help"] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [] -> {:ok, %{help: help()}, fn %{help: help} -> IO.puts(help) end}
      [other | _] -> {:error, Error.new(:usage, "unknown keep command: #{other}")}
    end
  end

  defp list(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, Helpers.global_strict()),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, repo_filter} <- selected_repos(config, rest) do
      entries =
        config
        |> Keep.list()
        |> filter_entries(repo_filter)

      level = Helpers.verbosity_level(global, opts)

      {:ok, %{entries: entries}, &render_list(&1, level)}
    end
  end

  defp filter_entries(entries, nil), do: entries

  defp filter_entries(entries, slugs),
    do: Enum.filter(entries, &MapSet.member?(slugs, &1.repo))

  defp selected_repos(_config, []), do: {:ok, nil}

  defp selected_repos(config, targets) do
    targets
    |> Enum.reduce_while({:ok, []}, fn target, {:ok, acc} ->
      with {:ok, resolved} <- Targets.resolve(config, target),
           {:ok, repos} <- repositories_for(config, resolved) do
        {:cont, {:ok, acc ++ repos}}
      else
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, repos} ->
        slugs = repos |> Enum.reject(&is_nil/1) |> Enum.map(& &1.slug) |> MapSet.new()
        {:ok, slugs}

      error ->
        error
    end
  end

  defp repositories_for(_config, {:workspace, workspace}) do
    workspace.members
    |> Enum.map(&Targets.repository(&1.checkout))
    |> collect_repositories()
  end

  defp repositories_for(_config, {:member, _workspace, member}) do
    [Targets.repository(member.checkout)]
    |> collect_repositories()
  end

  defp repositories_for(_config, {:checkout, checkout}) do
    [Targets.repository(checkout)]
    |> collect_repositories()
  end

  defp repositories_for(_config, {:repo, repo}), do: {:ok, [repo]}

  defp repositories_for(config, {:project, project}) do
    with {:ok, repos} <- Projects.resolve_members(config, project) do
      config_repo =
        case project.config_repo do
          nil ->
            []

          key ->
            case Gitspace.Repo.get_by(Repository, remote_key: key) do
              nil -> []
              repo -> [repo]
            end
        end

      {:ok, repos ++ config_repo}
    end
  end

  defp collect_repositories(repos) do
    {:ok, Enum.reject(repos, &is_nil/1)}
  end

  defp prune(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, prune_strict()),
         :ok <- Helpers.no_extra_args(rest),
         :ok <- validate_older_than(opts),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      preview = Keep.prune(config, older_than: opts[:older_than], dry_run: true)

      with :ok <- confirm(global, opts, preview) do
        result =
          Keep.prune(config,
            older_than: opts[:older_than],
            dry_run: opts[:dry_run],
            gc: opts[:gc]
          )

        {:ok, Map.put(result, :dry_run, !!opts[:dry_run]), &render_prune/1}
      end
    end
  end

  defp prune_strict do
    [older_than: :integer, dry_run: :boolean, gc: :boolean] ++ Helpers.global_strict()
  end

  defp validate_older_than(opts) do
    case opts[:older_than] do
      nil -> :ok
      days when is_integer(days) and days >= 0 -> :ok
      _ -> {:error, Error.new(:usage, "--older-than must be a non-negative integer")}
    end
  end

  defp confirm(global, opts, preview) do
    orphaned = Enum.count(preview.pruned, &(not &1.redundant))

    cond do
      opts[:dry_run] ->
        :ok

      orphaned > 0 ->
        Helpers.require_confirmation(
          global,
          opts,
          "delete #{length(preview.pruned)} keep ref(s), including #{orphaned} orphaned commit(s)?"
        )

      true ->
        :ok
    end
  end

  defp render_list(%{entries: entries}, level) do
    case level do
      2 ->
        entries
        |> Enum.map(&entry_block(&1, 2))
        |> print_blocks()

      1 ->
        entries
        |> Enum.map(&entry_block(&1, 1))
        |> print_blocks()

      _ ->
        render_list_table(entries)
    end
  end

  defp render_list_table(entries) do
    Output.table(
      ["REPO", "KIND", "AGE", "STATE"],
      Enum.map(entries, fn entry ->
        [entry.repo, entry.kind, age(entry.age_days), state(entry)]
      end)
    )
  end

  defp entry_block(entry, 1) do
    fields =
      [
        {"repo", entry.repo},
        {"kind", entry.kind}
      ] ++
        optional_field("age", if(is_integer(entry.age_days), do: age(entry.age_days))) ++
        [{"state", state(entry)}]

    render_block(entry.ref || "-", fields)
  end

  defp entry_block(entry, 2) do
    fields = [
      {"repo", entry.repo || "-"},
      {"mirror", entry.mirror || "-"},
      {"ref", entry.ref || "-"},
      {"kind", entry.kind || "-"},
      {"sha", entry.sha || "-"},
      {"age", if(is_integer(entry.age_days), do: age(entry.age_days), else: "-")},
      {"created", format_datetime(entry.created_at)},
      {"redundant", yes_no(entry.redundant)}
    ]

    render_block(entry.ref || "-", fields)
  end

  defp state(%{redundant: true}), do: "redundant"
  defp state(_entry), do: "kept"

  defp yes_no(true), do: "yes"
  defp yes_no(_value), do: "no"

  defp format_datetime(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp format_datetime(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp format_datetime(_value), do: "-"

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

  defp render_prune(%{dry_run: true} = result) do
    IO.puts("would prune #{length(result.pruned)} keep ref(s)")

    result.pruned
    |> Enum.group_by(& &1.repo)
    |> Enum.sort_by(fn {repo, _} -> repo end)
    |> Enum.each(fn {repo, entries} ->
      IO.puts("  #{repo}: #{length(entries)}")
    end)

    if result.kept != [], do: IO.puts("kept #{length(result.kept)}")
  end

  defp render_prune(result) do
    IO.puts("pruned #{length(result.pruned)} keep ref(s)")

    result.pruned
    |> Enum.group_by(& &1.repo)
    |> Enum.sort_by(fn {repo, _} -> repo end)
    |> Enum.each(fn {repo, entries} ->
      IO.puts("  #{repo}: #{length(entries)}")
    end)

    if result.kept != [], do: IO.puts("kept #{length(result.kept)}")

    Enum.each(result.errors, fn error ->
      IO.puts(:stderr, "failed #{error.repo} #{error.ref}: #{error.error}")
    end)

    Enum.each(result.gc, fn gc ->
      if gc[:error], do: IO.puts(:stderr, "gc #{gc.mirror}: #{gc.error}")
    end)
  end

  defp age(nil), do: "?"
  defp age(days), do: "#{days}d"

  def help do
    """
    USAGE
      gitspace doctor keep ls [target...] [--verbose|-v|-vv] [--json]
      gitspace doctor keep prune [--older-than DAYS] [--dry-run] [--gc] [--yes] [--json]

    LISTING
      `keep ls` shows REPO, KIND, AGE and STATE (redundant or kept) by default.
      Without targets it lists anchors in every repository. Targets filter the
      repositories using the usual selectors: workspace (`demo@main`),
      workspace:member (`demo@main:api`), checkout path, repository alias,
      `repo:<name>` and `project:<name>`. Multiple targets are combined and
      deduplicated. -v/--verbose prints one block per ref with its ref name,
      repo, kind, age and state; -vv prints the complete record including
      mirror, commit hash, created timestamp and raw redundant flag.

    Keep refs anchor commits under refs/gitspace/keep/ before a worktree is
    removed or its stale metadata is pruned. `prune` always removes redundant
    anchors whose commit is reachable from a branch, remote or tag. Orphaned
    anchors are only removed when --older-than is given; that asks for
    confirmation unless --yes is passed. --gc repacks mirrors that lost refs.
    """
  end
end

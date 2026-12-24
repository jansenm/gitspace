defmodule Gitspace.CLI.Co do
  @moduledoc false

  alias Gitspace.{Create, Error}
  alias Gitspace.CLI.{Helpers, HookOutput, Output, Prompt}
  alias Gitspace.CLI.Render.Common

  def run(global, args) do
    with {:ok, opts, rest} <- Helpers.parse(args, strict()),
         {:ok, target} <- one_arg(rest, "gitspace co <project>[@<ref>]"),
         {:ok, project, ref} <- split_target(target),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config) do
      create_opts = [
        topic: opts[:topic],
        only: Keyword.get_values(opts, :only),
        exclude: Keyword.get_values(opts, :exclude),
        as: Keyword.get_values(opts, :as),
        as_is: opts[:as_is],
        branch: opts[:branch],
        base: opts[:base],
        detach: opts[:detach],
        labels: Keyword.get_values(opts, :label),
        description: opts[:description],
        fetch: opts[:fetch],
        dry_run: opts[:dry_run],
        setup: opts[:setup],
        no_setup: opts[:setup] == false,
        created_by: "co",
        on_occupied: occupied_handler(global)
      ]

      case Create.co(config, project, ref, create_opts) do
        {:ok, result} ->
          {:ok, co_data(result, ref), &render/1}

        {:partial, result, failures} ->
          {:partial, co_data(result, ref), &render/1, partial_error(result, failures)}

        {:error, error} ->
          {:error, error}
      end
    end
  end

  defp strict do
    [
      topic: :string,
      only: :keep,
      exclude: :keep,
      as: :keep,
      as_is: :boolean,
      branch: :string,
      base: :string,
      detach: :boolean,
      label: :keep,
      description: :string,
      fetch: :boolean,
      dry_run: :boolean,
      setup: :boolean
    ] ++ Helpers.global_strict()
  end

  defp occupied_handler(global) do
    if not global.json and Output.tty?() do
      &Prompt.occupied/1
    end
  end

  defp split_target(target) do
    case String.split(target, "@", parts: 2) do
      [project] when project != "" ->
        {:ok, project, nil}

      [project, ref] when project != "" and ref != "" ->
        {:ok, project, ref}

      _ ->
        {:error,
         Error.new(:usage, "usage: gitspace co <project>[@<ref>]",
           hint:
             "for example: gitspace co vemags --topic MT4711 (defaults) or gitspace co vemags@main --topic MT4711"
         )}
    end
  end

  defp one_arg([arg], _usage), do: {:ok, arg}
  defp one_arg(_rest, usage), do: {:error, Error.new(:usage, "usage: #{usage}")}

  defp co_data(result, ref) do
    first =
      case result.members do
        [member | _] -> member
        [] -> %{}
      end

    %{
      project: result.project,
      topic: result.topic,
      workspace: result.workspace,
      work: result.workspace,
      path: result.path,
      marker: result.marker_path,
      marker_path: result.marker_path,
      ref: ref,
      labels: result.labels,
      description: result.description,
      base: result.base,
      dry_run: result.dry_run,
      created: result.created,
      direnv: result.direnv,
      direnv_error: result.direnv_error,
      setup: result.setup,
      setup_error: result.setup_error,
      members: Enum.map(result.members, &member_map/1),
      name: first[:name],
      repo: first[:repo],
      head: first[:head],
      branch: first[:branch],
      detached: first[:detached],
      ownership: first[:ownership],
      reused:
        result.members != [] and
          Enum.all?(result.members, &(&1.action in ["reused", "kept"]))
    }
  end

  defp member_map(member) do
    %{
      repo: member[:repo],
      name: member[:name],
      path: member[:path],
      branch: member[:branch],
      detached: member[:detached],
      ref: member[:ref],
      head: member[:head],
      ownership: member[:ownership],
      role: member[:role],
      action: member[:action]
    }
  end

  defp partial_error(result, failures) do
    total = length(result.members) + length(failures)
    failed = length(failures)
    names = failures |> Enum.map(& &1.repo) |> Enum.uniq() |> Enum.join(", ")

    Error.new(
      :partial,
      "#{result.workspace} created partially: #{failed} of #{total} member(s) failed: #{names}",
      hint: "fix the reported member and re-run; existing members are untouched",
      details: Map.put(result, :failures, Enum.map(failures, &Map.drop(&1, [:error])))
    )
  end

  defp render(data) do
    action =
      cond do
        data.reused -> "already checked out"
        data.dry_run and data.created -> "would create"
        data.dry_run -> "would update"
        Enum.all?(data.members, &(&1.action == "created")) -> "created"
        true -> "updated"
      end

    fields =
      [
        {"project", data.project},
        {"topic", data.topic},
        {"ref", data.ref || "(each repository default)"},
        {"labels", Common.labels_label(data.labels)}
      ] ++
        Output.optional_field("base", data.base) ++
        Output.optional_field("direnv", data.direnv)

    IO.puts(Output.block("#{action}: #{data.path}", fields))

    if data.direnv_error do
      IO.puts(:stderr, "warning: direnv: #{data.direnv_error}")
    end

    if data.direnv && not data.dry_run do
      IO.puts("direnv: run `direnv allow #{data.direnv |> Path.dirname() |> shell_quote()}`")
    end

    HookOutput.render(data.workspace, data.setup, data.setup_error)

    IO.puts("")

    Output.table(
      ["ACTION", "MEMBER", "BRANCH", "PATH"],
      Enum.map(data.members, fn member ->
        [
          member.action,
          member.name || member.repo,
          member.branch || "(detached)",
          member.path
        ]
      end)
    )
  end

  defp shell_quote(value) do
    "'" <> String.replace(to_string(value), "'", "'\\''") <> "'"
  end
end

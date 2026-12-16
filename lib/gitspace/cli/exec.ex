defmodule Gitspace.CLI.Exec do
  @moduledoc false

  alias Gitspace.{Error, Scripts, Targets}
  alias Gitspace.CLI.Helpers

  def run(global, args) do
    with {before, command} <- split_command(args),
         {:ok, opts, rest} <- Helpers.parse(before, strict()),
         opts = filter_opts(opts),
         {:ok, jobs} <- jobs(opts[:jobs]),
         {:ok, target} <- target(rest),
         {:ok, command_line, argv} <- command(command),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, {workspace, member}} <- Targets.workspace_context(config, target) do
      members = selected_members(workspace, member, opts)

      cond do
        members == [] ->
          {:error, Error.new(:not_found, "no selected members")}

        opts[:dry_run] ->
          data = %{
            workspace: workspace.name,
            command: command_line,
            dry_run: true,
            results:
              Enum.map(members, fn current ->
                %{member: member_name(current), command: command_line, status: nil}
              end)
          }

          {:result, data, &render_plan/1, 0}

        true ->
          capture? = global.json or jobs > 1

          results =
            execute(
              config,
              workspace,
              members,
              command_line,
              argv,
              jobs,
              opts,
              capture?,
              not global.json
            )

          failed = Enum.any?(results, &(&1.status != 0))
          code = if failed, do: 1, else: 0

          {:result,
           %{workspace: workspace.name, command: command_line, dry_run: false, results: results},
           &render_result/1, code}
      end
    end
  end

  defp execute(config, workspace, members, command, argv, jobs, opts, capture?, print) do
    if capture? do
      members
      |> Task.async_stream(
        fn current ->
          name = member_name(current)

          try do
            capture_member(config, workspace, current, name, command, argv)
          rescue
            error ->
              %{member: name, status: nil, reason: Exception.message(error), output: nil}
          catch
            kind, reason ->
              %{member: name, status: nil, reason: "#{kind}: #{inspect(reason)}", output: nil}
          end
        end,
        max_concurrency: jobs,
        ordered: true,
        timeout: :infinity
      )
      |> Enum.map(fn
        {:ok, result} ->
          result

        {:exit, reason} ->
          %{member: "-", status: nil, reason: "process exited: #{inspect(reason)}", output: nil}
      end)
      |> then(fn results ->
        if print, do: Enum.each(results, &print_result/1)
        results
      end)
    else
      Enum.reduce_while(members, [], fn current, results ->
        name = member_name(current)
        IO.puts("== #{name}")

        case run_member(config, workspace, current, name, command, argv) do
          {:ok, status} ->
            results = [%{member: name, status: status, reason: nil, output: nil} | results]

            if status == 0 or opts[:keep_going] do
              {:cont, results}
            else
              {:halt, results}
            end

          {:error, error} ->
            results = [%{member: name, status: nil, reason: error.message, output: nil} | results]
            if opts[:keep_going], do: {:cont, results}, else: {:halt, results}
        end
      end)
      |> Enum.reverse()
    end
  end

  defp capture_member(config, workspace, member, name, command, argv) do
    case Scripts.env(config, "#{workspace.name}:#{name}", %{"GITSPACE_COMMAND" => command}) do
      {:ok, env} ->
        case Scripts.run_command(hd(argv), tl(argv),
               cd: member.checkout.path,
               env: env,
               output: :capture
             ) do
          {:ok, status, output} -> %{member: name, status: status, reason: nil, output: output}
          {:error, error} -> %{member: name, status: nil, reason: error.message, output: nil}
        end

      {:error, error} ->
        %{member: name, status: nil, reason: error.message, output: nil}
    end
  end

  defp run_member(config, workspace, member, name, command, argv) do
    with {:ok, env} <-
           Scripts.env(config, "#{workspace.name}:#{name}", %{"GITSPACE_COMMAND" => command}) do
      Scripts.run_command(hd(argv), tl(argv),
        cd: member.checkout.path,
        env: env,
        output: :stream
      )
    end
  end

  defp print_result(result) do
    IO.puts("== #{result.member}")

    if is_binary(result.output) and result.output != "" do
      IO.write(result.output)
      unless String.ends_with?(result.output, "\n"), do: IO.write("\n")
    end
  end

  defp render_plan(data) do
    Enum.each(data.results, fn result ->
      IO.puts("#{result.member}: #{result.command}")
    end)
  end

  defp render_result(data) do
    Enum.each(data.results, fn result ->
      if result.status != 0 do
        reason = result.reason || "exited with status #{result.status}"
        IO.puts(:stderr, "failed #{result.member}: #{reason}")
      end
    end)
  end

  defp selected_members(workspace, member, opts) do
    only = name_set(opts[:only])
    excluded = name_set(opts[:exclude])

    members = if member, do: [member], else: workspace.members

    Enum.filter(members, fn current ->
      names = member_names(current)

      not Enum.any?(names, &MapSet.member?(excluded, &1)) and
        (MapSet.size(only) == 0 or Enum.any?(names, &MapSet.member?(only, &1)))
    end)
  end

  defp member_name(member) do
    member.name || (member.checkout.repository && member.checkout.repository.slug) ||
      Path.basename(member.checkout.path)
  end

  defp member_names(member) do
    [member.name, member.checkout.repository && member.checkout.repository.slug]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp filter_opts(opts) do
    opts
    |> Keyword.put(:only, Keyword.get_values(opts, :only))
    |> Keyword.put(:exclude, Keyword.get_values(opts, :exclude))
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

  defp split_command(args) do
    case Enum.split_while(args, &(&1 != "--")) do
      {before, ["--" | command]} -> {before, command}
      {before, []} -> {before, nil}
    end
  end

  defp command(nil), do: {:error, Error.new(:usage, "usage: gitspace exec [target] -- <command>")}

  defp command([]), do: {:error, Error.new(:usage, "usage: gitspace exec [target] -- <command>")}

  defp command(parts), do: {:ok, Enum.join(parts, " "), parts}

  defp target([]), do: {:ok, "."}
  defp target([target]), do: {:ok, target}

  defp target(_rest) do
    {:error, Error.new(:usage, "usage: gitspace exec [target] -- <command>")}
  end

  defp jobs(nil), do: {:ok, 1}
  defp jobs(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp jobs(_value) do
    {:error, Error.new(:usage, "--jobs must be a positive integer")}
  end

  defp strict do
    [only: :keep, exclude: :keep, jobs: :integer, keep_going: :boolean, dry_run: :boolean] ++
      Helpers.global_strict()
  end
end

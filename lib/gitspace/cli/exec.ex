defmodule Gitspace.CLI.Exec do
  @moduledoc false

  alias Gitspace.{Error, Scripts, Targets}
  alias Gitspace.CLI.Helpers

  def run(global, args) do
    with :ok <- reject_json(global),
         {before, command} <- split_command(args),
         {:ok, opts, rest} <- Helpers.parse(before, strict()),
         {:ok, target} <- target(rest),
         {:ok, command} <- command(command),
         {:ok, config} <- Helpers.load_config(),
         :ok <- Helpers.start_index(config),
         {:ok, {workspace, member}} <- Targets.workspace_context(config, target) do
      members = selected_members(workspace, member, opts)

      if members == [] do
        {:error, Error.new(:not_found, "no selected members")}
      else
        execute(config, workspace, members, command, opts)
      end
    end
  end

  defp execute(config, workspace, members, command, opts) do
    if opts[:dry_run] do
      Enum.each(members, fn member ->
        IO.puts("#{member_name(member)}: #{command}")
      end)

      {:exit, 0}
    else
      {failed, _stopped} =
        Enum.reduce_while(members, {[], false}, fn member, {failed, _stopped} ->
          name = member_name(member)

          case run_member(config, workspace, member, name, command) do
            {:ok, 0} ->
              {:cont, {failed, false}}

            {:ok, status} ->
              failed = [{name, "exited with status #{status}"} | failed]

              if opts[:keep_going], do: {:cont, {failed, false}}, else: {:halt, {failed, true}}

            {:error, error} ->
              failed = [{name, error.message} | failed]

              if opts[:keep_going], do: {:cont, {failed, false}}, else: {:halt, {failed, true}}
          end
        end)

      failed = Enum.reverse(failed)

      Enum.each(failed, fn {name, reason} ->
        IO.puts(:stderr, "failed #{name}: #{reason}")
      end)

      {:exit, if(failed == [], do: 0, else: 1)}
    end
  end

  defp run_member(config, workspace, member, name, command) do
    with {:ok, env} <-
           Scripts.env(config, "#{workspace.name}:#{name}", %{"GITSPACE_COMMAND" => command}) do
      IO.puts("== #{name}")

      Scripts.run_command(command, [], cd: member.checkout.path, env: env)
    end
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

  defp name_set(nil), do: MapSet.new()

  defp name_set(value) when is_binary(value) do
    value
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> MapSet.new()
  end

  defp split_command(args) do
    case Enum.split_while(args, &(&1 != "--")) do
      {before, ["--" | command]} -> {before, command}
      {before, []} -> {before, nil}
    end
  end

  defp command(nil), do: {:error, Error.new(:usage, "usage: gitspace exec [target] -- <command>")}

  defp command([]), do: {:error, Error.new(:usage, "usage: gitspace exec [target] -- <command>")}

  defp command(parts), do: {:ok, Enum.join(parts, " ")}

  defp target([]), do: {:ok, "."}
  defp target([target]), do: {:ok, target}

  defp target(_rest) do
    {:error, Error.new(:usage, "usage: gitspace exec [target] -- <command>")}
  end

  defp strict do
    [only: :string, exclude: :string, keep_going: :boolean, dry_run: :boolean] ++
      Helpers.global_strict()
  end

  defp reject_json(%{json: true}) do
    {:error, Error.new(:usage, "--json is not supported for exec")}
  end

  defp reject_json(_global), do: :ok
end

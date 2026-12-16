defmodule Gitspace.TeardownJournal do
  @moduledoc """
  Persists the intended teardown of one workspace before destructive steps.

  The journal lives at `<data>/teardown/<workspace_id>.json`. Each entry keeps
  enough information to resume idempotently after a crash between worktree
  removal, membership cleanup and branch deletion.
  """

  alias Gitspace.{AtomicFile, Config, Error}

  @schema_version 1

  @spec path(Config.t(), String.t()) :: Path.t()
  def path(%Config{} = config, workspace_id) do
    Path.join([config.data_dir, "teardown", "#{workspace_id}.json"])
  end

  @spec load(Config.t(), String.t()) :: map() | nil
  def load(%Config{} = config, workspace_id) do
    with {:ok, body} <- File.read(path(config, workspace_id)),
         {:ok, %{"schema_version" => @schema_version, "workspace_id" => id} = data} <-
           Jason.decode(body),
         true <- id == workspace_id,
         targets when is_list(targets) <- Map.get(data, "targets"),
         true <- Enum.all?(targets, &is_map/1) do
      data
    else
      _ -> nil
    end
  end

  @spec save(Config.t(), map(), [map()]) :: :ok | {:error, Error.t()}
  def save(%Config{} = config, %{id: workspace_id, name: workspace_name}, targets)
      when is_binary(workspace_id) do
    data = %{
      "schema_version" => @schema_version,
      "workspace_id" => workspace_id,
      "workspace_name" => workspace_name,
      "targets" => Enum.map(targets, &encode_target/1)
    }

    target = path(config, workspace_id)

    case AtomicFile.write(target, Jason.encode!(data, pretty: true) <> "\n") do
      :ok ->
        :ok

      {:error, reason} ->
        {:error,
         Error.new(:error, "cannot write teardown journal #{target}",
           hint: :file.format_error(reason) |> to_string()
         )}
    end
  rescue
    error ->
      {:error,
       Error.new(:error, "cannot write teardown journal #{path(config, workspace_id)}",
         hint: Exception.message(error)
       )}
  end

  @spec clear(Config.t(), String.t()) :: :ok
  def clear(%Config{} = config, workspace_id) do
    _ = File.rm(path(config, workspace_id))
    :ok
  end

  @spec decode_target(map()) :: map() | nil
  def decode_target(%{
        "member_id" => member_id,
        "checkout_id" => checkout_id,
        "name" => name,
        "repo" => repo,
        "repo_id" => repo_id,
        "bare_path" => bare_path,
        "path" => path,
        "ownership" => ownership,
        "branch" => branch,
        "branch_action" => branch_action
      }) do
    %{
      member_id: member_id,
      checkout_id: checkout_id,
      name: name,
      repo: repo,
      repo_id: repo_id,
      bare_path: bare_path,
      path: path,
      ownership: ownership,
      branch: branch,
      branch_action: branch_action
    }
  end

  def decode_target(_), do: nil

  defp encode_target(target) do
    %{
      "member_id" => target.member.id,
      "checkout_id" => target.checkout.id,
      "name" => target.name,
      "repo" => target.repo.slug,
      "repo_id" => target.repo.id,
      "bare_path" => target.repo.bare_path,
      "path" => target.path,
      "ownership" => target.ownership,
      "branch" => target.branch,
      "branch_action" => Atom.to_string(target.branch_action)
    }
  end
end

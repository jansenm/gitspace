defmodule Gitspace.PerformanceTest do
  use Gitspace.IndexCase, async: false

  @moduletag :slow

  alias Gitspace.{Checkouts, CLI, Config, Inventory, Repos}

  test "large checkout inventory stays within generous latency budgets", %{config: config} do
    :ok = Config.save(config)
    previous = System.get_env("GITSPACE_CONFIG")
    System.put_env("GITSPACE_CONFIG", config.path)

    on_exit(fn ->
      if previous do
        System.put_env("GITSPACE_CONFIG", previous)
      else
        System.delete_env("GITSPACE_CONFIG")
      end
    end)

    {:ok, repo} = Repos.init_local(config, "bulk")
    now = DateTime.utc_now()

    for index <- 1..100 do
      path = Path.join([config.projects_root, "bulk", "topic-#{index}", "bulk"])

      {:ok, _} =
        Checkouts.ensure_missing(repo, path, %{
          state: "ok",
          last_status_at: now,
          last_seen_at: now,
          dirty: rem(index, 2),
          ahead: 0,
          behind: 0,
          untracked: 0,
          unpushed: 0,
          branch_commits: 0
        })
    end

    {ls_us, rows} = :timer.tc(fn -> Inventory.ls(config) end)
    assert length(rows) == 100
    assert ls_us < 5_000_000

    {inbox_us, inbox} = :timer.tc(fn -> Inventory.inbox(config) end)
    assert inbox.counts.checkouts == 100
    assert inbox_us < 5_000_000

    {cli_us, {code, output}} =
      :timer.tc(fn ->
        ExUnit.CaptureIO.with_io(fn -> CLI.run(["ls", "--json"]) end)
      end)

    assert code == 0
    assert length(Jason.decode!(output)["data"]["checkouts"]) == 100
    assert cli_us < 10_000_000
  end
end

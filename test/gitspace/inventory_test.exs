defmodule Gitspace.InventoryTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Checkouts, Create, Fixtures, Inventory, Repos}

  defp orphan_checkout!(config, repo, state) do
    path = Path.join([config.projects_root, "loose", repo.slug])
    File.mkdir_p!(path)

    {:ok, checkout} =
      Checkouts.ensure_missing(repo, path, %{
        state: state,
        last_status_at: DateTime.utc_now()
      })

    checkout
  end

  test "inbox reports the initial refresh limit and pending unknown checkouts", %{
    config: config
  } do
    config = %{config | initial_refresh_limit: 2}
    source = Fixtures.source_repo!()
    {:ok, repo} = Repos.add(config, Fixtures.repo_url(source), name: "demo")

    for index <- 1..4 do
      path = Path.join([config.projects_root, "loose", "demo-#{index}"])
      File.mkdir_p!(path)

      {:ok, _} =
        Checkouts.ensure_missing(repo, path, %{state: "ok", last_status_at: nil})
    end

    inbox = Inventory.inbox(config)

    assert inbox.refresh.mode == "limited"
    assert inbox.refresh.limit == 2
    assert inbox.refresh.unknown == 4
    assert inbox.refresh.refreshed == 2
    assert inbox.refresh.pending == 2

    all = Inventory.inbox(config, refresh: true)
    assert all.refresh.mode == "all"
    assert all.refresh.pending == 0
    assert all.refresh.refreshed == 4
  end

  test "inbox lists a clean orphan checkout under working", %{config: config} do
    source = Fixtures.source_repo!()
    {:ok, repo} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    checkout = orphan_checkout!(config, repo, "ok")

    inbox = Inventory.inbox(config)

    assert inbox.counts.checkouts == 1
    assert inbox.needs == []
    assert Enum.any?(inbox.working, &(&1.kind == :checkout and &1.id == checkout.id))
  end

  test "inbox puts a risky orphan checkout under needs", %{config: config} do
    source = Fixtures.source_repo!()
    {:ok, repo} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    checkout = orphan_checkout!(config, repo, "missing")

    inbox = Inventory.inbox(config)

    assert [%{kind: :checkout, id: id, risk: %{at_risk: true}}] = inbox.needs
    assert id == checkout.id
    assert inbox.working == []
  end

  test "inbox warns when a workspace directory is missing", %{config: config} do
    source = Fixtures.source_repo!()
    {:ok, _repo} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    assert {:ok, workspace} = Create.co(config, "demo", "main")

    File.rm_rf!(workspace.path)

    inbox = Inventory.inbox(config)

    assert Enum.any?(inbox.needs, fn row ->
             row.kind == :workspace and "workspace directory missing" in row.reasons
           end)
  end
end

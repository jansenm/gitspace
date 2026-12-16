defmodule Gitspace.Git.HistoryTest do
  use ExUnit.Case, async: true

  alias Gitspace.Fixtures
  alias Gitspace.Git
  alias Gitspace.Git.{History, Refs}

  setup do
    source = Fixtures.source_repo!()
    bare = Fixtures.mirror!(source)
    %{source: source, bare: bare}
  end

  test "outgoing commits are ahead of the upstream", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")
    Fixtures.write(path, "local.txt", "local\n")
    Fixtures.commit!(path, "local work")

    assert {:ok, history} = History.read(path)

    assert history.upstream == "origin/main"
    assert history.outgoing.total == 1
    assert [%{subject: "local work"}] = history.outgoing.commits
    refute history.outgoing.truncated
    assert history.incoming.total == 0
  end

  test "branch commits stay visible after a push", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "feature")
    Git.run!(["config", "branch.feature.gitspace-base", "origin/main"], cd: path)

    Fixtures.write(path, "work.txt", "work\n")
    Fixtures.commit!(path, "feature work")

    # Simulate a push: the upstream now points at the branch head.
    Git.run!(["update-ref", "refs/remotes/origin/feature", "HEAD"], cd: path)
    Git.run!(["config", "branch.feature.remote", "origin"], cd: path)
    Git.run!(["config", "branch.feature.merge", "refs/heads/feature"], cd: path)

    assert {:ok, history} = History.read(path, directions: [:branch_commits, :outgoing])

    assert history.upstream == "origin/feature"
    assert history.outgoing.total == 0
    assert history.branch_commits.base == "origin/main"
    assert history.branch_commits.total == 1
    assert [%{subject: "feature work"}] = history.branch_commits.commits
  end

  test "incoming commits are behind the upstream", %{source: source, bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")

    Fixtures.write(source, "upstream.txt", "upstream\n")
    Fixtures.commit!(source, "upstream work")
    Git.Mirror.fetch!(bare)

    assert {:ok, history} = History.read(path)

    assert history.incoming.total == 1
    assert [%{subject: "upstream work"}] = history.incoming.commits
    assert history.outgoing.total == 0
  end

  test "a limit truncates the list but keeps the total", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")

    for i <- 1..3 do
      Fixtures.write(path, "file#{i}.txt", "#{i}\n")
      Fixtures.commit!(path, "commit #{i}")
    end

    assert {:ok, history} = History.read(path, limit: 2)

    assert history.outgoing.total == 3
    assert length(history.outgoing.commits) == 2
    assert history.outgoing.truncated
  end

  test "a nil limit shows everything", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")

    for i <- 1..3 do
      Fixtures.write(path, "file#{i}.txt", "#{i}\n")
      Fixtures.commit!(path, "commit #{i}")
    end

    assert {:ok, history} = History.read(path, limit: nil)

    assert length(history.outgoing.commits) == 3
    refute history.outgoing.truncated
  end

  test "directions can be switched off", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "main")

    assert {:ok, history} = History.read(path, directions: [:outgoing])

    assert history.outgoing.enabled
    refute history.incoming.enabled
  end

  test "a derived branch compares incoming with its recorded base", %{source: source, bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "feature")
    Git.run!(["config", "branch.feature.remote", "origin"], cd: path)
    Git.run!(["config", "branch.feature.merge", "refs/heads/feature"], cd: path)
    Git.run!(["config", "branch.feature.gitspace-base", "origin/main"], cd: path)

    Fixtures.write(source, "upstream.txt", "upstream\n")
    Fixtures.commit!(source, "upstream work")
    Git.Mirror.fetch!(bare)

    assert {:ok, history} = History.read(path)

    assert history.incoming.base == "origin/main"
    assert [%{subject: "upstream work"}] = history.incoming.commits
  end

  test "branch_count counts commits since the base and accepts a pre-read status", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "feature")
    Git.run!(["config", "branch.feature.gitspace-base", "origin/main"], cd: path)

    Fixtures.write(path, "work.txt", "work\n")
    Fixtures.commit!(path, "feature work")

    assert History.branch_count(path, "main") == 1
    assert History.branch_count(path, "main", Git.Status.read!(path)) == 1

    Git.run!(["checkout", "--detach"], cd: path)
    assert History.branch_count(path, "main") == nil
  end

  test "a branch without upstream falls back to origin/<default> for incoming", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main")
    Git.run!(["checkout", "-B", "topic"], cd: path)

    assert {:ok, history} = History.read(path, default_branch: "main")

    assert history.upstream == nil
    assert history.branch_commits.base == "origin/main"
    assert history.incoming.base == "origin/main"
  end

  test "a branch tracking a non-default remote branch counts from its upstream", %{
    bare: bare
  } do
    path = Fixtures.worktree!(bare, "origin/main", detach: false, branch: "release")
    main_sha = Git.run!(["rev-parse", "origin/main"], cd: path) |> String.trim()
    Git.run!(["update-ref", "refs/remotes/origin/release/2.4", main_sha], cd: path)
    Git.run!(["config", "branch.release.remote", "origin"], cd: path)
    Git.run!(["config", "branch.release.merge", "refs/heads/release/2.4"], cd: path)

    Fixtures.write(path, "release.txt", "release\n")
    Fixtures.commit!(path, "release work")

    assert {:ok, history} =
             History.read(path, default_branch: "main", directions: [:branch_commits])

    assert history.upstream == "origin/release/2.4"
    assert history.branch_commits.base == "origin/release/2.4"
    assert history.branch_commits.total == 1
    assert History.branch_count(path, "main") == 1
  end

  test "branch_count validates the candidate base through rev-list itself", %{bare: bare} do
    path = Fixtures.worktree!(bare, "origin/main")
    Git.run!(["checkout", "-b", "feature"], cd: path)
    Git.run!(["config", "branch.feature.gitspace-base", "origin/missing"], cd: path)

    Fixtures.write(path, "feature.txt", "feature\n")
    Fixtures.commit!(path, "feature work")

    status = Git.Status.read!(path)
    assert History.branch_count(path, "main", status) == nil
    assert Refs.recorded_base_name(path, status) == "origin/missing"
  end

  test "a stale recorded base is not comparable and does not fall back to upstream", %{
    bare: bare
  } do
    path = Fixtures.worktree!(bare, "origin/main")
    Git.run!(["checkout", "-b", "feature"], cd: path)
    Git.run!(["config", "branch.feature.remote", "origin"], cd: path)
    Git.run!(["config", "branch.feature.merge", "refs/heads/feature"], cd: path)
    Git.run!(["config", "branch.feature.gitspace-base", "origin/gone"], cd: path)

    assert {:ok, history} = History.read(path)
    assert history.incoming.base == nil
    assert history.incoming.total == 0
    assert history.branch_commits.base == nil
    assert History.branch_count(path) == nil
  end
end

defmodule Gitspace.Git.MirrorTest do
  use ExUnit.Case, async: true

  alias Gitspace.{Fixtures, Git}

  test "creates a bare mirror with origin-tracking refs" do
    source = Fixtures.source_repo!(branches: ["feature/x"])
    bare = Fixtures.mirror!(source)

    assert Git.run!(["rev-parse", "--is-bare-repository"], cd: bare) |> String.trim() == "true"

    refs = Git.run!(["for-each-ref", "--format=%(refname)"], cd: bare)

    assert refs =~ "refs/remotes/origin/main"
    assert refs =~ "refs/remotes/origin/feature/x"
    refute refs =~ "refs/heads/main"
  end

  test "detects the default branch" do
    source = Fixtures.source_repo!()
    bare = Fixtures.mirror!(source)

    assert Gitspace.Git.Mirror.default_branch(bare) == "main"
  end

  test "fetch prunes deleted remote branches by default" do
    source = Fixtures.source_repo!(branches: ["old"])
    bare = Fixtures.mirror!(source)
    assert ref_exists?(bare, "refs/remotes/origin/old")

    Git.run!(["branch", "-D", "old"], cd: source)
    Gitspace.Git.Mirror.fetch!(bare)

    refute ref_exists?(bare, "refs/remotes/origin/old")
  end

  test "fetch prune: false keeps a deleted remote branch" do
    source = Fixtures.source_repo!(branches: ["old"])
    bare = Fixtures.mirror!(source)

    Git.run!(["branch", "-D", "old"], cd: source)
    Gitspace.Git.Mirror.fetch!(bare, prune: false)
    assert ref_exists?(bare, "refs/remotes/origin/old")

    Gitspace.Git.Mirror.fetch!(bare, prune: true)
    refute ref_exists?(bare, "refs/remotes/origin/old")
  end

  test "fetch tags: true fetches a tag that is not on a fetched branch" do
    source = Fixtures.source_repo!()
    Git.run!(["checkout", "-b", "tagged"], cd: source)
    Fixtures.write(source, "tagged.txt", "tagged\n")
    Fixtures.commit!(source, "tagged")
    Git.run!(["tag", "orphan-tag"], cd: source)
    Git.run!(["checkout", "main"], cd: source)
    Git.run!(["branch", "-D", "tagged"], cd: source)

    bare = Fixtures.mirror!(source)
    refute ref_exists?(bare, "refs/tags/orphan-tag")

    Gitspace.Git.Mirror.fetch!(bare, tags: true)
    assert ref_exists?(bare, "refs/tags/orphan-tag")
  end

  test "fetch updates origin/main without touching a local branch" do
    source = Fixtures.source_repo!()
    bare = Fixtures.mirror!(source)

    before = Git.run!(["rev-parse", "origin/main"], cd: bare) |> String.trim()

    Fixtures.write(source, "new.txt", "new\n")
    Fixtures.commit!(source, "second")
    Gitspace.Git.Mirror.fetch!(bare)

    after_fetch = Git.run!(["rev-parse", "origin/main"], cd: bare) |> String.trim()
    source_head = Git.run!(["rev-parse", "main"], cd: source) |> String.trim()

    assert after_fetch == source_head
    refute after_fetch == before
  end

  defp ref_exists?(bare, ref) do
    case Git.run(["rev-parse", "--verify", "--quiet", ref], cd: bare) do
      {:ok, %{stdout: out}} -> String.trim(out) != ""
      _ -> false
    end
  end
end

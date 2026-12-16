defmodule Gitspace.TargetsHelpersTest do
  use ExUnit.Case, async: true

  alias Gitspace.Targets
  alias Gitspace.Index.Repository

  test "repository helpers use loaded association or repository_id lookup" do
    repo = %Repository{slug: "api"}
    checkout = %{path: "/tmp/work/demo/dev/api", repository: repo}

    assert Targets.repository(checkout) == repo
    assert Targets.repo_alias(checkout) == "api"

    missing = %{path: "/tmp/work/demo/dev/local", repository: nil}
    assert Targets.repo_alias(missing) == "local"
  end

  test "member names use explicit name, repo slug or path basename" do
    repo = %Repository{slug: "api"}
    checkout = %{path: "/tmp/work/demo/dev/api", repository: repo}

    assert Targets.member_name(%{name: "custom", checkout: checkout}) == "custom"
    assert Targets.member_name(%{name: nil, checkout: checkout}) == "api"

    assert Targets.member_name(%{name: nil, checkout: %{path: "/tmp/api", repository: nil}}) ==
             "api"

    assert Targets.member_names(%{name: "custom", checkout: checkout}) == ["custom", "api"]
    assert Targets.handle(%{name: "demo@dev"}, %{name: nil, checkout: checkout}) == "demo@dev:api"
  end
end

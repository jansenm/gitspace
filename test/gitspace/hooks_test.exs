defmodule Gitspace.HooksTest do
  use Gitspace.IndexCase, async: false

  alias Gitspace.{Config, Create, Fixtures, Hooks, Projects, Repos, Trust}
  alias Gitspace.CLI.HooksCommand

  setup %{config: config} do
    :ok = Config.save(config)
    previous = System.get_env("GITSPACE_CONFIG")
    System.put_env("GITSPACE_CONFIG", config.path)
    System.delete_env("GITSPACE_DATA")
    System.delete_env("GITSPACE_PROJECTS_ROOT")

    on_exit(fn ->
      if previous do
        System.put_env("GITSPACE_CONFIG", previous)
      else
        System.delete_env("GITSPACE_CONFIG")
      end

      System.delete_env("GITSPACE_DATA")
      System.delete_env("GITSPACE_PROJECTS_ROOT")
    end)

    source = Fixtures.source_repo!()
    hook_dir = Path.join(source, ".gitspace/hooks")
    File.mkdir_p!(hook_dir)

    File.write!(
      Path.join(hook_dir, "setup"),
      """
      #!/bin/sh
      echo "repo=$GITSPACE_REPO base=$GITSPACE_BASE id=$GITSPACE_ID" > "$GITSPACE_WORKSPACE_PATH/hook.out"
      """
    )

    File.chmod!(Path.join(hook_dir, "setup"), 0o755)

    File.write!(
      Path.join(hook_dir, "destroy"),
      """
      #!/bin/sh
      echo "destroyed repo=$GITSPACE_REPO id=$GITSPACE_ID" > "$GITSPACE_WORKSPACE_PATH/destroy.out"
      """
    )

    File.chmod!(Path.join(hook_dir, "destroy"), 0o755)
    Fixtures.commit!(source, "add hooks")

    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    {:ok, _} = Projects.create(config, "demo", repo: ["demo"])

    assert {:ok, dev_result} = Create.co(config, "demo", "main", topic: "dev")

    {:ok, config: config, dev_result: dev_result}
  end

  test "discovers a hook but does not run it for an untrusted feature ref", %{
    config: config,
    dev_result: dev_result
  } do
    assert dev_result.setup.status == :skipped
    assert dev_result.setup.reason =~ "refs not trusted"
    refute File.exists?(Path.join(dev_result.path, "hook.out"))

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    setup = Enum.find(hooks, &(&1.kind == :setup))
    refute setup.trusted
    assert is_binary(setup.hash)
  end

  test "allow trusts the hash and explicit setup runs", %{
    config: config,
    dev_result: dev_result
  } do
    assert {:ok, allowed} = Hooks.allow(config, "demo@dev")
    assert Enum.any?(allowed, &(&1.repo == "demo"))

    assert {:ok, summary} = Hooks.run(config, "demo@dev", :setup, mode: :explicit)
    assert summary.status == :ok
    assert [ran] = summary.ran
    assert ran.repo == "demo"

    body = File.read!(Path.join(dev_result.path, "hook.out"))
    assert body =~ "repo=demo"
    assert body =~ "base=main"
    assert body =~ "id="
  end

  test "approval prompt lists hook kinds, paths and hashes with change warnings", %{
    config: config,
    dev_result: dev_result
  } do
    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    question = HooksCommand.approval_question(hooks, Trust.entries(config))

    assert question =~ "workspace secrets"
    assert question =~ "setup"
    assert question =~ "destroy"

    for hook <- hooks do
      assert question =~ hook.path
      assert question =~ hook.hash
      assert question =~ "untrusted"
    end

    assert {:ok, _} = Hooks.allow(config, "demo@dev")
    [member] = dev_result.members
    hook = Path.join(member.path, ".gitspace/hooks/setup")
    File.write!(hook, "#!/bin/sh\nexit 0\n")
    File.chmod!(hook, 0o755)

    assert {:ok, %{hooks: changed}} = Hooks.discover(config, "demo@dev")
    question = HooksCommand.approval_question(changed, Trust.entries(config))
    old_hash = hooks |> Enum.find(&(&1.kind == :setup)) |> Map.fetch!(:hash)
    assert question =~ "changed from #{String.slice(old_hash, 0, 12)}"
  end

  test "changed hook content revokes trust", %{config: config, dev_result: dev_result} do
    assert {:ok, _} = Hooks.allow(config, "demo@dev")
    [member] = dev_result.members
    hook = Path.join(member.path, ".gitspace/hooks/setup")
    File.write!(hook, "#!/bin/sh\nexit 0\n")
    File.chmod!(hook, 0o755)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    setup = Enum.find(hooks, &(&1.kind == :setup))
    refute setup.trusted

    assert {:error, error} = Hooks.run(config, "demo@dev", :setup, mode: :explicit)
    assert error.code == :refused
    assert error.message =~ "not trusted"
  end

  test "symlinked hook files or supporting symlinks are not trusted", %{
    config: config,
    dev_result: dev_result
  } do
    [member] = dev_result.members
    dir = Path.join(member.path, ".gitspace/hooks")
    hook = Path.join(dir, "setup")
    outside = Path.join(Fixtures.tmp_dir!("external-hook"), "setup")
    File.write!(outside, "#!/bin/sh\nexit 0\n")
    File.chmod!(outside, 0o755)

    File.rm!(hook)
    File.ln_s!(outside, hook)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    refute Enum.any?(hooks, &(&1.kind == :setup))

    File.rm!(hook)
    File.write!(hook, "#!/bin/sh\nexit 0\n")
    File.chmod!(hook, 0o755)
    File.ln_s!(outside, Path.join(dir, "support"))

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    setup = Enum.find(hooks, &(&1.kind == :setup))
    assert setup.hash == nil
    refute setup.trusted

    assert {:error, error} = Hooks.allow(config, "demo@dev")
    assert error.code == :refused
    assert error.message =~ "symlink"
  end

  test "unchanged? detects hook changes after discovery", %{config: config} do
    assert {:ok, _} = Hooks.allow(config, "demo@dev")
    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    setup = Enum.find(hooks, &(&1.kind == :setup))
    assert Hooks.unchanged?(setup)

    File.write!(setup.path, "#!/bin/sh\nexit 0\n")
    File.chmod!(setup.path, 0o755)
    refute Hooks.unchanged?(setup)
  end

  test "a trusted hook replaced by a symlink is not trusted or run", %{
    config: config,
    dev_result: dev_result
  } do
    assert {:ok, _} = Hooks.allow(config, "demo@dev")
    [member] = dev_result.members
    hook = Path.join(member.path, ".gitspace/hooks/setup")
    outside = Path.join(Fixtures.tmp_dir!("hook-swap"), "evil")
    File.write!(outside, "#!/bin/sh\nexit 0\n")
    File.chmod!(outside, 0o755)
    File.rm!(hook)
    File.ln_s!(outside, hook)

    assert {:ok, %{hooks: hooks}} = Hooks.discover(config, "demo@dev")
    refute Enum.any?(hooks, &(&1.kind == :setup))

    assert {:ok, %{status: :none, ran: []}} =
             Hooks.run(config, "demo@dev", :setup, mode: :explicit)
  end

  test "a trusted hook runs automatically on a trusted ref", %{config: config} do
    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    assert {:ok, result} =
             Create.co(config, "demo", "main",
               topic: "trusted",
               branch: "release/test"
             )

    assert result.setup.status == :ok
    assert [ran] = result.setup.ran
    assert ran.repo == "demo"
    assert File.exists?(Path.join(result.path, "hook.out"))
  end

  test "manual policy blocks a trusted hook unless --setup is used", %{config: config} do
    config = %{config | hooks_auto: "manual"}
    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    assert {:ok, skipped} =
             Create.co(config, "demo", "main",
               topic: "manual",
               branch: "release/manual"
             )

    assert skipped.setup.status == :skipped
    assert skipped.setup.reason == "hooks.setup is manual"

    assert {:ok, forced} =
             Create.co(config, "demo", "main",
               topic: "forced",
               branch: "release/forced",
               setup: true
             )

    assert forced.setup.status == :ok
    assert File.exists?(Path.join(forced.path, "hook.out"))
  end

  test "workspace rm runs a trusted destroy hook when the policy allows", %{
    config: config,
    dev_result: dev_result
  } do
    config = %{config | hooks_destroy: "always"}
    :ok = Config.save(config)
    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    {output, 0} = cli(["workspace", "rm", "demo@dev", "--yes", "--json"])
    assert Jason.decode!(output)["ok"]

    assert File.exists?(Path.join(dev_result.path, "destroy.out"))
  end

  test "destroy hook runs with workspace context", %{config: config, dev_result: dev_result} do
    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    assert {:ok, summary} = Hooks.run(config, "demo@dev", :destroy, mode: :explicit)
    assert summary.status == :ok
    assert [ran] = summary.ran
    assert ran.repo == "demo"

    body = File.read!(Path.join(dev_result.path, "destroy.out"))
    assert body =~ "destroyed repo=demo"
    assert body =~ "id="
  end

  test "CLI lists, allows and runs hooks", %{dev_result: dev_result} do
    [member] = dev_result.members
    setup_path = Path.join(member.path, ".gitspace/hooks/setup")

    {output, 0} = cli(["hooks", "ls", "demo@dev", "--json"])
    data = Jason.decode!(output)["data"]
    assert data["workspace"] == "demo@dev"
    refute Map.has_key?(data, "verbose")
    refute Map.has_key?(data, "verbose_level")
    hooks = data["hooks"]
    setup = Enum.find(hooks, &(&1["kind"] == "setup"))
    assert setup["repo"] == "demo"
    assert setup["origin"] == "local"
    assert setup["path"] == setup_path
    assert setup["checkout"] == member.path
    assert setup["source_checkout"] == member.path
    assert setup["dir"] == ".gitspace/hooks"
    assert String.length(setup["hash"]) == 64
    refute setup["trusted"]
    assert setup["executable"]
    refute setup["policy"]
    assert setup["policy_reason"] =~ "refs not trusted"

    {default, 0} = cli(["hooks", "ls", "demo@dev"])
    assert default =~ "MEMBER"
    assert default =~ "KIND"
    assert default =~ "ORIGIN"
    assert default =~ "TRUST"
    assert default =~ "POLICY"
    assert default =~ ~r/demo\s+setup\s+local\s+untrusted\s+blocked/
    refute default =~ setup_path
    refute default =~ setup["hash"]

    {verbose, 0} = cli(["hooks", "ls", "demo@dev", "-v"])
    assert verbose =~ "demo setup"
    assert verbose =~ "path:"
    assert verbose =~ setup_path
    assert verbose =~ "trust:"
    assert verbose =~ "policy:"
    assert verbose =~ "blocked (refs not trusted"
    refute verbose =~ "origin:"
    refute verbose =~ "identity:"
    refute verbose =~ "source checkout:"
    refute verbose =~ "hash:"

    {complete, 0} = cli(["hooks", "ls", "demo@dev", "-vv"])
    assert complete =~ "identity:"
    assert complete =~ ~r/origin:\s+local/
    assert complete =~ "source checkout:"
    assert complete =~ "dir:"
    assert complete =~ "hash:"
    assert complete =~ setup["hash"]
    assert complete =~ "trusted:"
    assert complete =~ "executable:"
    assert complete =~ "policy reason:"

    {output, 0} = cli(["hooks", "allow", "demo@dev", "--yes", "--json"])
    assert [_ | _] = Jason.decode!(output)["data"]["hooks"]

    {output, 0} = cli(["workspace", "setup", "demo@dev", "--json"])
    assert Jason.decode!(output)["data"]["status"] == "ok"

    {output, 0} = cli(["hooks", "revoke", "demo@dev", "--json"])
    assert [_ | _] = Jason.decode!(output)["data"]["hooks"]
  end

  test "workspace setup --json keeps stdout a single document with hook logs on stderr", %{
    config: config
  } do
    assert {:ok, _} = Hooks.allow(config, "demo@dev")
    parent = self()

    stderr =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        stdout =
          ExUnit.CaptureIO.capture_io(fn ->
            send(parent, {:code, Gitspace.CLI.run(["workspace", "setup", "demo@dev", "--json"])})
          end)

        send(parent, {:stdout, stdout})
      end)

    assert_receive {:code, 0}
    assert_receive {:stdout, stdout}
    decoded = Jason.decode!(stdout)
    assert decoded["ok"] == true
    assert stderr =~ "running setup hook"
  end

  test "env.inherit_process false withholds process variables from hooks", %{config: config} do
    System.put_env("GITSPACE_TEST_HOOK_SECRET", "hook-secret")
    on_exit(fn -> System.delete_env("GITSPACE_TEST_HOOK_SECRET") end)

    assert {:ok, _} = Hooks.allow(config, "demo@dev")
    out = Path.join(config.data_dir, "hook-env.out")

    assert {:ok, %{workspace: workspace}} = Gitspace.Hooks.discover(config, "demo@dev")

    hook =
      workspace.members
      |> Enum.find_value(fn member ->
        path = Path.join(member.checkout.path, ".gitspace/hooks/setup")
        if File.exists?(path), do: path
      end)

    File.write!(hook, "#!/bin/sh\nprintf '%s' \"$GITSPACE_TEST_HOOK_SECRET\" > '#{out}'\n")
    File.chmod!(hook, 0o755)
    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    assert {:ok, _} = Hooks.run(config, "demo@dev", :setup, mode: :explicit)
    assert File.read!(out) == "hook-secret"

    File.rm!(out)
    updated = %{config | env_inherit_process: false}
    :ok = Config.save(updated)
    assert {:ok, _} = Hooks.run(updated, "demo@dev", :setup, mode: :explicit)
    assert File.read!(out) == ""
  end

  test "base ref policy trusts a feature branch created from a trusted base", %{config: config} do
    config = %{config | hooks_ref: "base"}
    assert {:ok, _} = Hooks.allow(config, "demo@dev")

    assert {:ok, result} = Create.co(config, "demo", "main", topic: "base-trusted")

    assert result.setup.status == :ok
    assert File.exists?(Path.join(result.path, "hook.out"))
  end

  defp cli(args) do
    {code, output} = ExUnit.CaptureIO.with_io(fn -> Gitspace.CLI.run(args) end)
    {output, code}
  end
end

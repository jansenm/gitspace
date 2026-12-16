defmodule Gitspace.ProcessConcurrencyTest do
  use Gitspace.IndexCase, async: false
  @moduletag :integration

  alias Gitspace.{Config, Create, Fixtures, Lock, Marker, Projects, Repos, Workspaces}

  setup %{config: config} do
    :ok = Config.save(config)
    source = Fixtures.source_repo!()
    {:ok, _} = Repos.add(config, Fixtures.repo_url(source), name: "demo")
    {:ok, _} = Projects.create(config, "demo", repo: ["demo"])
    {:ok, config: config}
  end

  test "concurrent OS processes serialize co and label mutations", %{config: config} do
    co_results =
      ["one", "two"]
      |> Enum.map(fn _ ->
        Task.async(fn ->
          run_cli_process(["co", "demo@main", "--topic", "race", "--json"], config)
        end)
      end)
      |> Enum.map(&Task.await(&1, 120_000))

    for {output, status, code} <- co_results do
      assert status == 0, output
      assert code == 0, output
      assert output |> json_line() |> Map.fetch!("ok")
    end

    assert {:ok, workspace} = Workspaces.get(config, "demo@race")
    assert length(workspace.members) == 1

    label_results =
      ["one", "two"]
      |> Enum.map(fn label ->
        Task.async(fn ->
          run_cli_process(["workspace", "label", "add", "demo@race", label, "--json"], config)
        end)
      end)
      |> Enum.map(&Task.await(&1, 120_000))

    for {output, status, code} <- label_results do
      assert status == 0, output
      assert code == 0, output
    end

    assert {:ok, workspace} = Workspaces.get(config, "demo@race")
    assert Enum.sort(Enum.map(workspace.labels, & &1.label)) == ["one", "two"]

    marker = Marker.read!(Path.dirname(workspace.marker_path))
    assert Enum.sort(marker["labels"]) == ["one", "two"]
  end

  test "a lock held by another OS process makes mutations time out with exit 5", %{
    config: config
  } do
    lock_path = Path.join(config.data_dir, ".gitspace.lock")

    holder =
      Task.async(fn ->
        script = """
        Application.ensure_all_started(:gitspace)
        {:ok, lock} = Gitspace.Lock.acquire(System.fetch_env!("LOCK_PATH"), timeout: 1000)
        IO.puts("LOCKED")
        Process.sleep(1200)
        Gitspace.Lock.release(lock)
        IO.puts("RELEASED")
        """

        System.cmd("elixir", code_paths() ++ ["-e", script],
          env: [{"LOCK_PATH", lock_path}],
          stderr_to_stdout: true
        )
      end)

    wait_for(fn -> Lock.held?(lock_path) end)

    {output, status, code} =
      run_cli_process(["project", "new", "blocked", "--json"], config, [
        {"GITSPACE_LOCK_TIMEOUT", "200"}
      ])

    assert status == 0, output
    assert code == 5, output
    error = output |> json_line() |> Map.fetch!("error")
    assert error["code"] == "refused"
    assert error["message"] =~ "another gitspace process"
    assert {:error, _} = Projects.get(config, "blocked")

    {holder_output, holder_status} = Task.await(holder, 120_000)
    assert holder_status == 0, holder_output
    refute Lock.held?(lock_path)
  end

  test "reindex and read-only ls run concurrently across OS processes", %{config: config} do
    assert {:ok, _} = Create.co(config, "demo", "main", topic: "reindex")

    results =
      [
        run_cli_process(["doctor", "reindex", "--json"], config),
        run_cli_process(["ls", "--json"], config)
      ]
      |> Enum.map(&Task.async(fn -> &1 end))
      |> Enum.map(&Task.await(&1, 120_000))

    for {output, status, code} <- results do
      assert status == 0, output
      assert code == 0, output
      assert output |> json_line() |> Map.fetch!("ok")
    end
  end

  test "completion cache writes and mutation stamps survive concurrent OS processes", %{
    config: config
  } do
    tasks =
      [
        run_cli_process(["__complete", "1", "co", ""], config),
        run_cli_process(["__complete", "1", "co", ""], config),
        run_cli_process(["project", "new", "another", "--repo", "demo", "--json"], config)
      ]
      |> Enum.map(&Task.async(fn -> &1 end))
      |> Enum.map(&Task.await(&1, 120_000))

    for {output, status, code} <- Enum.take(tasks, 2) do
      assert status == 0, output
      assert code == 0, output
    end

    {mutation_output, mutation_status, mutation_code} = List.last(tasks)
    assert mutation_status == 0, mutation_output
    assert mutation_code == 0, mutation_output

    payload =
      config.path
      |> Kernel.<>(".complete.json")
      |> File.read!()
      |> Jason.decode!()

    assert payload["version"] == 3
    assert File.exists?(config.path <> ".stamp")

    {output, status, code} = run_cli_process(["__complete", "1", "co", ""], config)
    assert status == 0, output
    assert code == 0, output
    assert String.split(output, "\n") |> Enum.any?(&(&1 == "another"))
  end

  defp run_cli_process(args, config, extra_env \\ []) do
    script = """
    Application.ensure_all_started(:gitspace)
    code = Gitspace.CLI.run(#{inspect(args)})
    IO.puts("__GITSPACE_EXIT__\#{code}")
    """

    env =
      [
        {"GITSPACE_CONFIG", config.path},
        {"GITSPACE_NO_PROMPT", "1"}
      ] ++ extra_env

    {output, status} =
      System.cmd("elixir", code_paths() ++ ["-e", script],
        env: env,
        stderr_to_stdout: true
      )

    code =
      case Regex.run(~r/__GITSPACE_EXIT__(\d+)/, output) do
        [_, value] -> String.to_integer(value)
        _ -> nil
      end

    {output, status, code}
  end

  defp code_paths do
    :code.get_path()
    |> Enum.map(&List.to_string/1)
    |> Enum.flat_map(fn path -> ["-pa", path] end)
  end

  defp json_line(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.find(&String.starts_with?(&1, "{"))
    |> Jason.decode!()
  end

  defp wait_for(fun, attempts \\ 100)

  defp wait_for(fun, attempts) do
    cond do
      fun.() ->
        :ok

      attempts <= 0 ->
        flunk("condition was not reached")

      true ->
        Process.sleep(50)
        wait_for(fun, attempts - 1)
    end
  end
end

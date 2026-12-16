defmodule Gitspace.IndexConcurrencyTest do
  use ExUnit.Case, async: false
  @moduletag :integration

  alias Gitspace.Fixtures

  test "concurrent processes migrate a fresh index without busy errors" do
    root = Fixtures.tmp_dir!("index-concurrent")
    data = Path.join(root, "data")
    work = Path.join(root, "work")
    File.mkdir_p!(data)
    File.mkdir_p!(work)

    code_paths =
      :code.get_path()
      |> Enum.map(&List.to_string/1)
      |> Enum.flat_map(fn path -> ["-pa", path] end)

    script = """
    Application.ensure_all_started(:gitspace)
    config = %Gitspace.Config{data_dir: System.fetch_env!("TEST_DATA"), projects_root: System.fetch_env!("TEST_WORK")}
    :ok = Gitspace.Index.ensure_started(config)
    IO.puts("ok")
    """

    results =
      1..3
      |> Enum.map(fn _ ->
        Task.async(fn ->
          System.cmd("elixir", code_paths ++ ["-e", script],
            env: [{"TEST_DATA", data}, {"TEST_WORK", work}],
            stderr_to_stdout: true
          )
        end)
      end)
      |> Enum.map(&Task.await(&1, 60_000))

    for {output, status} <- results do
      assert status == 0, output
      assert output =~ "ok"
    end

    assert File.regular?(Path.join(data, "index.sqlite3"))
  end
end

defmodule Gitspace.IndexCase do
  @moduledoc "Starts a fresh SQLite index for each test."

  use ExUnit.CaseTemplate

  alias Gitspace.Config

  using do
    quote do
      import Gitspace.IndexCase
      alias Gitspace.{Config, Repo}
    end
  end

  setup _context do
    Gitspace.Index.stop()
    env_before = System.get_env()
    app_env_before = Map.new(Application.get_all_env(:gitspace))
    cwd_before = File.cwd!()

    root = Gitspace.Fixtures.tmp_dir!("index")

    config = %Config{
      path: Path.join(root, "config.toml"),
      data_dir: Path.join(root, "data"),
      projects_root: Path.join(root, "work")
    }

    File.mkdir_p!(config.data_dir)
    File.mkdir_p!(config.projects_root)
    :ok = Gitspace.Index.ensure_started(config)

    on_exit(fn ->
      Gitspace.Index.stop()
      restore_env(env_before)
      restore_app_env(app_env_before)
      if File.cwd!() != cwd_before, do: File.cd!(cwd_before)
    end)

    {:ok, config: config, root: root}
  end

  defp restore_env(before) do
    current = System.get_env()

    for key <- Map.keys(current), not Map.has_key?(before, key) do
      System.delete_env(key)
    end

    for {key, value} <- before, Map.get(current, key) != value do
      System.put_env(key, value)
    end
  end

  defp restore_app_env(before) do
    current = Map.new(Application.get_all_env(:gitspace))

    for key <- Map.keys(current), not Map.has_key?(before, key) do
      Application.delete_env(:gitspace, key)
    end

    for {key, value} <- before do
      Application.put_env(:gitspace, key, value)
    end
  end
end

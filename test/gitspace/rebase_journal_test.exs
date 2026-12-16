defmodule Gitspace.RebaseJournalTest do
  use ExUnit.Case, async: true

  alias Gitspace.{Config, Fixtures, RebaseJournal}

  setup do
    dir = Fixtures.tmp_dir!("rebase-journal")

    config = %Config{
      path: Path.join(dir, "config.toml"),
      data_dir: dir,
      projects_root: Path.join(dir, "work")
    }

    %{config: config, dir: dir}
  end

  test "saves schema version and validates entries", %{config: config} do
    assert :ok = RebaseJournal.save(config, %{"entries" => [%{"path" => "/tmp/wt"}]})
    journal = RebaseJournal.load(config)
    assert journal["schema_version"] == 1
    assert [%{"path" => "/tmp/wt"}] = journal["entries"]
  end

  test "rejects unsupported or malformed journals", %{config: config} do
    path = RebaseJournal.path(config)
    File.write!(path, Jason.encode!(%{"schema_version" => 99, "entries" => []}))
    assert RebaseJournal.load(config) == nil

    File.write!(path, Jason.encode!(%{"schema_version" => 1, "entries" => [%{}]}))
    assert RebaseJournal.load(config) == nil
  end

  test "load_result distinguishes missing from malformed journals", %{config: config} do
    assert RebaseJournal.load_result(config) == :missing

    File.write!(RebaseJournal.path(config), "{broken")
    assert {:error, error} = RebaseJournal.load_result(config)
    assert error.code == :invalid_config
    assert error.message =~ "rebase journal"
    assert RebaseJournal.load(config) == nil

    assert {:error, %{code: :invalid_config}} =
             RebaseJournal.record(config, "/tmp/wt", %{"status" => "rebased"})

    assert File.read!(RebaseJournal.path(config)) == "{broken"
  end

  test "returns errors when the journal cannot be written", %{config: config, dir: dir} do
    File.mkdir_p!(RebaseJournal.path(config))
    assert {:error, error} = RebaseJournal.save(config, %{"entries" => []})
    assert error.message =~ "rebase journal"
    assert {:error, _} = RebaseJournal.record(config, "/tmp/wt", %{"status" => "rebased"})
    assert Path.wildcard(Path.join(dir, "rebase.json.tmp-*")) == []
  end
end

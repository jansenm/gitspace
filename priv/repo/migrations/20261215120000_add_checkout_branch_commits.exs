defmodule Gitspace.Repo.Migrations.AddCheckoutBranchCommits do
  use Ecto.Migration

  def change do
    alter table(:checkouts) do
      add :branch_commits, :integer
    end
  end
end

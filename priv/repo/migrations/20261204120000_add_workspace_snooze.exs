defmodule Gitspace.Repo.Migrations.AddWorkspaceSnooze do
  use Ecto.Migration

  def change do
    alter table(:workspaces) do
      add :snoozed_at, :utc_datetime_usec
      add :snoozed_until, :utc_datetime_usec
      add :snooze_reason, :string
    end
  end
end

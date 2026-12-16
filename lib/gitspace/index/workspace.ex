defmodule Gitspace.Index.Workspace do
  @moduledoc """
  SQLite index row for an active or torn-down workspace.

  The durable definition lives in the workspace marker and is represented in
  domain code by `%Gitspace.Workspaces{}`; this singular schema is only the
  disposable index/cache row.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "workspaces" do
    field(:name, :string)
    field(:description, :string)
    field(:state, :string, default: "active")
    field(:marker_path, :string)
    field(:torn_down_at, :utc_datetime_usec)
    field(:snoozed_at, :utc_datetime_usec)
    field(:snoozed_until, :utc_datetime_usec)
    field(:snooze_reason, :string)

    has_many(:members, Gitspace.Index.WorkspaceMember)
    has_many(:labels, Gitspace.Index.WorkspaceLabel)

    timestamps(type: :utc_datetime_usec)
  end

  @required ~w(name state)a
  @optional ~w(description marker_path torn_down_at snoozed_at snoozed_until snooze_reason)a

  def changeset(workspace, attrs) do
    workspace
    |> cast(attrs, @required ++ @optional)
    |> validate_required(@required)
    |> validate_inclusion(:state, ~w(active torn_down))
    # Exqlite reports the Ecto-derived name, not the partial index's SQL name.
    |> unique_constraint(:name)
  end
end

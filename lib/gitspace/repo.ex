defmodule Gitspace.Repo do
  @moduledoc """
  Ecto repo for the SQLite index (`.sqlite3` database).

  This is the persistence layer only; it is unrelated to `Gitspace.Repos`,
  which is the domain service for registered git repositories and mirrors.
  The index is disposable: `doctor reindex` rebuilds it from git and markers.
  """

  use Ecto.Repo, otp_app: :gitspace, adapter: Ecto.Adapters.SQLite3
end

defmodule Gitspace.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    if Gitspace.EnvSource.get("__BURRITO") == "1" do
      Gitspace.Burrito.main()
    end

    Supervisor.start_link([], strategy: :one_for_one, name: Gitspace.Supervisor)
  end
end

defmodule SonioxOpenaiBridge.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    config = Application.fetch_env!(:soniox_openai_bridge, SonioxOpenaiBridge.Config)

    children = [
      {Finch, name: SonioxOpenaiBridge.Finch},
      {Bandit,
       plug: SonioxOpenaiBridge.Router,
       scheme: :http,
       ip: {127, 0, 0, 1},
       port: config.listen_port}
    ]

    opts = [strategy: :rest_for_one, name: SonioxOpenaiBridge.Supervisor]
    Supervisor.start_link(children, opts)
  end
end

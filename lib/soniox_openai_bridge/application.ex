defmodule SonioxOpenaiBridge.Application do
  # See https://hexdocs.pm/elixir/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  alias SonioxOpenaiBridge.{Config, Metrics, Router}

  @impl true
  def start(_type, _args) do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)

    children = [
      {Finch, name: SonioxOpenaiBridge.Finch},
      Metrics,
      {SonioxOpenaiBridge.Speech.Pool, name: SonioxOpenaiBridge.Speech.Pool},
      {Task.Supervisor, name: SonioxOpenaiBridge.TaskSupervisor},
      {Bandit,
       plug: {SonioxOpenaiBridge.Telemetry.RequestPlug, Router},
       scheme: :http,
       ip: {127, 0, 0, 1},
       port: config.listen_port},
      {Bandit, plug: Metrics.Router, scheme: :http, ip: {0, 0, 0, 0}, port: config.metrics_port}
    ]

    opts = [strategy: :rest_for_one, name: SonioxOpenaiBridge.Supervisor]

    case Supervisor.start_link(children, opts) do
      {:ok, pid} ->
        Metrics.emit_beam_measurements()
        {:ok, pid}

      other ->
        other
    end
  end
end

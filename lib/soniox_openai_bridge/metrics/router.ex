defmodule SonioxOpenaiBridge.Metrics.Router do
  @moduledoc """
  HTTP router for the dedicated metrics listener.

  It serves only `GET /metrics`; every other route returns 404. The speech
  listener has its own router so metrics are never exposed on the API port.
  """

  use Plug.Router

  alias TelemetryMetricsPrometheus.Core

  plug(:match)
  plug(:dispatch)

  get "/metrics" do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(200, Core.scrape(SonioxOpenaiBridge.Metrics))
  end

  match _ do
    send_resp(conn, 404, "not found")
  end
end

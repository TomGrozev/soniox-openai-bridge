defmodule SonioxOpenaiBridge.Router do
  @moduledoc "HTTP routes served on the loopback speech listener."

  use Plug.Router

  alias SonioxOpenaiBridge.Realtime.Handler

  plug(:match)
  plug(:dispatch)

  get "/healthz" do
    send_resp(conn, 200, "ok")
  end

  get "/v1/realtime" do
    Handler.upgrade(conn)
  end

  post "/v1/audio/transcriptions" do
    SonioxOpenaiBridge.Transcription.handle(conn)
  end

  get "/v1/audio/models" do
    respond_catalog(conn, :models)
  end

  get "/v1/audio/voices" do
    respond_catalog(conn, :voices)
  end

  post "/v1/audio/speech" do
    SonioxOpenaiBridge.Speech.handle(conn)
  end

  defp respond_catalog(conn, key) do
    case SonioxOpenaiBridge.Catalog.fetch() do
      {:ok, catalog} ->
        send_json(conn, 200, %{key => Map.fetch!(catalog, key)})

      {:error, message} ->
        send_json(conn, 502, %{error: %{message: message, type: "bridge_error"}})
    end
  end

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(payload))
  end

  match _ do
    send_resp(conn, 404, "not found")
  end
end

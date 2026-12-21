defmodule SonioxOpenaiBridge.Router do
  @moduledoc "HTTP routes served on the loopback speech listener."

  use Plug.Router

  plug(:match)
  plug(:dispatch)

  get "/healthz" do
    _ = conn
    raise "not implemented"
  end
end

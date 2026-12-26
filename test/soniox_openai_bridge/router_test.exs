defmodule SonioxOpenaiBridge.RouterTest do
  use ExUnit.Case, async: true

  alias SonioxOpenaiBridge.Config

  test "GET /healthz returns 200 on the loopback listener" do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    url = "http://127.0.0.1:#{config.listen_port}/healthz"

    assert %Req.Response{status: 200} = Req.get!(url, retry: false)
  end
end

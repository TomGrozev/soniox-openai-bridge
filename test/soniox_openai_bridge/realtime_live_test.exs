defmodule SonioxOpenaiBridge.RealtimeLiveTest do
  use ExUnit.Case, async: false

  alias SonioxOpenaiBridge.{Config, RealtimeClient}

  @app :soniox_openai_bridge
  @moduletag :live

  test "a live Omnio call completes the handshake and ends" do
    config = Application.fetch_env!(@app, Config)

    if is_nil(config.omnio_api_key) do
      # Live calls need SONIOX_OMNIO_API_KEY; :live tests are excluded by default anyway.
      :ok
    else
      {:ok, client} = RealtimeClient.connect(model: "omnio-live-test")

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}},
                     10_000

      session = %{
        "instructions" => "This is a bridge connectivity check. Wait for the user.",
        "tools" => []
      }

      assert :ok =
               RealtimeClient.send_event(client, %{
                 "type" => "session.update",
                 "session" => session
               })

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.updated"}}},
                     10_000

      # #22 ignores response.cancel until the interruption ticket adds it; sending it
      # here still exercises a live client stop request before closing the call.
      assert :ok = RealtimeClient.send_event(client, %{"type" => "response.cancel"})
      :ok = RealtimeClient.close(client)
    end
  end
end

defmodule SonioxOpenaiBridge.SpeechLiveTest do
  use ExUnit.Case, async: false

  @moduletag :live

  test "POST /v1/audio/speech streams audio from Soniox" do
    config = Application.fetch_env!(:soniox_openai_bridge, SonioxOpenaiBridge.Config)

    response =
      Req.post!(
        "http://127.0.0.1:#{config.listen_port}/v1/audio/speech",
        json: %{
          model: config.tts_model,
          input: "Hello",
          voice: config.tts_voice,
          response_format: "mp3"
        },
        retry: false,
        receive_timeout: 30_000
      )

    assert response.status == 200
    assert [content_type | _] = Req.Response.get_header(response, "content-type")
    assert String.starts_with?(content_type, "audio/")
    assert byte_size(response.body) > 0
  end
end

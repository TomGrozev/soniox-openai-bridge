defmodule SonioxOpenaiBridge.SpeechTest do
  use ExUnit.Case, async: false

  alias SonioxOpenaiBridge.Config
  alias SonioxOpenaiBridge.FakeSoniox
  alias SonioxOpenaiBridge.LogFormatter

  @app :soniox_openai_bridge

  test "streams audio chunks before the Soniox stream terminates" do
    fake = start_fake()
    task = start_speech_request(%{"input" => "Hello there", "voice" => "Alice"})

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)
    stream_id = options["stream_id"]

    send(
      sock,
      {:fake_send, JSON.encode!(%{stream_id: stream_id, audio: Base.encode64("first-chunk")})}
    )

    assert_receive {:http_chunk, data}, 2_000
    assert data == "first-chunk"

    send(sock, {:fake_send, JSON.encode!(%{stream_id: stream_id, terminated: true})})
    response = await_task(task)

    assert response.status == 200
    assert content_type(response) == ["audio/mpeg"]
    FakeSoniox.stop(fake)
  end

  test "ends the response without retrying when Soniox errors after the first chunk" do
    fake = start_fake()
    task = start_speech_request(%{"input" => "Hello there"})

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)
    stream_id = options["stream_id"]

    send(
      sock,
      {:fake_send, JSON.encode!(%{stream_id: stream_id, audio: Base.encode64("first-chunk")})}
    )

    assert_receive {:http_chunk, data}, 2_000
    assert data == "first-chunk"

    send(
      sock,
      {:fake_send,
       JSON.encode!(%{stream_id: stream_id, error_code: 500, error_message: "mid-stream failure"})}
    )

    response = await_task(task)
    assert response.status == 200
    refute_receive {:http_chunk, _more}, 200
    refute_receive {:fake_soniox_websocket_frame, ^sock, _opcode, _frame}, 200
    FakeSoniox.stop(fake)
  end

  test "returns a JSON 502 when Soniox errors before any audio" do
    fake = start_fake()
    task = start_json_request(%{"input" => "Hello there"})

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)
    stream_id = options["stream_id"]

    send(
      sock,
      {:fake_send,
       JSON.encode!(%{stream_id: stream_id, error_code: 500, error_message: "voices exhausted"})}
    )

    response = await_task(task)
    assert response.status == 502
    assert content_type(response) == ["application/json"]
    assert JSON.decode!(response.body)["error"]["message"] == "Soniox TTS error: voices exhausted"
    assert JSON.decode!(response.body)["error"]["type"] == "bridge_error"
    FakeSoniox.stop(fake)
  end

  test "returns a JSON 502 when Soniox returns no audio" do
    fake = start_fake()
    task = start_json_request(%{"input" => "Hello there"})

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)
    stream_id = options["stream_id"]

    send(sock, {:fake_send, JSON.encode!(%{stream_id: stream_id, terminated: true})})
    response = await_task(task)

    assert response.status == 502
    assert content_type(response) == ["application/json"]

    assert JSON.decode!(response.body) ==
             %{"error" => %{"message" => "Soniox returned no audio", "type" => "bridge_error"}}

    FakeSoniox.stop(fake)
  end

  test "rejects a request body that is not JSON" do
    response = Req.post!(speech_url(), body: "{not json", retry: false, decode_body: false)

    assert response.status == 400
    assert content_type(response) == ["application/json"]

    assert JSON.decode!(response.body) ==
             %{
               "error" => %{
                 "message" => "speech request body must be JSON",
                 "type" => "bridge_error"
               }
             }
  end

  test "rejects a missing, non-string or blank input" do
    for body <- [%{}, %{"input" => nil}, %{"input" => 42}, %{"input" => "   "}] do
      response = Req.post!(speech_url(), json: body, retry: false, decode_body: false)

      assert response.status == 400
      assert content_type(response) == ["application/json"]

      assert JSON.decode!(response.body) ==
               %{
                 "error" => %{
                   "message" => "speech request requires a non-empty input",
                   "type" => "bridge_error"
                 }
               }
    end
  end

  test "maps format, language and speed into Soniox options" do
    fake = start_fake()

    task =
      start_speech_request(%{
        "input" => "Hello",
        "model" => "tts-custom",
        "voice" => "Bob",
        "language" => "en-GB",
        "response_format" => "pcm",
        "speed" => 5
      })

    sock = receive_connected()
    {options, text_frame} = await_stream(sock)

    assert options["audio_format"] == "pcm_s16le"
    assert options["language"] == "en"
    assert options["voice"] == "Bob"
    assert options["model"] == "tts-custom"
    assert options["speed"] == 1.3
    assert text_frame["text"] == "Hello"
    assert text_frame["text_end"] == true

    reply_audio_and_terminate(sock, options["stream_id"], "pcm-audio")
    response = await_task(task)

    assert response.status == 200
    assert content_type(response) == ["audio/L16"]
    FakeSoniox.stop(fake)
  end

  test "clamps speed at the lower bound and falls back to the configured format" do
    fake = start_fake()

    task =
      start_speech_request(%{
        "input" => "Hello",
        "response_format" => "unknown-format",
        "speed" => 0.2
      })

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)

    config = Application.fetch_env!(@app, Config)
    assert options["audio_format"] == "mp3"
    assert options["model"] == config.tts_model
    assert options["voice"] == config.tts_voice
    assert options["language"] == "en"
    assert options["speed"] == 0.7

    reply_audio_and_terminate(sock, options["stream_id"], "mp3-audio")
    response = await_task(task)

    assert response.status == 200
    assert content_type(response) == ["audio/mpeg"]
    FakeSoniox.stop(fake)
  end

  test "logs one info line per request with metadata and never the speech text" do
    secret = "TOP SECRET café"
    path = attach_log_handler()

    fake = start_fake()
    task = start_speech_request(%{"input" => secret, "voice" => "Alice"})

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)
    reply_audio_and_terminate(sock, options["stream_id"], "audio-bytes")

    response = await_task(task)
    assert response.status == 200
    FakeSoniox.stop(fake)
    Logger.flush()

    raw_log = File.read!(path)
    refute String.contains?(raw_log, secret)

    entries =
      raw_log
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["message"] == "speech request"))

    assert [entry] = entries
    assert entry["level"] == "info"

    assert %{
             "endpoint" => "/v1/audio/speech",
             "voice" => "Alice",
             "format" => "mp3",
             "characters" => characters,
             "bytes" => 11,
             "duration_ms" => duration_ms,
             "status" => 200
           } = entry["metadata"]

    assert characters == 15
    assert is_integer(duration_ms) and duration_ms >= 0
  end

  test "logs one warning line with the Soniox error and never the speech text" do
    secret = "TOP SECRET speech text"
    path = attach_log_handler()

    fake = start_fake()
    task = start_json_request(%{"input" => secret})

    sock = receive_connected()
    {options, _text_frame} = await_stream(sock)
    stream_id = options["stream_id"]

    send(
      sock,
      {:fake_send,
       JSON.encode!(%{stream_id: stream_id, error_code: 500, error_message: "voices exhausted"})}
    )

    response = await_task(task)
    assert response.status == 502
    FakeSoniox.stop(fake)
    Logger.flush()

    raw_log = File.read!(path)
    refute String.contains?(raw_log, secret)

    entries =
      raw_log
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["message"] =~ "speech failed"))

    assert [entry] = entries
    assert entry["level"] == "warning"
    assert entry["message"] == "speech failed: Soniox TTS error: voices exhausted"
    assert entry["metadata"]["endpoint"] == "/v1/audio/speech"
    assert entry["metadata"]["status"] == 502
  end

  defp attach_log_handler do
    path =
      Path.join(System.tmp_dir!(), "soniox_speech_log_#{System.unique_integer([:positive])}.log")

    handler = :"soniox_speech_test_handler_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :logger.remove_handler(handler)
      File.rm(path)
    end)

    :ok =
      :logger.add_handler(handler, :logger_std_h, %{
        level: :all,
        config: %{type: {:file, String.to_charlist(path)}},
        formatter: {LogFormatter, %{}}
      })

    path
  end

  defp start_fake do
    fake = FakeSoniox.start(owner: self())
    on_exit(fn -> FakeSoniox.stop(fake) end)
    fake
  end

  defp speech_url do
    config = Application.fetch_env!(@app, Config)
    "http://127.0.0.1:#{config.listen_port}/v1/audio/speech"
  end

  defp start_speech_request(body) do
    parent = self()

    Task.async(fn ->
      Req.post!(speech_url(),
        json: body,
        retry: false,
        into: fn {:data, data}, {req, resp} ->
          send(parent, {:http_chunk, data})
          {:cont, {req, resp}}
        end
      )
    end)
  end

  defp start_json_request(body) do
    Task.async(fn ->
      Req.post!(speech_url(), json: body, retry: false, decode_body: false)
    end)
  end

  defp receive_connected do
    receive do
      {:fake_soniox_websocket_connected, sock} -> sock
    after
      3_000 -> flunk("timed out waiting for the pool to connect to the fake Soniox")
    end
  end

  defp receive_frame(sock) do
    receive do
      {:fake_soniox_websocket_frame, ^sock, _opcode, payload} -> JSON.decode!(payload)
    after
      3_000 -> flunk("timed out waiting for a WebSocket frame from the pool")
    end
  end

  defp await_stream(sock) do
    frames = [receive_frame(sock), receive_frame(sock)]
    options = Enum.find(frames, &Map.has_key?(&1, "audio_format")) || hd(frames)
    text_frame = Enum.find(frames, &Map.has_key?(&1, "text")) || List.last(frames)
    {options, text_frame}
  end

  defp reply_audio_and_terminate(sock, stream_id, audio) do
    send(sock, {:fake_send, JSON.encode!(%{stream_id: stream_id, audio: Base.encode64(audio)})})
    send(sock, {:fake_send, JSON.encode!(%{stream_id: stream_id, terminated: true})})
  end

  defp await_task(task) do
    case Task.yield(task, 3_000) do
      {:ok, response} ->
        response

      {:exit, reason} ->
        flunk("speech request task exited: #{inspect(reason)}")

      nil ->
        Task.shutdown(task)
        flunk("timed out waiting for the speech response")
    end
  end

  defp content_type(response), do: Req.Response.get_header(response, "content-type")
end

defmodule SonioxOpenaiBridge.TranscriptionTest do
  use ExUnit.Case, async: false

  require Logger

  import Plug.Conn

  alias SonioxOpenaiBridge.Config
  alias SonioxOpenaiBridge.FakeSoniox
  alias SonioxOpenaiBridge.LogFormatter

  @oversize_bytes 35 * 1024 * 1024

  defp transcription_url do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    "http://127.0.0.1:#{config.listen_port}/v1/audio/transcriptions"
  end

  defp post_multipart(fields) do
    {body, content_type} = multipart(fields)

    Req.post!(transcription_url(),
      headers: [{"content-type", content_type}],
      body: body,
      retry: false,
      receive_timeout: 10_000
    )
  end

  defp multipart(fields) do
    boundary = "----bridge-test-#{System.unique_integer([:positive])}"

    parts =
      Enum.map_join(fields, "", fn
        {:file, name, filename, content_type, body} ->
          "--#{boundary}\r\n" <>
            ~s(Content-Disposition: form-data; name="#{name}"; filename="#{filename}"\r\n) <>
            "Content-Type: #{content_type}\r\n\r\n" <> body <> "\r\n"

        {name, value} ->
          "--#{boundary}\r\n" <>
            ~s(Content-Disposition: form-data; name="#{name}"\r\n\r\n) <> value <> "\r\n"
      end)

    {parts <> "--#{boundary}--\r\n", "multipart/form-data; boundary=#{boundary}"}
  end

  defp response_json(%Req.Response{body: body}) when is_binary(body), do: JSON.decode!(body)
  defp response_json(%Req.Response{body: body}), do: body

  defp attach_log_handler do
    path = Path.join(System.tmp_dir!(), "soniox_log_#{System.unique_integer([:positive])}.log")
    handler = :"soniox_transcription_handler_#{System.unique_integer([:positive])}"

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

  test "realtime STT joins final tokens" do
    FakeSoniox.start(owner: self())

    audio = String.duplicate("audio-bytes", 100)

    task =
      Task.async(fn ->
        post_multipart([
          {:file, "file", "clip.webm", "application/octet-stream", audio},
          {"model", "stt-rt-v6"},
          {"language", "en-GB"}
        ])
      end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000

    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], start_json},
                   2_000

    assert JSON.decode!(start_json) == %{
             "model" => "stt-rt-v6",
             "audio_format" => "auto",
             "client_reference_id" => "open-webui",
             "language_hints" => ["en"]
           }

    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :binary], ^audio}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], ""}, 2_000

    send(
      socket_pid,
      {:fake_send,
       JSON.encode!(%{
         "tokens" => [
           %{"text" => "<end>", "is_final" => true},
           %{"text" => "hello", "is_final" => true},
           %{"text" => " ", "is_final" => true},
           %{"text" => "world", "is_final" => false},
           %{"text" => "world", "is_final" => true}
         ],
         "finished" => true
       })}
    )

    assert %Req.Response{status: 200} = response = Task.await(task, 10_000)
    assert response_json(response) == %{"text" => "hello world"}

    refute_receive {:fake_soniox_websocket_connected, _}, 100
  end

  test "realtime STT error frame becomes bridge error" do
    FakeSoniox.start(owner: self())
    attach_telemetry([[:soniox_openai_bridge, :upstream_error]])

    task =
      Task.async(fn ->
        post_multipart([
          {:file, "file", "clip.webm", "application/octet-stream", "audio"},
          {"model", "stt-rt-v6"}
        ])
      end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], _start}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :binary], "audio"}, 2_000

    send(
      socket_pid,
      {:fake_send,
       JSON.encode!(%{
         "error_code" => 401,
         "error_type" => "unauthenticated",
         "error_message" => "bad key"
       })}
    )

    assert %Req.Response{status: 502} = response = Task.await(task, 10_000)

    assert %{"error" => %{"message" => message, "type" => "bridge_error"}} =
             response_json(response)

    assert message =~ "bad key"

    assert_receive {:telemetry_event, [:soniox_openai_bridge, :upstream_error], %{count: 1},
                    %{service: "soniox_stt", kind: "error"}},
                   2_000
  end

  test "binary audio with NUL and CRLF bytes reaches Soniox unchanged" do
    FakeSoniox.start(owner: self())
    audio = <<0, 1, 2, 13, 10, 0, 255, 13, 10, "binary", 0, 0>>

    task =
      Task.async(fn ->
        post_multipart([
          {:file, "file", "clip.wav", "audio/wav", audio},
          {"model", "stt-rt-v6"}
        ])
      end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], _start}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :binary], ^audio}, 2_000

    send(
      socket_pid,
      {:fake_send, JSON.encode!(%{"tokens" => [], "finished" => true})}
    )

    assert %Req.Response{status: 200} = Task.await(task, 10_000)
  end

  test "async transcription via HTTP polls, fetches transcript, and cleans up" do
    polls = :ets.new(:fake_soniox_polls, [:public, :set])
    :ets.insert(polls, {:polls, 0})

    http = fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          json_response(conn, 200, %{"id" => "file-1"})

        {"POST", "/v1/transcriptions"} ->
          json_response(conn, 200, %{"id" => "tr-1"})

        {"GET", "/v1/transcriptions/tr-1"} ->
          count = :ets.update_counter(polls, :polls, {2, 1})
          status = if count == 1, do: "processing", else: "completed"
          json_response(conn, 200, %{"status" => status})

        {"GET", "/v1/transcriptions/tr-1/transcript"} ->
          json_response(conn, 200, %{"text" => "hello world"})

        {"DELETE", _path} ->
          send_resp(conn, 200, "")
      end
    end

    FakeSoniox.start(owner: self(), http: http)

    response =
      post_multipart([
        {:file, "file", "clip.wav", "audio/wav", "audio"},
        {"model", "stt-async-v5"}
      ])

    assert %Req.Response{status: 200} = response
    assert response_json(response) == %{"text" => "hello world"}

    requests = collect_requests(7)

    assert Enum.count(requests, fn request ->
             request.method == "GET" and request.path == "/v1/transcriptions/tr-1"
           end) == 2

    deletes =
      requests
      |> Enum.filter(&(&1.method == "DELETE"))
      |> Enum.map(& &1.path)

    assert deletes == ["/v1/transcriptions/tr-1", "/v1/files/file-1"]
  end

  test "invalid content-type returns 400" do
    response =
      Req.post!(transcription_url(),
        headers: [{"content-type", "application/json"}],
        body: "{}",
        retry: false,
        receive_timeout: 10_000
      )

    assert %Req.Response{status: 400} = response
    assert %{"error" => %{"type" => "bridge_error"}} = response_json(response)
  end

  test "missing content-type returns 400" do
    response =
      raw_post(
        "POST /v1/audio/transcriptions HTTP/1.1\r\n" <>
          "Host: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
      )

    assert response =~ "HTTP/1.1 400"
  end

  test "malformed multipart returns 400" do
    response =
      Req.post!(transcription_url(),
        headers: [{"content-type", "multipart/form-data; boundary=----bridge-test"}],
        body: "--not-the-boundary\r\n\r\nbroken",
        retry: false,
        receive_timeout: 10_000
      )

    assert %Req.Response{status: 400} = response
    assert %{"error" => %{"type" => "bridge_error"}} = response_json(response)
  end

  test "upload over 25 MB gets HTTP 413 and writes exactly one warning log line" do
    FakeSoniox.start(owner: self())
    log_path = attach_log_handler()

    audio = :binary.copy(<<0>>, @oversize_bytes)
    {body, content_type} = multipart([{:file, "file", "big.wav", "audio/wav", audio}])

    response =
      Req.post!(transcription_url(),
        headers: [{"content-type", content_type}],
        body: body,
        retry: false,
        receive_timeout: 10_000
      )

    assert %Req.Response{status: 413} = response
    assert %{"error" => %{"type" => "bridge_error"}} = response_json(response)
    refute_receive {:fake_soniox_websocket_connected, _}, 100
    refute_receive {:fake_soniox_request, _}, 100

    Logger.flush()
    assert [line] = String.split(File.read!(log_path), "\n", trim: true)
    assert line =~ "stt failed:"
    entry = JSON.decode!(line)
    assert entry["level"] == "warning"
    assert entry["metadata"]["endpoint"] == "/v1/audio/transcriptions"
    assert entry["metadata"]["status"] == 413
    assert entry["metadata"]["duration_ms"] >= 0
  end

  test "success writes exactly one info log line with no audio or transcript" do
    FakeSoniox.start(owner: self())
    log_path = attach_log_handler()
    audio = "IDENTIFIABLE_AUDIO_BYTES_123"
    transcript = "secret transcript words"

    task =
      Task.async(fn ->
        post_multipart([
          {:file, "file", "clip.webm", "application/octet-stream", audio},
          {"model", "stt-rt-v6"},
          {"language", "en-GB"}
        ])
      end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], _start}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :binary], ^audio}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], ""}, 2_000

    send(
      socket_pid,
      {:fake_send,
       JSON.encode!(%{
         "tokens" => [%{"text" => transcript, "is_final" => true}],
         "finished" => true
       })}
    )

    assert %Req.Response{status: 200} = response = Task.await(task, 10_000)
    assert response_json(response) == %{"text" => transcript}

    Logger.flush()
    raw = File.read!(log_path)
    assert [line] = String.split(raw, "\n", trim: true)
    assert line =~ "stt completed"
    refute line =~ audio
    refute line =~ transcript

    entry = JSON.decode!(line)
    assert entry["level"] == "info"
    assert entry["message"] == "stt completed"
    assert entry["metadata"]["endpoint"] == "/v1/audio/transcriptions"
    assert entry["metadata"]["model"] == "stt-rt-v6"
    assert entry["metadata"]["format"] == "webm"
    assert entry["metadata"]["bytes"] == byte_size(audio)
    assert is_integer(entry["metadata"]["duration_ms"])
    assert entry["metadata"]["duration_ms"] >= 0
    assert entry["metadata"]["status"] == 200
  end

  test "Soniox failure writes exactly one warning log line with Soniox's message" do
    FakeSoniox.start(owner: self())
    log_path = attach_log_handler()
    audio = "IDENTIFIABLE_AUDIO_BYTES_456"

    task =
      Task.async(fn ->
        post_multipart([
          {:file, "file", "clip.webm", "application/octet-stream", audio},
          {"model", "stt-rt-v6"}
        ])
      end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], _start}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :binary], ^audio}, 2_000

    send(
      socket_pid,
      {:fake_send,
       JSON.encode!(%{
         "error_code" => 401,
         "error_type" => "unauthenticated",
         "error_message" => "bad key"
       })}
    )

    assert %Req.Response{status: 502} = Task.await(task, 10_000)

    Logger.flush()
    assert [line] = String.split(File.read!(log_path), "\n", trim: true)
    assert line =~ "stt failed:"
    assert line =~ "bad key"
    refute line =~ audio

    entry = JSON.decode!(line)
    assert entry["level"] == "warning"
    assert entry["message"] =~ "bad key"
    assert entry["metadata"]["endpoint"] == "/v1/audio/transcriptions"
    assert entry["metadata"]["model"] == "stt-rt-v6"
    assert entry["metadata"]["format"] == "webm"
    assert entry["metadata"]["bytes"] == byte_size(audio)
    assert entry["metadata"]["status"] == 502
    assert is_integer(entry["metadata"]["duration_ms"])
  end

  test "missing audio file returns 400 and writes exactly one warning log line" do
    log_path = attach_log_handler()

    response = post_multipart([{"model", "stt-rt-v6"}])

    assert %Req.Response{status: 400} = response

    assert response_json(response) == %{
             "error" => %{
               "message" => "transcription request contained no audio file",
               "type" => "bridge_error"
             }
           }

    Logger.flush()
    assert [line] = String.split(File.read!(log_path), "\n", trim: true)
    entry = JSON.decode!(line)
    assert entry["level"] == "warning"
    assert entry["metadata"]["endpoint"] == "/v1/audio/transcriptions"
    assert entry["metadata"]["status"] == 400
    assert entry["metadata"]["duration_ms"] >= 0
  end

  @spec handle_event([atom()], map(), map(), pid()) :: term()
  def handle_event(event, measurements, metadata, pid) do
    send(pid, {:telemetry_event, event, measurements, metadata})
  end

  defp attach_telemetry(events) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp collect_requests(0), do: []

  defp collect_requests(count) do
    receive do
      {:fake_soniox_request, request} -> [request | collect_requests(count - 1)]
    after
      2_000 -> flunk("expected #{count} more fake Soniox requests")
    end
  end

  defp json_response(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(body))
  end

  defp raw_post(request) do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, config.listen_port, [:binary, active: false])
    :ok = :gen_tcp.send(socket, request)
    response = recv_all(socket, [])

    :gen_tcp.close(socket)
    response
  end

  defp recv_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2_000) do
      {:ok, data} -> recv_all(socket, [data | acc])
      {:error, _reason} -> acc |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end
end

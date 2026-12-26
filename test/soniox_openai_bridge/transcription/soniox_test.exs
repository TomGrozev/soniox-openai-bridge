defmodule SonioxOpenaiBridge.Transcription.SonioxTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias SonioxOpenaiBridge.FakeSoniox
  alias SonioxOpenaiBridge.Transcription.Soniox

  test "realtime transcription collects final tokens and skips control markers" do
    FakeSoniox.start(owner: self())

    task = Task.async(fn -> Soniox.transcribe("audio", "stt-rt-v6", "en-US") end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000

    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], start_json}, 2_000

    assert JSON.decode!(start_json) == %{
             "model" => "stt-rt-v6",
             "audio_format" => "auto",
             "client_reference_id" => "open-webui",
             "language_hints" => ["en"]
           }

    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :binary], "audio"}, 2_000
    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], ""}, 2_000

    send(
      socket_pid,
      {:fake_send,
       JSON.encode!(%{
         "tokens" => [
           %{"text" => "hello ", "is_final" => false},
           %{"text" => "hello ", "is_final" => true},
           %{"text" => "<end>", "is_final" => true},
           %{"text" => "world", "is_final" => true}
         ],
         "finished" => true
       })}
    )

    assert Task.await(task, 2_000) == {:ok, "hello world"}
  end

  test "realtime transcription error frame returns the Soniox STT error" do
    FakeSoniox.start(owner: self())

    task = Task.async(fn -> Soniox.transcribe("audio", "stt-rt-v6", nil) end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000

    assert_receive {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], start_json}, 2_000
    refute Map.has_key?(JSON.decode!(start_json), "language_hints")

    await_empty_text_frame(socket_pid)

    send(
      socket_pid,
      {:fake_send, JSON.encode!(%{"error_code" => 401, "error_message" => "bad key"})}
    )

    assert Task.await(task, 2_000) == {:error, {502, "Soniox STT error: bad key"}}
  end

  test "realtime transcription reports a stream closed before finishing" do
    FakeSoniox.start(owner: self())

    task = Task.async(fn -> Soniox.transcribe("audio", "stt-rt-v6", nil) end)

    assert_receive {:fake_soniox_websocket_connected, socket_pid}, 2_000
    await_empty_text_frame(socket_pid)

    send(socket_pid, {:fake_close, 1000, "bye"})

    assert Task.await(task, 2_000) ==
             {:error, {502, "Soniox closed the transcription stream before finishing"}}
  end

  test "async transcription polls until completed and cleans up the transcription and file" do
    polls = :ets.new(:fake_soniox_polls, [:public, :set])
    :ets.insert(polls, {:polls, 0})

    http = fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          json_response(conn, 200, %{"id" => "file-1"})

        {"POST", "/v1/transcriptions"} ->
          json_response(conn, 200, %{"id" => "transcription-1"})

        {"GET", "/v1/transcriptions/transcription-1"} ->
          count = :ets.update_counter(polls, :polls, {2, 1})
          status = if count == 1, do: "processing", else: "completed"
          json_response(conn, 200, %{"status" => status})

        {"GET", "/v1/transcriptions/transcription-1/transcript"} ->
          json_response(conn, 200, %{
            "tokens" => [
              %{"text" => "hello "},
              %{"text" => "<end>"},
              %{"text" => "world"},
              %{"text" => "<fin>"}
            ]
          })

        {"DELETE", _path} ->
          send_resp(conn, 200, "")
      end
    end

    FakeSoniox.start(owner: self(), http: http)

    assert {:ok, "hello world"} =
             Soniox.transcribe("audio", "stt-async-v4", "en-US")

    requests = collect_requests(7)

    assert Enum.any?(requests, fn request ->
             request.method == "POST" and request.path == "/v1/files" and
               request.body =~ "filename=\"clip\"" and
               request.body =~ "content-type: application/octet-stream" and
               request.body =~ "audio"
           end)

    assert Enum.any?(requests, fn request ->
             request.method == "POST" and request.path == "/v1/transcriptions" and
               JSON.decode!(request.body) == %{
                 "model" => "stt-async-v4",
                 "file_id" => "file-1",
                 "language_hints" => ["en"]
               }
           end)

    assert Enum.count(requests, fn request ->
             request.method == "GET" and request.path == "/v1/transcriptions/transcription-1"
           end) == 2

    deletes =
      requests
      |> Enum.filter(&(&1.method == "DELETE"))
      |> Enum.map(& &1.path)

    assert deletes == ["/v1/transcriptions/transcription-1", "/v1/files/file-1"]
  end

  test "async transcription strips trailing control markers from transcript text" do
    http = fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          json_response(conn, 200, %{"id" => "file-1"})

        {"POST", "/v1/transcriptions"} ->
          json_response(conn, 200, %{"id" => "transcription-1"})

        {"GET", "/v1/transcriptions/transcription-1"} ->
          json_response(conn, 200, %{"status" => "completed"})

        {"GET", "/v1/transcriptions/transcription-1/transcript"} ->
          json_response(conn, 200, %{"text" => "hello world  <end><fin>"})

        {"DELETE", _path} ->
          send_resp(conn, 200, "")
      end
    end

    FakeSoniox.start(owner: self(), http: http)

    assert {:ok, "hello world"} = Soniox.transcribe("audio", "stt-async-v4", nil)

    assert Enum.map(collect_requests(6), &{&1.method, &1.path}) == [
             {"POST", "/v1/files"},
             {"POST", "/v1/transcriptions"},
             {"GET", "/v1/transcriptions/transcription-1"},
             {"GET", "/v1/transcriptions/transcription-1/transcript"},
             {"DELETE", "/v1/transcriptions/transcription-1"},
             {"DELETE", "/v1/files/file-1"}
           ]
  end

  test "async transcription includes Soniox's failure detail and still cleans up" do
    http = fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          json_response(conn, 200, %{"id" => "file-1"})

        {"POST", "/v1/transcriptions"} ->
          json_response(conn, 200, %{"id" => "transcription-1"})

        {"GET", "/v1/transcriptions/transcription-1"} ->
          json_response(conn, 200, %{
            "status" => "failed",
            "error_message" => "unsupported audio codec"
          })

        {"DELETE", _path} ->
          send_resp(conn, 200, "")
      end
    end

    FakeSoniox.start(owner: self(), http: http)

    assert Soniox.transcribe("audio", "stt-async-v4", nil) ==
             {:error, {502, "Soniox transcription failed: unsupported audio codec"}}

    deletes =
      collect_requests(5)
      |> Enum.filter(&(&1.method == "DELETE"))
      |> Enum.map(& &1.path)

    assert deletes == ["/v1/transcriptions/transcription-1", "/v1/files/file-1"]
  end

  test "async transcription maps transcript fetch HTTP errors and still cleans up" do
    http = fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/v1/files"} ->
          json_response(conn, 200, %{"id" => "file-1"})

        {"POST", "/v1/transcriptions"} ->
          json_response(conn, 200, %{"id" => "transcription-1"})

        {"GET", "/v1/transcriptions/transcription-1"} ->
          json_response(conn, 200, %{"status" => "completed"})

        {"GET", "/v1/transcriptions/transcription-1/transcript"} ->
          send_resp(conn, 500, "boom")

        {"DELETE", _path} ->
          send_resp(conn, 200, "")
      end
    end

    FakeSoniox.start(owner: self(), http: http)

    assert Soniox.transcribe("audio", "stt-async-v4", nil) ==
             {:error, {502, "Soniox transcript fetch failed: HTTP 500"}}

    requests = collect_requests(6)

    deletes =
      requests
      |> Enum.filter(&(&1.method == "DELETE"))
      |> Enum.map(& &1.path)

    assert deletes == ["/v1/transcriptions/transcription-1", "/v1/files/file-1"]
  end

  defp await_empty_text_frame(socket_pid) do
    receive do
      {:fake_soniox_websocket_frame, ^socket_pid, [opcode: :text], ""} ->
        :ok

      {:fake_soniox_websocket_frame, ^socket_pid, _opcode, _payload} ->
        await_empty_text_frame(socket_pid)
    after
      2_000 -> flunk("client did not finish sending the clip")
    end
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
end

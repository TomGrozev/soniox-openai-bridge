defmodule SonioxOpenaiBridge.FakeSonioxTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias SonioxOpenaiBridge.FakeSoniox

  @stt_default "https://api.soniox.com"

  test "points the configured base URLs at the fake and receives requests sent to them" do
    fake = FakeSoniox.start(owner: self())

    assert fake.url =~ ~r"^http://127\.0\.0\.1:\d+$"

    stt_base_url = Application.fetch_env!(:soniox_openai_bridge, :stt_base_url)
    tts_base_url = Application.fetch_env!(:soniox_openai_bridge, :tts_base_url)
    omnio_base_url = Application.fetch_env!(:soniox_openai_bridge, :omnio_base_url)

    assert stt_base_url == fake.url
    assert tts_base_url == String.replace_prefix(fake.url, "http://", "ws://")

    assert String.starts_with?(
             omnio_base_url,
             String.replace_prefix(fake.url, "http://", "ws://")
           )

    assert %Req.Response{status: 200} =
             Req.post!(stt_base_url <> "/v1/audio/transcriptions",
               body: "audio bytes",
               retry: false
             )

    assert_receive {:fake_soniox_request,
                    %{method: "POST", path: "/v1/audio/transcriptions", body: "audio bytes"}}
  end

  test "stop/1 restores the base URLs" do
    fake = FakeSoniox.start(owner: self())
    assert :ok = FakeSoniox.stop(fake)

    assert Application.fetch_env!(:soniox_openai_bridge, :stt_base_url) == @stt_default

    assert Application.fetch_env!(:soniox_openai_bridge, :tts_base_url) ==
             "wss://tts-rt.soniox.com"

    assert Application.fetch_env!(:soniox_openai_bridge, :omnio_base_url) ==
             "wss://interactions-rt.soniox.com/v1/interactions-websocket"
  end

  test "raises when base URLs are already overridden" do
    Application.put_env(:soniox_openai_bridge, :stt_base_url, "http://example.test")
    on_exit(fn -> Application.put_env(:soniox_openai_bridge, :stt_base_url, @stt_default) end)

    assert_raise ArgumentError, ~r/FakeSoniox cannot start: stt_base_url/, fn ->
      FakeSoniox.start(owner: self())
    end
  end

  test "scripted HTTP response still forwards the request to the owner" do
    fake =
      FakeSoniox.start(
        owner: self(),
        http: fn conn ->
          conn
          |> put_resp_content_type("application/json")
          |> send_resp(418, JSON.encode!(%{scripted: true}))
        end
      )

    response = Req.post!(fake.url <> "/custom", body: "payload", retry: false)
    assert response.status == 418
    assert response.body == %{"scripted" => true}
    assert_receive {:fake_soniox_request, %{method: "POST", path: "/custom", body: "payload"}}
  end

  test "reads request bodies larger than Plug's default limit" do
    fake = FakeSoniox.start(owner: self())
    body = String.duplicate("a", 8_000_001)

    assert %Req.Response{status: 200} = Req.post!(fake.url <> "/large", body: body, retry: false)
    assert_receive {:fake_soniox_request, %{path: "/large", body: ^body}}
  end

  test "accepts a WebSocket connection to the omnio path" do
    fake = FakeSoniox.start(owner: self())
    {_tcp, _socket_pid} = connect_websocket(fake)
  end

  test "sends scripted WebSocket frames and closes from the test process" do
    fake = FakeSoniox.start(owner: self())
    {tcp, socket_pid} = connect_websocket(fake)

    send(socket_pid, {:fake_send, "hello"})
    assert {:ok, <<0x81, 0x05, "hello">>} = :gen_tcp.recv(tcp, 0, 2_000)

    send(socket_pid, {:fake_close, 1000, "bye"})
    assert {:ok, <<0x88, _len, _payload::binary>>} = :gen_tcp.recv(tcp, 0, 2_000)
  end

  defp connect_websocket(fake) do
    uri = URI.parse(fake.url)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, uri.port, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(socket) end)

    key = Base.encode64("0123456789abcdef")
    omnio_path = URI.parse(Application.fetch_env!(:soniox_openai_bridge, :omnio_base_url)).path

    request =
      "GET #{omnio_path} HTTP/1.1\r\n" <>
        "Host: 127.0.0.1:#{uri.port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n\r\n"

    assert :ok = :gen_tcp.send(socket, request)
    assert {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
    assert response =~ "101"
    assert_receive {:fake_soniox_websocket_connected, socket_pid}
    {socket, socket_pid}
  end
end

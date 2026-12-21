defmodule SonioxOpenaiBridge.FakeOmnioTest do
  use ExUnit.Case, async: false

  import Bitwise

  alias SonioxOpenaiBridge.FakeOmnio

  @omnio_default "wss://interactions-rt.soniox.com/v1/interactions-websocket"
  @stt_default "https://api.soniox.com"
  @tts_default "wss://tts-rt.soniox.com"

  test "points the Omnio base URL at the fake and leaves stt/tts untouched" do
    fake = FakeOmnio.start(owner: self())

    assert fake.url =~ ~r"^ws://127\.0\.0\.1:\d+/v1/interactions-websocket$"
    assert Application.fetch_env!(:soniox_openai_bridge, :omnio_base_url) == fake.url
    assert Application.fetch_env!(:soniox_openai_bridge, :stt_base_url) == @stt_default
    assert Application.fetch_env!(:soniox_openai_bridge, :tts_base_url) == @tts_default
  end

  test "stop/1 restores the Omnio base URL" do
    fake = FakeOmnio.start(owner: self())
    assert :ok = FakeOmnio.stop(fake)
    assert Application.fetch_env!(:soniox_openai_bridge, :omnio_base_url) == @omnio_default
  end

  test "raises when the Omnio base URL is already overridden" do
    Application.put_env(:soniox_openai_bridge, :omnio_base_url, "ws://example.test")
    on_exit(fn -> Application.put_env(:soniox_openai_bridge, :omnio_base_url, @omnio_default) end)

    assert_raise ArgumentError, ~r/FakeOmnio cannot start: omnio_base_url/, fn ->
      FakeOmnio.start(owner: self())
    end
  end

  test "accepting a WebSocket connection sends the connected message" do
    fake = FakeOmnio.start(owner: self())
    {_tcp, _socket_pid} = connect_websocket(fake)
  end

  test "scripted send and binary frames reach the client" do
    fake = FakeOmnio.start(owner: self())
    {tcp, socket_pid} = connect_websocket(fake)

    send(socket_pid, {:fake_send, %{"type" => "hello"}})
    assert {:ok, <<0x81, len, payload::binary-size(len)>>} = :gen_tcp.recv(tcp, 0, 2_000)
    assert JSON.decode!(payload) == %{"type" => "hello"}

    send(socket_pid, {:fake_send_binary, <<1, 2, 3>>})
    assert {:ok, <<0x82, 0x03, 1, 2, 3>>} = :gen_tcp.recv(tcp, 0, 2_000)
  end

  test "fake_close sends a close frame" do
    fake = FakeOmnio.start(owner: self())
    {tcp, socket_pid} = connect_websocket(fake)

    send(socket_pid, {:fake_close, 1000, "bye"})
    assert {:ok, <<0x88, _len, _payload::binary>>} = :gen_tcp.recv(tcp, 0, 2_000)
  end

  test "received client frames are forwarded to the owner" do
    fake = FakeOmnio.start(owner: self())
    {tcp, socket_pid} = connect_websocket(fake)

    # Masked text frame "hi" (client-to-server frames must be masked).
    mask = <<1, 2, 3, 4>>
    masked = <<bxor(?h, 1), bxor(?i, 2)>>
    frame = <<0x81, 0x82>> <> mask <> masked
    assert :ok = :gen_tcp.send(tcp, frame)

    assert_receive {:fake_omnio_websocket_frame, ^socket_pid, _opcode, "hi"}
  end

  defp connect_websocket(fake) do
    uri = URI.parse(fake.url)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, uri.port, [:binary, active: false])
    on_exit(fn -> :gen_tcp.close(socket) end)

    key = Base.encode64("0123456789abcdef")

    request =
      "GET #{uri.path} HTTP/1.1\r\n" <>
        "Host: 127.0.0.1:#{uri.port}\r\n" <>
        "Upgrade: websocket\r\n" <>
        "Connection: Upgrade\r\n" <>
        "Sec-WebSocket-Key: #{key}\r\n" <>
        "Sec-WebSocket-Version: 13\r\n\r\n"

    assert :ok = :gen_tcp.send(socket, request)
    assert {:ok, response} = :gen_tcp.recv(socket, 0, 2_000)
    assert response =~ "101"
    assert_receive {:fake_omnio_websocket_connected, socket_pid}
    {socket, socket_pid}
  end
end

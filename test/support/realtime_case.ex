defmodule SonioxOpenaiBridge.RealtimeCase do
  @moduledoc false

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias SonioxOpenaiBridge.{Config, FakeOmnio, RealtimeClient}

  @app :soniox_openai_bridge
  @call_registry SonioxOpenaiBridge.Realtime.CallRegistry

  defmacro __using__(_opts) do
    quote do
      use ExUnit.Case, async: false

      import SonioxOpenaiBridge.RealtimeCase

      setup do
        SonioxOpenaiBridge.RealtimeCase.setup_config()
      end
    end
  end

  @spec setup_config() :: :ok
  def setup_config do
    original_config = Application.fetch_env!(@app, Config)

    on_exit(fn ->
      Application.put_env(@app, Config, original_config)
    end)

    :ok
  end

  @spec enable_realtime() :: pid() | nil
  def enable_realtime do
    config = Application.fetch_env!(@app, Config)
    Application.put_env(@app, Config, %{config | omnio_api_key: "test-omnio-key"})
    ensure_call_registry()
  end

  @spec ensure_call_registry() :: pid() | nil
  def ensure_call_registry do
    if Process.whereis(@call_registry) == nil do
      start_supervised!({Registry, keys: :unique, name: @call_registry})
    end
  end

  @spec start_fake_omnio() :: FakeOmnio.t()
  def start_fake_omnio do
    fake = FakeOmnio.start(owner: self())
    on_exit(fn -> FakeOmnio.stop(fake) end)
    fake
  end

  @spec connect_client() :: pid()
  def connect_client do
    case RealtimeClient.connect() do
      {:ok, client} ->
        on_exit(fn -> RealtimeClient.close(client) end)
        client

      {:error, reason} ->
        flunk("could not connect client: #{inspect(reason)}")
    end
  end

  @spec start_call() :: {pid(), pid()}
  def start_call do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    {client, omnio}
  end

  @spec ready_call() :: {pid(), pid()}
  def ready_call do
    {client, omnio} = start_call()

    session = %{
      "instructions" => "Hello",
      "tools" => [],
      "audio" => %{"output" => %{"voice" => "Emma"}}
    }

    assert :ok =
             RealtimeClient.send_event(client, %{"type" => "session.update", "session" => session})

    assert_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], create_json}, 2_000
    assert JSON.decode!(create_json)["type"] == "create"

    send(omnio, {:fake_send, %{"type" => "interaction_ready"}})

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.updated"}}}, 2_000

    {client, omnio}
  end

  @spec append_event(binary()) :: map()
  def append_event(pcm) do
    %{"type" => "input_audio_buffer.append", "audio" => Base.encode64(pcm)}
  end

  @spec output_start(integer()) :: map()
  def output_start(output_index) do
    %{"type" => "agent_output_start", "output_index" => output_index}
  end

  @spec output_audio(integer(), String.t()) :: map()
  def output_audio(output_index, audio) do
    %{"type" => "agent_output_audio", "output_index" => output_index, "audio" => audio}
  end

  @spec output_end(integer()) :: map()
  def output_end(output_index) do
    %{"type" => "agent_output_end", "output_index" => output_index}
  end

  @spec recv_client_event(pid()) :: map()
  def recv_client_event(client) do
    receive do
      {:realtime_client, ^client, {:text, event}} -> event
    after
      2_000 -> flunk("timed out waiting for a client event")
    end
  end

  @spec recv_client_events(pid(), non_neg_integer()) :: [map()]
  def recv_client_events(client, count) do
    Enum.map(1..count, fn _ -> recv_client_event(client) end)
  end

  @spec recv_client_event_of_type(pid(), String.t(), timeout()) :: map()
  def recv_client_event_of_type(client, type, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_recv_client_event_of_type(client, type, deadline)
  end

  defp do_recv_client_event_of_type(client, type, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:realtime_client, ^client, {:text, %{"type" => ^type} = event}} ->
        event

      {:realtime_client, ^client, {:text, _other}} ->
        do_recv_client_event_of_type(client, type, deadline)

      {:realtime_client, ^client, {:close, code, reason}} ->
        flunk("client closed with #{code}: #{inspect(reason)}")

      {:realtime_client, ^client, :closed} ->
        flunk("client disconnected")
    after
      remaining ->
        flunk("timed out waiting for client event #{type}")
    end
  end

  @spec recv_omnio_event_of_type(pid(), String.t(), timeout()) :: map()
  def recv_omnio_event_of_type(omnio, type, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_recv_omnio_event_of_type(omnio, type, deadline)
  end

  defp do_recv_omnio_event_of_type(omnio, type, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], payload} ->
        event = JSON.decode!(payload)

        if event["type"] == type do
          event
        else
          do_recv_omnio_event_of_type(omnio, type, deadline)
        end
    after
      remaining ->
        flunk("timed out waiting for Omnio event #{type}")
    end
  end

  @spec recv_omnio_json(pid()) :: map()
  def recv_omnio_json(omnio) do
    omnio |> recv_omnio_text() |> JSON.decode!()
  end

  @spec recv_omnio_text(pid()) :: String.t()
  def recv_omnio_text(omnio) do
    receive do
      {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], payload} -> payload
    after
      2_000 -> flunk("timed out waiting for an Omnio text frame")
    end
  end

  @spec recv_binary_frame(pid()) :: binary()
  def recv_binary_frame(omnio) do
    receive do
      {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], payload} -> payload
    after
      2_000 -> flunk("timed out waiting for an Omnio binary frame")
    end
  end

  @spec recv_binary_frames_until_total(pid(), non_neg_integer(), [binary()], non_neg_integer()) ::
          [binary()]
  def recv_binary_frames_until_total(omnio, target, acc \\ [], total \\ 0) do
    if total >= target do
      Enum.reverse(acc)
    else
      payload = recv_binary_frame(omnio)
      recv_binary_frames_until_total(omnio, target, [payload | acc], total + byte_size(payload))
    end
  end

  @spec collect_omnio_texts(pid(), non_neg_integer()) :: [%{event: map(), at_ms: integer()}]
  def collect_omnio_texts(omnio, duration_ms) do
    deadline = System.monotonic_time(:millisecond) + duration_ms
    do_collect_omnio_texts(omnio, deadline, [])
  end

  defp do_collect_omnio_texts(omnio, deadline, acc) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      Enum.reverse(acc)
    else
      receive do
        {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], payload} ->
          event = JSON.decode!(payload)
          at_ms = System.monotonic_time(:millisecond)
          do_collect_omnio_texts(omnio, deadline, [%{event: event, at_ms: at_ms} | acc])
      after
        remaining ->
          Enum.reverse(acc)
      end
    end
  end
end

defmodule SonioxOpenaiBridge.SpeechPoolTest.FakeTts do
  @moduledoc false
  use GenServer

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @spec state(pid()) :: map()
  def state(pid), do: GenServer.call(pid, :state)

  @impl true
  def init(opts) do
    {:ok,
     %{
       mode: Keyword.fetch!(opts, :mode),
       opts: opts,
       sockets: [],
       frames: [],
       text_frames: 0,
       keepalives: 0,
       end_streams: %{},
       active: 0,
       peak: 0,
       rejected: 0,
       connections: 0,
       close_triggered: false,
       stalled: false
     }}
  end

  @impl true
  def handle_call(:state, _from, state), do: {:reply, state, state}

  @impl true
  def handle_info({:fake_soniox_websocket_connected, socket}, state) do
    {:noreply,
     %{state | connections: state.connections + 1, sockets: Enum.uniq([socket | state.sockets])}}
  end

  def handle_info({:fake_soniox_websocket_frame, socket, _opcode, payload}, state) do
    decoded = JSON.decode!(payload)
    state = %{state | frames: [decoded | state.frames]}

    cond do
      decoded["keep_alive"] ->
        {:noreply, %{state | keepalives: state.keepalives + 1}}

      decoded["text_end"] ->
        state = %{
          state
          | text_frames: state.text_frames + 1,
            end_streams: Map.update(state.end_streams, socket, 1, &(&1 + 1))
        }

        {:noreply, reply(socket, decoded, state)}

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:finish, socket, stream_id}, state) do
    send(socket, {:fake_send, JSON.encode!(%{"stream_id" => stream_id, "audio" => "b2s="})})

    send(
      socket,
      {:fake_send, JSON.encode!(%{"stream_id" => stream_id, "terminated" => true})}
    )

    {:noreply, %{state | active: state.active - 1}}
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :reuse} = state) do
    send_audio(socket, stream_id, "ID3audio")
    state
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :error} = state) do
    send(
      socket,
      {:fake_send,
       JSON.encode!(%{
         "stream_id" => stream_id,
         "error_code" => 400,
         "error_type" => "invalid_request",
         "error_message" => "Invalid voice 'Nope'"
       })}
    )

    state
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :post_audio_error} = state) do
    send(socket, {:fake_send, JSON.encode!(%{"stream_id" => stream_id, "audio" => "Y2h1bms="})})

    send(
      socket,
      {:fake_send,
       JSON.encode!(%{
         "stream_id" => stream_id,
         "error_code" => 429,
         "error_type" => "limit_exceeded",
         "error_message" => "Concurrent requests limit exceeded"
       })}
    )

    state
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :limited} = state) do
    limit = Keyword.fetch!(state.opts, :limit)
    latency = Keyword.get(state.opts, :latency_ms, 50)

    if state.active >= limit do
      send(
        socket,
        {:fake_send,
         JSON.encode!(%{
           "stream_id" => stream_id,
           "error_code" => 429,
           "error_type" => "limit_exceeded",
           "error_message" => "Concurrent requests limit for text-to-speech has been exceeded"
         })}
      )

      %{state | rejected: state.rejected + 1}
    else
      active = state.active + 1
      Process.send_after(self(), {:finish, socket, stream_id}, latency)
      %{state | active: active, peak: max(state.peak, active)}
    end
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :close_once} = state) do
    if state.close_triggered do
      send_audio(socket, stream_id, "ID3audio")
      state
    else
      send(socket, {:fake_close, 1008, "bye"})
      %{state | close_triggered: true}
    end
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :stall_once} = state) do
    if state.stalled do
      send_audio(socket, stream_id, "ID3audio")
      state
    else
      %{state | stalled: true}
    end
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :malformed_audio} = state) do
    send(
      socket,
      {:fake_send, JSON.encode!(%{"stream_id" => stream_id, "audio" => "%%%not-base64%%%"})}
    )

    state
  end

  defp reply(socket, %{"stream_id" => stream_id}, %{mode: :weird_error} = state) do
    send(
      socket,
      {:fake_send,
       JSON.encode!(%{
         "stream_id" => stream_id,
         "error_code" => 400,
         "error_type" => "invalid_request",
         "error_message" => %{"unexpected" => ["shape"]}
       })}
    )

    state
  end

  defp send_audio(socket, stream_id, bytes) do
    send(
      socket,
      {:fake_send,
       JSON.encode!(%{
         "stream_id" => stream_id,
         "audio" => Base.encode64(bytes),
         "audio_end" => true
       })}
    )

    send(socket, {:fake_send, JSON.encode!(%{"stream_id" => stream_id, "terminated" => true})})
  end
end

defmodule SonioxOpenaiBridge.SpeechPoolTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SonioxOpenaiBridge.Config
  alias SonioxOpenaiBridge.FakeSoniox
  alias SonioxOpenaiBridge.Speech.Pool
  alias SonioxOpenaiBridge.SpeechPoolTest.FakeTts

  @app :soniox_openai_bridge
  @options %{
    "model" => "tts-rt-v2",
    "language" => "en",
    "voice" => "Emma",
    "audio_format" => "mp3"
  }

  setup do
    original_config = Application.fetch_env!(@app, Config)

    original_env =
      Map.new(
        [
          :tts_retry_delays_ms,
          :tts_keepalive_interval_ms,
          :tts_stream_timeout_ms
        ],
        fn key -> {key, Application.get_env(@app, key)} end
      )

    on_exit(fn ->
      Application.put_env(@app, Config, original_config)
      Enum.each(original_env, fn {key, value} -> restore_env(key, value) end)
    end)

    if Process.whereis(Pool) do
      :ok = Supervisor.terminate_child(SonioxOpenaiBridge.Supervisor, Pool)
      on_exit(fn -> Supervisor.restart_child(SonioxOpenaiBridge.Supervisor, Pool) end)
    end

    start_supervised!({Pool, []})
    :ok
  end

  test "pool reuses one warm connection across sequential synthesize calls" do
    owner = start_supervised!({FakeTts, mode: :reuse})
    FakeSoniox.start(owner: owner)

    test_pid = self()
    on_chunk = fn chunk -> send(test_pid, {:chunk, chunk}) end
    assert :ok = Pool.synthesize(@options, "one", on_chunk)
    assert_receive {:chunk, <<"ID3audio">>}
    refute_receive {:chunk, _}

    assert :ok = Pool.synthesize(@options, "two", on_chunk)
    assert_receive {:chunk, <<"ID3audio">>}
    assert FakeTts.state(owner).connections == 1
  end

  test "stream error frame returns a 502 with the Soniox message" do
    owner = start_supervised!({FakeTts, mode: :error})
    FakeSoniox.start(owner: owner)
    options = Map.put(@options, "voice", "Nope")

    assert {:error, %{status: 502, message: message}} =
             Pool.synthesize(options, "hi", fn _chunk -> flunk("unexpected chunk") end)

    assert message =~ "Invalid voice"
  end

  test "sentences beyond the stream limit wait instead of failing" do
    put_max_streams(3)
    owner = start_supervised!({FakeTts, mode: :limited, limit: 3, latency_ms: 40})
    FakeSoniox.start(owner: owner)

    results =
      1..7
      |> Enum.map(fn i ->
        Task.async(fn -> Pool.synthesize(@options, "sentence #{i}", fn _chunk -> :ok end) end)
      end)
      |> Enum.map(&Task.await(&1, 5_000))

    assert results == List.duplicate(:ok, 7)
    state = FakeTts.state(owner)
    assert state.peak <= 3
    assert state.rejected == 0
  end

  test "retries 429 when another client holds a stream" do
    put_max_streams(3)
    Application.put_env(@app, :tts_retry_delays_ms, [10, 20, 30, 40])
    owner = start_supervised!({FakeTts, mode: :limited, limit: 2, latency_ms: 30})
    FakeSoniox.start(owner: owner)

    results =
      1..5
      |> Enum.map(fn i ->
        Task.async(fn -> Pool.synthesize(@options, "sentence #{i}", fn _chunk -> :ok end) end)
      end)
      |> Enum.map(&Task.await(&1, 5_000))

    assert results == List.duplicate(:ok, 5)
    assert FakeTts.state(owner).rejected > 0
  end

  test "shares streams across connections and reuses them beyond five streams" do
    put_max_streams(8)
    owner = start_supervised!({FakeTts, mode: :limited, limit: 8, latency_ms: 200})
    FakeSoniox.start(owner: owner)

    results =
      1..7
      |> Enum.map(fn i ->
        Task.async(fn -> Pool.synthesize(@options, "sentence #{i}", fn _chunk -> :ok end) end)
      end)
      |> Enum.map(&Task.await(&1, 5_000))

    assert results == List.duplicate(:ok, 7)
    state = FakeTts.state(owner)
    assert state.connections == 2
    assert state.end_streams |> Map.values() |> Enum.sort() == [2, 5]

    assert :ok = Pool.synthesize(@options, "extra", fn _chunk -> :ok end)
    assert FakeTts.state(owner).connections == 2
  end

  test "does not retry an error after the first audio chunk" do
    Application.put_env(@app, :tts_retry_delays_ms, [10, 20])
    owner = start_supervised!({FakeTts, mode: :post_audio_error})
    FakeSoniox.start(owner: owner)
    test_pid = self()

    assert {:error, %{status: 502, message: message}} =
             Pool.synthesize(@options, "hi", fn chunk -> send(test_pid, {:chunk, chunk}) end)

    assert message =~ "Soniox TTS error"
    assert_receive {:chunk, <<"chunk">>}
    refute_receive {:chunk, _}, 100
    state = FakeTts.state(owner)
    assert state.text_frames == 1
    assert state.connections == 1
  end

  test "queued callers start in FIFO order" do
    put_max_streams(1)
    owner = start_supervised!({FakeTts, mode: :limited, limit: 1, latency_ms: 50})
    FakeSoniox.start(owner: owner)

    parent = self()

    tasks =
      Enum.map(["first", "second", "third"], fn text ->
        task =
          Task.async(fn ->
            send(parent, {:started, self()})
            Pool.synthesize(@options, text, fn _chunk -> :ok end)
          end)

        await_enqueued(task.pid)
        task
      end)

    assert Enum.map(tasks, &Task.await(&1, 5_000)) == [:ok, :ok, :ok]

    texts =
      FakeTts.state(owner).frames
      |> Enum.reverse()
      |> Enum.filter(& &1["text_end"])
      |> Enum.map(& &1["text"])

    assert texts == ["first", "second", "third"]
  end

  test "logs retries without the speech text" do
    put_max_streams(1)
    Application.put_env(@app, :tts_retry_delays_ms, [1, 2])
    owner = start_supervised!({FakeTts, mode: :limited, limit: 0})
    FakeSoniox.start(owner: owner)

    log =
      capture_log(fn ->
        assert {:error, %{status: 502, message: message}} =
                 Pool.synthesize(@options, "very confidential sentence", fn _chunk -> :ok end)

        assert message =~ "Concurrent requests limit"
      end)

    assert log =~ "soniox tts limit reached, retrying"
    refute log =~ "very confidential sentence"
    assert FakeTts.state(owner).rejected == 3
  end

  test "emits telemetry for stream-limit retries and upstream errors" do
    put_max_streams(1)
    Application.put_env(@app, :tts_retry_delays_ms, [1, 2])
    attach_telemetry()
    owner = start_supervised!({FakeTts, mode: :limited, limit: 0})
    FakeSoniox.start(owner: owner)

    assert {:error, %{status: 502, message: message}} =
             Pool.synthesize(@options, "hi", fn _chunk -> :ok end)

    assert message =~ "Concurrent requests limit"

    assert_receive {:telemetry, [:soniox_openai_bridge, :tts, :stream_limit_retry], %{count: 1},
                    %{}}

    assert_receive {:telemetry, [:soniox_openai_bridge, :tts, :stream_limit_retry], %{count: 1},
                    %{}}

    assert_receive {:telemetry, [:soniox_openai_bridge, :upstream_error], %{count: 1},
                    %{service: "soniox_tts", kind: "error"}}

    refute_receive {:telemetry, [:soniox_openai_bridge, :upstream_error], _, _}
  end

  test "closing the connection fails active streams and replaces it" do
    attach_telemetry()
    owner = start_supervised!({FakeTts, mode: :close_once})
    FakeSoniox.start(owner: owner)

    assert {:error, %{status: 502, message: message}} =
             Pool.synthesize(@options, "one", fn _chunk -> flunk("unexpected chunk") end)

    assert message =~ "Soniox TTS connection failed"

    assert_receive {:telemetry, [:soniox_openai_bridge, :upstream_error], %{count: 1},
                    %{service: "soniox_tts", kind: "connection_failed"}}

    assert :ok = Pool.synthesize(@options, "two", fn _chunk -> :ok end)
    assert FakeTts.state(owner).connections == 2
  end

  test "times out a stalled stream, releases its slot, and emits telemetry" do
    put_max_streams(1)
    Application.put_env(@app, :tts_stream_timeout_ms, 30)
    attach_telemetry()
    owner = start_supervised!({FakeTts, mode: :stall_once})
    FakeSoniox.start(owner: owner)

    assert {:error, %{status: 502, message: "Soniox TTS stream timed out"}} =
             Pool.synthesize(@options, "stalled", fn _chunk -> flunk("unexpected chunk") end)

    assert_receive {:telemetry, [:soniox_openai_bridge, :upstream_error], %{count: 1},
                    %{service: "soniox_tts", kind: "timeout"}}

    assert :ok = Pool.synthesize(@options, "next", fn _chunk -> :ok end)
    assert FakeTts.state(owner).connections == 1
  end

  test "malformed audio frame returns 502, keeps pool alive, and logs no speech text" do
    owner = start_supervised!({FakeTts, mode: :malformed_audio})
    FakeSoniox.start(owner: owner)

    log =
      capture_log(fn ->
        assert {:error, %{status: 502, message: message}} =
                 Pool.synthesize(@options, "secret speech words", fn _chunk ->
                   flunk("unexpected chunk")
                 end)

        assert message =~ "Soniox TTS error"

        assert {:error, %{status: 502}} =
                 Pool.synthesize(@options, "secret speech words", fn _chunk ->
                   flunk("unexpected chunk")
                 end)
      end)

    refute log =~ "secret speech words"
    assert FakeTts.state(owner).connections == 1
  end

  test "non-string error frame fields do not crash the pool" do
    owner = start_supervised!({FakeTts, mode: :weird_error})
    FakeSoniox.start(owner: owner)

    assert {:error, %{status: 502, message: message}} =
             Pool.synthesize(@options, "hi", fn _chunk -> flunk("unexpected chunk") end)

    assert message =~ "Soniox TTS error"

    assert {:error, %{status: 502}} =
             Pool.synthesize(@options, "again", fn _chunk -> flunk("unexpected chunk") end)

    assert FakeTts.state(owner).connections == 1
  end

  test "pool status never exposes speech text" do
    put_max_streams(1)
    Application.put_env(@app, :tts_stream_timeout_ms, 50)
    owner = start_supervised!({FakeTts, mode: :stall_once})
    FakeSoniox.start(owner: owner)

    task =
      Task.async(fn ->
        Pool.synthesize(@options, "hidden speech words", fn _chunk -> :ok end)
      end)

    await(fn -> FakeTts.state(owner).text_frames == 1 end)
    refute inspect(:sys.get_status(Pool)) =~ "hidden speech words"

    assert {:error, %{status: 502}} = Task.await(task, 2_000)
  end

  test "keeps idle connections alive with keepalive frames" do
    Application.put_env(@app, :tts_keepalive_interval_ms, 20)
    owner = start_supervised!({FakeTts, mode: :reuse})
    FakeSoniox.start(owner: owner)

    assert :ok = Pool.synthesize(@options, "hi", fn _chunk -> :ok end)
    await(fn -> FakeTts.state(owner).keepalives >= 1 end)
    assert FakeTts.state(owner).connections == 1
  end

  defp put_max_streams(count) do
    config = Application.fetch_env!(@app, Config)
    Application.put_env(@app, Config, %{config | tts_max_streams: count})
  end

  defp restore_env(key, nil), do: Application.delete_env(@app, key)
  defp restore_env(key, value), do: Application.put_env(@app, key, value)

  defp attach_telemetry do
    handler = "pool-test-#{System.unique_integer([:positive])}"
    test_pid = self()

    :telemetry.attach_many(
      handler,
      [
        [:soniox_openai_bridge, :upstream_error],
        [:soniox_openai_bridge, :tts, :stream_limit_retry]
      ],
      fn event, measurements, metadata, _config ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp await_enqueued(pid) do
    receive do
      {:started, ^pid} -> :ok
    after
      2_000 -> flunk("task did not start")
    end

    wait_until(fn -> Process.info(pid, :status) == {:status, :waiting} end, 2_000)
  end

  defp await(fun), do: wait_until(fun, 2_000)

  defp wait_until(fun, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition was not met in time")

      true ->
        Process.sleep(5)
        do_wait_until(fun, deadline)
    end
  end
end

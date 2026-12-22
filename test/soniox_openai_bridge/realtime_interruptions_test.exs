defmodule SonioxOpenaiBridge.RealtimeInterruptionsTest do
  use ExUnit.Case, async: false

  alias SonioxOpenaiBridge.{Config, FakeOmnio, RealtimeClient}

  @app :soniox_openai_bridge
  @call_registry SonioxOpenaiBridge.Realtime.CallRegistry
  @bytes_per_second 48_000
  @time_tolerance_s 0.01

  setup do
    original_config = Application.fetch_env!(@app, Config)
    original_position_interval = Application.fetch_env!(@app, :position_interval_ms)

    on_exit(fn ->
      Application.put_env(@app, Config, original_config)
      Application.put_env(@app, :position_interval_ms, original_position_interval)
    end)

    :ok
  end

  describe "played position reports" do
    test "periodic positions are capped by bytes played and never lead wall clock" do
      Application.put_env(@app, :position_interval_ms, 20)
      {_client, omnio} = ready_call()

      started_at_ms = System.monotonic_time(:millisecond)
      pcm = :binary.copy(<<0>>, 2400)

      send(omnio, {:fake_send, output_start(0)})
      send(omnio, {:fake_send, output_audio(0, Base.encode64(pcm))})

      frames = collect_omnio_texts(omnio, 120)
      assert length(frames) >= 2

      for %{event: event, at_ms: at_ms} <- frames do
        assert event["type"] == "position"
        assert event["output_index"] == 0
        assert event["done"] == false
        assert is_number(event["played_s"])

        elapsed_s = (at_ms - started_at_ms) / 1000
        assert event["played_s"] <= elapsed_s + @time_tolerance_s
        assert event["played_s"] <= byte_size(pcm) / @bytes_per_second + @time_tolerance_s
      end

      last = List.last(frames)

      assert_in_delta last.event["played_s"],
                      byte_size(pcm) / @bytes_per_second,
                      @time_tolerance_s
    end

    test "conversation.item.truncate reports one final position and ignores repeats" do
      Application.put_env(@app, :position_interval_ms, 60_000)
      {client, omnio} = ready_call()

      send(omnio, {:fake_send, output_start(0)})
      [_created, added] = recv_client_events(client, 2)
      item_id = added["item"]["id"]

      truncate = %{
        "type" => "conversation.item.truncate",
        "item_id" => item_id,
        "content_index" => 0,
        "audio_end_ms" => 1234
      }

      assert :ok = RealtimeClient.send_event(client, truncate)

      frame = recv_omnio_json(omnio)
      assert frame["type"] == "position"
      assert frame["output_index"] == 0
      assert frame["done"] == true
      assert_in_delta frame["played_s"], 1.234, @time_tolerance_s

      assert :ok = RealtimeClient.send_event(client, truncate)

      frames = collect_omnio_texts(omnio, 150)
      refute Enum.any?(frames, fn %{event: event} -> event["done"] == true end)
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end
  end

  describe "Omnio agent_output_cancel" do
    test "yields a cancelled response.done and exactly one final played position" do
      Application.put_env(@app, :position_interval_ms, 20)
      {client, omnio} = ready_call()
      started_at_ms = System.monotonic_time(:millisecond)
      pcm = :binary.copy(<<0>>, 4800)

      send(omnio, {:fake_send, output_start(0)})
      [created, _added] = recv_client_events(client, 2)
      resp_id = created["response"]["id"]

      send(omnio, {:fake_send, output_audio(0, Base.encode64(pcm))})
      first_position = recv_omnio_json(omnio)
      assert first_position["type"] == "position"
      assert first_position["done"] == false

      send(
        omnio,
        {:fake_send, %{"type" => "agent_output_cancel", "output_index" => 0, "cause" => "user"}}
      )

      done = recv_client_event_of_type(client, "response.done")
      assert done["response"]["id"] == resp_id
      assert done["response"]["status"] == "cancelled"

      final = recv_omnio_json(omnio)
      final_at_ms = System.monotonic_time(:millisecond)

      assert final["type"] == "position"
      assert final["output_index"] == 0
      assert final["done"] == true
      assert is_number(final["played_s"])
      assert final["played_s"] >= first_position["played_s"] - @time_tolerance_s

      elapsed_s = (final_at_ms - started_at_ms) / 1000

      assert final["played_s"] <=
               min(byte_size(pcm) / @bytes_per_second, elapsed_s) + @time_tolerance_s

      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 150
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end
  end

  describe "client response.cancel" do
    test "during an active output sends stop_agent_output to Omnio" do
      Application.put_env(@app, :position_interval_ms, 60_000)
      {client, omnio} = ready_call()

      send(omnio, {:fake_send, output_start(0)})
      [_created, _added] = recv_client_events(client, 2)

      assert :ok = RealtimeClient.send_event(client, %{"type" => "response.cancel"})

      frame = recv_omnio_json(omnio)
      assert frame["type"] == "stop_agent_output"
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end

    test "with no active output sends nothing and does not close" do
      {client, omnio} = ready_call()

      assert :ok = RealtimeClient.send_event(client, %{"type" => "response.cancel"})

      refute_receive {:fake_omnio_websocket_frame, ^omnio, _opcode, _payload}, 200
      refute_receive {:realtime_client, ^client, {:text, _event}}, 200
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 200
    end

    test "after agent_output_end while buffered audio is still playing sends stop_agent_output" do
      Application.put_env(@app, :position_interval_ms, 20)
      {client, omnio} = ready_call()

      send(omnio, {:fake_send, output_start(0)})
      [created, _added] = recv_client_events(client, 2)

      send(omnio, {:fake_send, output_audio(0, Base.encode64(:binary.copy(<<0>>, 9600)))})
      send(omnio, {:fake_send, output_end(0)})

      done = recv_client_event_of_type(client, "response.done")
      assert done["response"]["id"] == created["response"]["id"]
      assert done["response"]["status"] == "completed"

      assert :ok = RealtimeClient.send_event(client, %{"type" => "response.cancel"})

      frame = recv_omnio_event_of_type(omnio, "stop_agent_output")
      assert frame["type"] == "stop_agent_output"
    end

    test "after buffered playback finishes sends nothing and does not close" do
      Application.put_env(@app, :position_interval_ms, 20)
      {client, omnio} = ready_call()

      send(omnio, {:fake_send, output_start(0)})
      [_created, _added] = recv_client_events(client, 2)

      send(omnio, {:fake_send, output_audio(0, Base.encode64(:binary.copy(<<0>>, 4800)))})
      send(omnio, {:fake_send, output_end(0)})

      done = recv_client_event_of_type(client, "response.done")
      assert done["response"]["status"] == "completed"

      frames = collect_omnio_texts(omnio, 250)

      assert Enum.any?(frames, fn %{event: event} ->
               event["type"] == "position" and event["done"] == true
             end)

      assert :ok = RealtimeClient.send_event(client, %{"type" => "response.cancel"})

      refute_receive {:fake_omnio_websocket_frame, ^omnio, _opcode, _payload}, 200
      refute_receive {:realtime_client, ^client, {:text, _event}}, 200
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 200
    end
  end

  describe "output end and late heard" do
    test "response.done arrives at end while positions continue until one final done true" do
      Application.put_env(@app, :position_interval_ms, 20)
      {client, omnio} = ready_call()
      started_at_ms = System.monotonic_time(:millisecond)
      pcm = :binary.copy(<<0>>, 4800)

      send(omnio, {:fake_send, output_start(0)})
      [created, added] = recv_client_events(client, 2)
      resp_id = created["response"]["id"]
      item_id = added["item"]["id"]

      send(omnio, {:fake_send, output_audio(0, Base.encode64(pcm))})
      send(omnio, {:fake_send, output_end(0)})

      done = recv_client_event_of_type(client, "response.done")
      assert done["response"]["id"] == resp_id
      assert done["response"]["status"] == "completed"

      frames = collect_omnio_texts(omnio, 250)

      assert Enum.all?(frames, fn %{event: event} ->
               event["type"] == "position" and event["output_index"] == 0
             end)

      for %{event: event, at_ms: at_ms} <- frames do
        assert event["played_s"] <= byte_size(pcm) / @bytes_per_second + @time_tolerance_s
        elapsed_s = (at_ms - started_at_ms) / 1000
        assert event["played_s"] <= elapsed_s + @time_tolerance_s
      end

      positions = Enum.map(frames, & &1.event)
      done_false = Enum.filter(positions, &(&1["done"] == false))
      done_true = Enum.filter(positions, &(&1["done"] == true))

      refute done_false == []
      assert [final] = done_true
      assert List.last(positions) == final
      assert final["done"] == true
      assert_in_delta final["played_s"], byte_size(pcm) / @bytes_per_second, @time_tolerance_s

      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 100

      send(
        omnio,
        {:fake_send, %{"type" => "agent_output_heard", "output_index" => 0, "text" => "hi"}}
      )

      truncated = recv_client_event_of_type(client, "conversation.item.truncated")
      assert truncated["item_id"] == item_id
    end
  end

  defp start_call do
    enable_realtime()
    _fake = start_fake_omnio()
    client = connect_client()

    assert_receive {:realtime_client, ^client, {:text, %{"type" => "session.created"}}}, 2_000
    assert_receive {:fake_omnio_websocket_connected, omnio}, 2_000

    {client, omnio}
  end

  defp ready_call do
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

  defp enable_realtime do
    config = Application.fetch_env!(@app, Config)
    Application.put_env(@app, Config, %{config | omnio_api_key: "test-omnio-key"})
    ensure_call_registry()
  end

  defp ensure_call_registry do
    if Process.whereis(@call_registry) == nil do
      start_supervised!({Registry, keys: :unique, name: @call_registry})
    end
  end

  defp start_fake_omnio do
    fake = FakeOmnio.start(owner: self())
    on_exit(fn -> FakeOmnio.stop(fake) end)
    fake
  end

  defp connect_client do
    case RealtimeClient.connect() do
      {:ok, client} ->
        on_exit(fn -> RealtimeClient.close(client) end)
        client

      {:error, reason} ->
        flunk("could not connect client: #{inspect(reason)}")
    end
  end

  defp output_start(output_index) do
    %{"type" => "agent_output_start", "output_index" => output_index}
  end

  defp output_audio(output_index, audio) do
    %{"type" => "agent_output_audio", "output_index" => output_index, "audio" => audio}
  end

  defp output_end(output_index) do
    %{"type" => "agent_output_end", "output_index" => output_index}
  end

  defp recv_client_event(client) do
    receive do
      {:realtime_client, ^client, {:text, event}} -> event
    after
      2_000 -> flunk("timed out waiting for a client event")
    end
  end

  defp recv_client_events(client, count) do
    Enum.map(1..count, fn _ -> recv_client_event(client) end)
  end

  defp recv_client_event_of_type(client, type) do
    deadline = System.monotonic_time(:millisecond) + 2_000
    recv_client_event_of_type(client, type, deadline)
  end

  defp recv_client_event_of_type(client, type, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:realtime_client, ^client, {:text, %{"type" => ^type} = event}} ->
        event

      {:realtime_client, ^client, {:text, _other}} ->
        recv_client_event_of_type(client, type, deadline)

      {:realtime_client, ^client, {:close, code, reason}} ->
        flunk("client closed with #{code}: #{inspect(reason)}")

      {:realtime_client, ^client, :closed} ->
        flunk("client disconnected")
    after
      remaining ->
        flunk("timed out waiting for client event #{type}")
    end
  end

  defp recv_omnio_event_of_type(omnio, type) do
    deadline = System.monotonic_time(:millisecond) + 2_000
    recv_omnio_event_of_type(omnio, type, deadline)
  end

  defp recv_omnio_event_of_type(omnio, type, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], payload} ->
        event = JSON.decode!(payload)

        if event["type"] == type do
          event
        else
          recv_omnio_event_of_type(omnio, type, deadline)
        end
    after
      remaining ->
        flunk("timed out waiting for Omnio event #{type}")
    end
  end

  defp recv_omnio_json(omnio) do
    omnio |> recv_omnio_text() |> JSON.decode!()
  end

  defp recv_omnio_text(omnio) do
    receive do
      {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], payload} -> payload
    after
      2_000 -> flunk("timed out waiting for an Omnio text frame")
    end
  end

  defp collect_omnio_texts(omnio, duration_ms) do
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

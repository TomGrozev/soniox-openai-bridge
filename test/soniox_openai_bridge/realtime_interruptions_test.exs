defmodule SonioxOpenaiBridge.RealtimeInterruptionsTest do
  use SonioxOpenaiBridge.RealtimeCase

  alias SonioxOpenaiBridge.RealtimeClient

  @app :soniox_openai_bridge
  @bytes_per_second 48_000
  @time_tolerance_s 0.01

  setup do
    original_position_interval = Application.fetch_env!(@app, :position_interval_ms)

    on_exit(fn ->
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
end

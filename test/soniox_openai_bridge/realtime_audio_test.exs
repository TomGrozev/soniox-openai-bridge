defmodule SonioxOpenaiBridge.RealtimeAudioTest do
  use SonioxOpenaiBridge.RealtimeCase

  alias SonioxOpenaiBridge.RealtimeClient

  defp chat_context_event(text) do
    %{
      "type" => "conversation.item.create",
      "item" => %{
        "id" => "chat_context_1",
        "type" => "message",
        "role" => "system",
        "content" => [%{"type" => "input_text", "text" => text}]
      }
    }
  end

  defp recv_omnio_texts(omnio, count) do
    Enum.map(1..count, fn _ -> recv_omnio_json(omnio) end)
  end

  describe "client audio append" do
    test "a 100 KB append reaches Omnio as several even binary frames under 65,536 bytes" do
      {client, omnio} = ready_call()
      pcm = :binary.copy(<<1, 2, 3, 4>>, 25_000)
      assert byte_size(pcm) == 100_000

      assert :ok = RealtimeClient.send_event(client, append_event(pcm))

      frames = recv_binary_frames_until_total(omnio, byte_size(pcm))

      assert length(frames) > 1
      assert Enum.all?(frames, &(rem(byte_size(&1), 2) == 0))
      assert Enum.all?(frames, &(byte_size(&1) < 65_536))
      assert IO.iodata_to_binary(frames) == pcm
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], _extra}, 150
    end

    test "a 65,534 byte append reaches Omnio as one binary frame" do
      {client, omnio} = ready_call()
      pcm = :binary.copy(<<5, 6>>, div(65_534, 2))
      assert byte_size(pcm) == 65_534

      assert :ok = RealtimeClient.send_event(client, append_event(pcm))

      assert recv_binary_frame(omnio) == pcm
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], _extra}, 150
    end

    test "a 65,536 byte append reaches Omnio as 65,534 bytes then 2 bytes" do
      {client, omnio} = ready_call()
      pcm = :binary.copy(<<7, 8>>, 32_768)
      assert byte_size(pcm) == 65_536

      assert :ok = RealtimeClient.send_event(client, append_event(pcm))

      first = recv_binary_frame(omnio)
      second = recv_binary_frame(omnio)

      assert byte_size(first) == 65_534
      assert byte_size(second) == 2
      assert first <> second == pcm
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], _extra}, 150
    end

    test "an append with an odd trailing byte drops that byte before sending to Omnio" do
      {client, omnio} = ready_call()

      assert :ok = RealtimeClient.send_event(client, append_event(<<1, 2, 3, 4, 5>>))

      assert recv_binary_frame(omnio) == <<1, 2, 3, 4>>
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], _extra}, 150
    end

    test "non-string audio returns one non-fatal error and later audio still reaches Omnio" do
      {client, omnio} = ready_call()

      assert :ok =
               RealtimeClient.send_event(client, %{
                 "type" => "input_audio_buffer.append",
                 "audio" => 123
               })

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
      assert error["error"]["code"] == "invalid_audio"
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], _invalid}, 150

      pcm = <<13, 14>>
      assert :ok = RealtimeClient.send_event(client, append_event(pcm))
      assert recv_binary_frame(omnio) == pcm
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end

    test "invalid base64 returns one non-fatal error and later audio still reaches Omnio" do
      {client, omnio} = ready_call()

      assert :ok =
               RealtimeClient.send_event(client, %{
                 "type" => "input_audio_buffer.append",
                 "audio" => "not base64!!"
               })

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
      assert error["error"]["code"] == "invalid_audio"
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :binary], _invalid}, 150

      pcm = <<9, 10, 11, 12>>
      assert :ok = RealtimeClient.send_event(client, append_event(pcm))
      assert recv_binary_frame(omnio) == pcm

      refute_receive {:realtime_client, ^client, {:text, %{"type" => "error"}}}, 150
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end
  end

  describe "Omnio output audio" do
    test "each audio frame is one delta between response.created and response.done" do
      {client, omnio} = ready_call()
      send(omnio, {:fake_send, output_start(0)})

      [created, added] = recv_client_events(client, 2)
      assert created["type"] == "response.created"
      assert added["type"] == "response.output_item.added"

      resp_id = created["response"]["id"]
      item_id = added["item"]["id"]
      assert String.starts_with?(resp_id, "resp_")
      assert String.starts_with?(item_id, "item_")
      assert added["response_id"] == resp_id
      assert added["output_index"] == 0
      assert added["item"]["type"] == "message"
      assert added["item"]["role"] == "assistant"
      assert added["item"]["status"] == "in_progress"

      first_audio = Base.encode64(<<1, 2, 3, 4>>)
      second_audio = Base.encode64(<<5, 6>>)

      send(omnio, {:fake_send, output_audio(0, first_audio)})
      assert_audio_delta(recv_client_event(client), resp_id, item_id, first_audio)

      send(omnio, {:fake_send, output_audio(0, second_audio)})
      assert_audio_delta(recv_client_event(client), resp_id, item_id, second_audio)

      send(omnio, {:fake_send, output_end(0)})

      [audio_done, item_done, response_done] = recv_client_events(client, 3)
      assert_audio_done(audio_done, resp_id, item_id)
      assert_item_done(item_done, resp_id, item_id)
      assert_response_done(response_done, resp_id)
      refute_receive {:realtime_client, ^client, {:text, _extra}}, 150
    end

    test "an empty audio frame still produces one delta" do
      {client, omnio} = ready_call()
      send(omnio, {:fake_send, output_start(0)})

      [created, added] = recv_client_events(client, 2)
      resp_id = created["response"]["id"]
      item_id = added["item"]["id"]

      send(omnio, {:fake_send, output_audio(0, "")})
      assert_audio_delta(recv_client_event(client), resp_id, item_id, "")

      send(omnio, {:fake_send, output_end(0)})

      [audio_done, item_done, response_done] = recv_client_events(client, 3)
      assert_audio_done(audio_done, resp_id, item_id)
      assert_item_done(item_done, resp_id, item_id)
      assert_response_done(response_done, resp_id)
    end
  end

  describe "Omnio output transcript" do
    test "agent_output_text and agent_output_text_end produce transcript delta and done" do
      {client, omnio} = ready_call()
      send(omnio, {:fake_send, output_start(0)})

      [created, added] = recv_client_events(client, 2)
      resp_id = created["response"]["id"]
      item_id = added["item"]["id"]

      send(
        omnio,
        {:fake_send,
         %{"type" => "agent_output_text", "output_index" => 0, "text" => "Hello there"}}
      )

      delta = recv_client_event(client)
      assert delta["type"] == "response.output_audio_transcript.delta"
      assert delta["response_id"] == resp_id
      assert delta["item_id"] == item_id
      assert delta["output_index"] == 0
      assert delta["content_index"] == 0
      assert delta["delta"] == "Hello there"

      send(
        omnio,
        {:fake_send,
         %{"type" => "agent_output_text_end", "output_index" => 0, "text" => "Hello there"}}
      )

      done = recv_client_event(client)
      assert done["type"] == "response.output_audio_transcript.done"
      assert done["response_id"] == resp_id
      assert done["item_id"] == item_id
      assert done["output_index"] == 0
      assert done["content_index"] == 0
      assert done["transcript"] == "Hello there"

      send(omnio, {:fake_send, output_end(0)})

      [audio_done, item_done, response_done] = recv_client_events(client, 3)
      assert_audio_done(audio_done, resp_id, item_id)
      assert_item_done(item_done, resp_id, item_id)
      assert_response_done(response_done, resp_id)
    end
  end

  describe "Omnio user input" do
    test "user_input yields committed and completed with the same item_id" do
      {client, omnio} = ready_call()

      send(omnio, {:fake_send, %{"type" => "user_input", "text" => "book a table"}})

      [committed, completed] = recv_client_events(client, 2)

      assert committed["type"] == "input_audio_buffer.committed"
      item_id = committed["item_id"]
      assert String.starts_with?(item_id, "item_")
      assert committed["previous_item_id"] == nil

      assert completed["type"] == "conversation.item.input_audio_transcription.completed"
      assert completed["item_id"] == item_id
      assert completed["content_index"] == 0
      assert completed["transcript"] == "book a table"
    end

    test "a second user_input starts a new item" do
      {client, omnio} = ready_call()

      send(omnio, {:fake_send, %{"type" => "user_input", "text" => "first"}})
      [first_committed | _] = recv_client_events(client, 2)

      send(omnio, {:fake_send, %{"type" => "user_input", "text" => "second"}})
      [second_committed | _] = recv_client_events(client, 2)

      refute second_committed["item_id"] == first_committed["item_id"]
    end

    test "user_hearing snapshots yield speech_started, then retract emits stopped, committed and empty completed" do
      {client, omnio} = ready_call()

      send(
        omnio,
        {:fake_send, %{"type" => "user_hearing", "final" => "", "nonfinal" => "Hel"}}
      )

      started = recv_client_event(client)
      assert started["type"] == "input_audio_buffer.speech_started"
      item_id = started["item_id"]
      assert String.starts_with?(item_id, "item_")
      assert started["audio_start_ms"] == 0
      refute_receive {:realtime_client, ^client, {:text, _extra}}, 150

      send(
        omnio,
        {:fake_send, %{"type" => "user_hearing", "final" => "Hel", "nonfinal" => "lo"}}
      )

      refute_receive {:realtime_client, ^client, {:text, _extra}}, 150

      send(
        omnio,
        {:fake_send, %{"type" => "user_hearing", "final" => "", "nonfinal" => ""}}
      )

      [stopped, committed, completed] = recv_client_events(client, 3)
      assert stopped["type"] == "input_audio_buffer.speech_stopped"
      assert stopped["item_id"] == item_id
      assert stopped["audio_end_ms"] == 0
      assert committed["type"] == "input_audio_buffer.committed"
      assert committed["item_id"] == item_id
      assert committed["previous_item_id"] == nil
      assert completed["type"] == "conversation.item.input_audio_transcription.completed"
      assert completed["item_id"] == item_id
      assert completed["content_index"] == 0
      assert completed["transcript"] == ""
      refute_receive {:realtime_client, ^client, {:text, _extra}}, 150

      send(
        omnio,
        {:fake_send, %{"type" => "user_hearing", "final" => "", "nonfinal" => ""}}
      )

      refute_receive {:realtime_client, ^client, {:text, _extra}}, 150

      send(
        omnio,
        {:fake_send, %{"type" => "user_hearing", "final" => "", "nonfinal" => "Next"}}
      )

      restarted = recv_client_event(client)
      assert restarted["type"] == "input_audio_buffer.speech_started"
      refute restarted["item_id"] == item_id
    end

    test "user_input after non-empty user_hearing yields speech_stopped then committed and completed" do
      {client, omnio} = ready_call()

      send(
        omnio,
        {:fake_send, %{"type" => "user_hearing", "final" => "", "nonfinal" => "Hel"}}
      )

      started = recv_client_event(client)
      assert started["type"] == "input_audio_buffer.speech_started"
      item_id = started["item_id"]
      assert String.starts_with?(item_id, "item_")

      send(omnio, {:fake_send, %{"type" => "user_input", "text" => "Hello"}})

      [stopped, committed, completed] = recv_client_events(client, 3)

      assert stopped["type"] == "input_audio_buffer.speech_stopped"
      assert stopped["item_id"] == item_id
      assert stopped["audio_end_ms"] == 0

      assert committed["type"] == "input_audio_buffer.committed"
      assert committed["item_id"] == item_id
      assert committed["previous_item_id"] == nil

      assert completed["type"] == "conversation.item.input_audio_transcription.completed"
      assert completed["item_id"] == item_id
      assert completed["content_index"] == 0
      assert completed["transcript"] == "Hello"
    end
  end

  describe "Omnio chat context" do
    test "system snapshots become state chunks, unchanged snapshots send nothing, and removals clear chunks" do
      {client, omnio} = ready_call()

      first_text = String.duplicate("a", 4_001)

      assert :ok =
               RealtimeClient.send_event(client, chat_context_event(first_text))

      [first_chunk, second_chunk] = recv_omnio_texts(omnio, 2)

      assert first_chunk == %{
               "type" => "state",
               "name" => "chat_context_1",
               "content" => String.duplicate("a", 4_000)
             }

      assert second_chunk == %{
               "type" => "state",
               "name" => "chat_context_2",
               "content" => "a"
             }

      assert :ok =
               RealtimeClient.send_event(client, chat_context_event(first_text))

      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _unchanged}, 150

      assert :ok =
               RealtimeClient.send_event(client, %{
                 "type" => "conversation.item.delete",
                 "item_id" => "chat_context_0"
               })

      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _delete}, 150

      assert :ok =
               RealtimeClient.send_event(client, chat_context_event("short history"))

      [updated, cleared] = recv_omnio_texts(omnio, 2)

      assert updated == %{
               "type" => "state",
               "name" => "chat_context_1",
               "content" => "short history"
             }

      assert cleared == %{"type" => "state", "name" => "chat_context_2", "content" => nil}
    end
  end

  describe "session.update format" do
    test "audio/pcmu returns one error and later appended audio still flows as PCM16" do
      {client, omnio} = start_call()

      bad_session = %{
        "instructions" => "Hello",
        "tools" => [],
        "audio" => %{
          "input" => %{"format" => %{"type" => "audio/pcmu"}},
          "output" => %{"format" => %{"type" => "audio/pcmu"}}
        }
      }

      assert :ok =
               RealtimeClient.send_event(client, %{
                 "type" => "session.update",
                 "session" => bad_session
               })

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
      assert error["error"]["code"] == "unsupported_audio_format"
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _create}, 200

      pcm = <<1, 2, 3, 4>>
      assert :ok = RealtimeClient.send_event(client, append_event(pcm))

      create = JSON.decode!(recv_omnio_text(omnio))
      assert create["type"] == "create"
      assert create["input_audio_format"] == "pcm_s16le"
      assert create["output_audio_format"] == "pcm_s16le"
      assert create["input_sample_rate"] == 24_000
      assert create["output_sample_rate"] == 24_000
      assert recv_binary_frame(omnio) == pcm

      send(omnio, {:fake_send, %{"type" => "interaction_ready"}})
      updated = recv_client_event_of_type(client, "session.updated")

      assert updated["session"]["audio"]["input"]["format"] ==
               %{"type" => "audio/pcm", "rate" => 24_000}

      assert updated["session"]["audio"]["output"]["format"] ==
               %{"type" => "audio/pcm", "rate" => 24_000}

      more_pcm = <<5, 6>>
      assert :ok = RealtimeClient.send_event(client, append_event(more_pcm))
      assert recv_binary_frame(omnio) == more_pcm
      refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _second_create}, 150

      refute_receive {:realtime_client, ^client, {:text, %{"type" => "error"}}}, 150
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end
  end

  describe "client events with no direct reply" do
    test "response.create is acknowledged without Omnio traffic; other ignored events send nothing" do
      {client, omnio} = ready_call()

      events = [
        %{"type" => "response.create"},
        %{
          "type" => "response.create",
          "response" => %{
            "metadata" => %{"status" => "working"},
            "tools" => [],
            "tool_choice" => "none"
          }
        },
        %{"type" => "input_audio_buffer.commit"},
        %{"type" => "input_audio_buffer.clear"},
        %{
          "type" => "conversation.item.create",
          "item" => %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_text", "text" => "hello"}]
          }
        }
      ]

      assert :ok = RealtimeClient.send_batch(client, events)

      acknowledgements = recv_client_events(client, 4)

      assert Enum.map(acknowledgements, & &1["type"]) == [
               "response.created",
               "response.done",
               "response.created",
               "response.done"
             ]

      assert Enum.all?(acknowledgements, &(not Map.has_key?(&1["response"], "metadata")))
      refute_receive {:fake_omnio_websocket_frame, ^omnio, _opcode, _payload}, 200
      refute_receive {:realtime_client, ^client, {:text, _event}}, 150

      pcm = <<1, 2>>
      assert :ok = RealtimeClient.send_event(client, append_event(pcm))
      assert recv_binary_frame(omnio) == pcm

      send(omnio, {:fake_send, output_start(0)})
      [created, _added] = recv_client_events(client, 2)
      assert created["response"]["metadata"] == %{"status" => "working"}
    end
  end

  describe "backpressure and Omnio send failure" do
    test "outbound Omnio audio events over 512 KiB send one error and close 1000" do
      {client, omnio} = ready_call()
      send(omnio, {:fake_send, output_start(0)})

      [created, added] = recv_client_events(client, 2)
      resp_id = created["response"]["id"]
      item_id = added["item"]["id"]
      assert String.starts_with?(resp_id, "resp_")
      assert String.starts_with?(item_id, "item_")

      audio = Base.encode64(:binary.copy(<<1, 2>>, 250_000))
      assert byte_size(audio) > 512 * 1024

      send(omnio, {:fake_send, output_audio(0, audio)})

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
      assert error["error"]["code"] == "client_backlog_exceeded"
      assert_receive {:realtime_client, ^client, {:close, 1000, _reason}}, 2_000
      refute_receive {:realtime_client, ^client, {:text, _another}}, 200
    end

    test "a burst of small Omnio audio frames is delivered without closing" do
      {client, omnio} = ready_call()
      send(omnio, {:fake_send, output_start(0)})

      [created, added] = recv_client_events(client, 2)
      resp_id = created["response"]["id"]
      item_id = added["item"]["id"]

      frames =
        for index <- 1..40 do
          pcm = :binary.copy(<<index>>, 2_000)
          audio = Base.encode64(pcm)
          send(omnio, {:fake_send, output_audio(0, audio)})
          audio
        end

      for expected <- frames do
        delta = recv_client_event(client)
        assert delta["type"] == "response.output_audio.delta"
        assert delta["response_id"] == resp_id
        assert delta["item_id"] == item_id
        assert delta["output_index"] == 0
        assert delta["content_index"] == 0
        assert delta["delta"] == expected
      end

      refute_receive {:realtime_client, ^client, {:text, %{"type" => "error"}}}, 150
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150
    end

    test "unknown output_index is ignored without crashing or closing" do
      {client, omnio} = ready_call()

      send(
        omnio,
        {:fake_send, %{"type" => "agent_output_text", "output_index" => 99, "text" => "nope"}}
      )

      send(omnio, {:fake_send, output_audio(99, Base.encode64(<<1, 2>>))})
      send(omnio, {:fake_send, output_end(99)})

      refute_receive {:realtime_client, ^client, {:text, _event}}, 200
      refute_receive {:realtime_client, ^client, {:close, _, _}}, 150

      send(omnio, {:fake_send, output_start(0)})
      [created, added] = recv_client_events(client, 2)
      assert created["type"] == "response.created"
      assert added["type"] == "response.output_item.added"
    end

    test "an Omnio send failure during append sends one error and closes" do
      {client, omnio} = ready_call()

      # Closing the upstream socket while the client appends races a failed send
      # against Omnio's close notification; both must end in one error and close.
      send(omnio, {:fake_close, 1000, "bye"})

      try do
        RealtimeClient.send_event(client, append_event(<<1, 2, 3, 4>>))
      catch
        :exit, _reason -> :ok
      end

      assert_receive {:realtime_client, ^client, {:text, %{"type" => "error"} = error}}, 2_000
      assert error["error"]["code"] in ["omnio_send_failed", "omnio_closed"]
      assert_receive {:realtime_client, ^client, {:close, 1000, _reason}}, 2_000
      refute_receive {:realtime_client, ^client, {:text, _another}}, 200
    end
  end

  defp assert_audio_delta(delta, resp_id, item_id, expected_audio) do
    assert delta["type"] == "response.output_audio.delta"
    assert delta["response_id"] == resp_id
    assert delta["item_id"] == item_id
    assert delta["output_index"] == 0
    assert delta["content_index"] == 0
    assert delta["delta"] == expected_audio
  end

  defp assert_audio_done(done, resp_id, item_id) do
    assert done["type"] == "response.output_audio.done"
    assert done["response_id"] == resp_id
    assert done["item_id"] == item_id
    assert done["output_index"] == 0
    assert done["content_index"] == 0
  end

  defp assert_item_done(done, resp_id, item_id) do
    assert done["type"] == "response.output_item.done"
    assert done["response_id"] == resp_id
    assert done["output_index"] == 0
    assert done["item"]["id"] == item_id
    assert done["item"]["type"] == "message"
    assert done["item"]["role"] == "assistant"
    assert done["item"]["status"] == "completed"
  end

  defp assert_response_done(done, resp_id) do
    assert done["type"] == "response.done"
    assert done["response"]["id"] == resp_id
    assert done["response"]["status"] == "completed"
    assert done["response"]["output"] == []
  end
end

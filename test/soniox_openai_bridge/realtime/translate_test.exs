defmodule SonioxOpenaiBridge.Realtime.TranslateTest do
  use ExUnit.Case, async: true

  alias SonioxOpenaiBridge.Realtime.Translate

  @cut_note "\n\n[answer cut: exceeded 65,536 bytes]"

  defp output_event(status, answer) do
    %{
      "type" => "conversation.item.create",
      "item" => %{
        "type" => "function_call_output",
        "call_id" => "call_1",
        "output" => JSON.encode!(%{"status" => status, "answer" => answer})
      }
    }
  end

  describe "append_audio/1" do
    test "decodes base64 audio into even frames under 65,536 bytes" do
      pcm = for(n <- 1..100_000, do: rem(n, 256)) |> :erlang.list_to_binary()
      event = %{"type" => "input_audio_buffer.append", "audio" => Base.encode64(pcm)}

      assert {:ok, frames} = Translate.append_audio(event)
      assert length(frames) > 1
      assert Enum.all?(frames, &(rem(byte_size(&1), 2) == 0))
      assert Enum.all?(frames, &(byte_size(&1) < 65_536))
      assert IO.iodata_to_binary(frames) == pcm
    end

    test "splits exactly at the 65,534 byte boundary" do
      pcm = :binary.copy(<<1, 2>>, div(65_534, 2))
      event = %{"audio" => Base.encode64(pcm)}

      assert {:ok, [frame]} = Translate.append_audio(event)
      assert byte_size(frame) == 65_534
      assert frame == pcm
    end

    test "splits 65,536 bytes into 65,534 and 2" do
      pcm = :binary.copy(<<3, 4>>, 32_768)
      event = %{"audio" => Base.encode64(pcm)}

      assert {:ok, [first, second]} = Translate.append_audio(event)
      assert byte_size(first) == 65_534
      assert byte_size(second) == 2
      assert second == binary_part(pcm, 65_534, 2)
    end

    test "drops a trailing odd byte" do
      pcm = <<1, 2, 3, 4, 5>>
      event = %{"audio" => Base.encode64(pcm)}

      assert {:ok, [frame]} = Translate.append_audio(event)
      assert frame == <<1, 2, 3, 4>>
    end

    test "returns no frames for empty or missing audio" do
      assert {:ok, []} = Translate.append_audio(%{"audio" => ""})
      assert {:ok, []} = Translate.append_audio(%{"type" => "input_audio_buffer.append"})
    end

    test "returns an error event for invalid base64" do
      assert {:error, error} = Translate.append_audio(%{"audio" => "not base64!!"})
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_audio"
    end

    test "returns an error event when audio is not a string" do
      assert {:error, error} = Translate.append_audio(%{"audio" => 123})
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_audio"
    end
  end

  describe "user_hearing/2" do
    test "emits speech_started on the first non-empty snapshot only" do
      message = %{"final" => "Hello", "nonfinal" => " there"}

      assert Translate.user_hearing(message, item_id: "item_1") == [
               %{
                 "type" => "input_audio_buffer.speech_started",
                 "item_id" => "item_1",
                 "audio_start_ms" => 0
               }
             ]
    end

    test "emits speech_started when only nonfinal text is non-empty" do
      message = %{"final" => "", "nonfinal" => "Hi"}

      assert Translate.user_hearing(message, item_id: "item_1") == [
               %{
                 "type" => "input_audio_buffer.speech_started",
                 "item_id" => "item_1",
                 "audio_start_ms" => 0
               }
             ]
    end

    test "emits nothing for a non-empty snapshot when already started" do
      message = %{"final" => "Hello", "nonfinal" => " there"}

      assert Translate.user_hearing(message, item_id: "item_1", started?: true) == []
    end

    test "emits speech_stopped, committed and empty completed when text is empty and started" do
      assert Translate.user_hearing(%{}, item_id: "item_1", started?: true) == [
               %{
                 "type" => "input_audio_buffer.speech_stopped",
                 "item_id" => "item_1",
                 "audio_end_ms" => 0
               },
               %{
                 "type" => "input_audio_buffer.committed",
                 "item_id" => "item_1",
                 "previous_item_id" => nil
               },
               %{
                 "type" => "conversation.item.input_audio_transcription.completed",
                 "item_id" => "item_1",
                 "content_index" => 0,
                 "transcript" => ""
               }
             ]
    end

    test "emits nothing when text is empty and not started" do
      assert Translate.user_hearing(%{}, item_id: "item_1") == []
    end
  end

  describe "chat_context_text/1" do
    test "extracts text from a system message content list" do
      item = %{
        "role" => "system",
        "content" => [
          %{"type" => "input_text", "text" => "one "},
          %{"type" => "input_text", "text" => "two"}
        ]
      }

      assert Translate.chat_context_text(item) == {:ok, "one two"}
    end

    test "accepts string content and rejects empty or non-system items" do
      assert Translate.chat_context_text(%{"role" => "system", "content" => "history"}) ==
               {:ok, "history"}

      assert Translate.chat_context_text(%{
               "role" => "system",
               "content" => [%{"type" => "input_text", "text" => "  "}]
             }) == :error

      assert Translate.chat_context_text(%{"role" => "user", "content" => "hello"}) == :error
    end
  end

  describe "chat_context_state_updates/2" do
    test "splits on UTF-8 codepoint boundaries at 4,000 bytes" do
      text = String.duplicate("é", 2_001)

      assert {updates, chunks} = Translate.chat_context_state_updates(text)
      assert chunks == [String.duplicate("é", 2_000), "é"]
      assert Enum.map(updates, & &1["name"]) == ["chat_context_1", "chat_context_2"]
      assert Enum.all?(updates, &(&1["type"] == "state"))
      assert Enum.all?(chunks, &(String.valid?(&1) and byte_size(&1) <= 4_000))
    end

    test "sends only changed chunks and clears removed names" do
      previous = ["first", "second", "third"]

      assert {updates, chunks} =
               Translate.chat_context_state_updates("first changed\nsecond", previous)

      assert chunks == ["first changed\nsecond"]

      assert updates == [
               %{
                 "type" => "state",
                 "name" => "chat_context_1",
                 "content" => "first changed\nsecond"
               },
               %{"type" => "state", "name" => "chat_context_2", "content" => nil},
               %{"type" => "state", "name" => "chat_context_3", "content" => nil}
             ]

      assert {[], ["same"]} = Translate.chat_context_state_updates("same", ["same"])
    end

    test "caps snapshots at 32 state names" do
      text = String.duplicate("a", 4_000 * 33)

      assert {updates, chunks} = Translate.chat_context_state_updates(text)
      assert length(updates) == 32
      assert length(chunks) == 32
      assert List.last(updates)["name"] == "chat_context_32"
    end
  end

  describe "user_input/3" do
    test "emits committed then transcription completed" do
      assert Translate.user_input(%{"text" => "Hello"}, "item_3") == [
               %{
                 "type" => "input_audio_buffer.committed",
                 "item_id" => "item_3",
                 "previous_item_id" => nil
               },
               %{
                 "type" => "conversation.item.input_audio_transcription.completed",
                 "item_id" => "item_3",
                 "content_index" => 0,
                 "transcript" => "Hello"
               }
             ]
    end

    test "emits speech_stopped first when started" do
      assert Translate.user_input(%{"text" => "Hello"}, "item_3", true) == [
               %{
                 "type" => "input_audio_buffer.speech_stopped",
                 "item_id" => "item_3",
                 "audio_end_ms" => 0
               },
               %{
                 "type" => "input_audio_buffer.committed",
                 "item_id" => "item_3",
                 "previous_item_id" => nil
               },
               %{
                 "type" => "conversation.item.input_audio_transcription.completed",
                 "item_id" => "item_3",
                 "content_index" => 0,
                 "transcript" => "Hello"
               }
             ]
    end

    test "defaults a missing transcript to an empty string" do
      assert [_committed, completed] = Translate.user_input(%{}, "item_3")
      assert completed["transcript"] == ""
    end
  end

  describe "output_started/3" do
    test "emits response.created then one assistant message item" do
      assert Translate.output_started(%{}, "resp_1", "item_2") == [
               %{
                 "type" => "response.created",
                 "response" => %{
                   "id" => "resp_1",
                   "object" => "realtime.response",
                   "status" => "in_progress",
                   "output" => []
                 }
               },
               %{
                 "type" => "response.output_item.added",
                 "response_id" => "resp_1",
                 "output_index" => 0,
                 "item" => %{
                   "id" => "item_2",
                   "object" => "realtime.item",
                   "type" => "message",
                   "status" => "in_progress",
                   "role" => "assistant",
                   "content" => []
                 }
               }
             ]
    end
  end

  describe "output_text/3" do
    test "emits one transcript delta with the message text" do
      assert Translate.output_text(%{"text" => "Hi"}, "resp_1", "item_2") == [
               %{
                 "type" => "response.output_audio_transcript.delta",
                 "response_id" => "resp_1",
                 "item_id" => "item_2",
                 "output_index" => 0,
                 "content_index" => 0,
                 "delta" => "Hi"
               }
             ]
    end

    test "defaults missing text to an empty delta" do
      assert [delta] = Translate.output_text(%{}, "resp_1", "item_2")
      assert delta["delta"] == ""
    end
  end

  describe "output_text_end/3" do
    test "emits transcript done with the full text" do
      assert Translate.output_text_end(%{"text" => "Hello"}, "resp_1", "item_2") == [
               %{
                 "type" => "response.output_audio_transcript.done",
                 "response_id" => "resp_1",
                 "item_id" => "item_2",
                 "output_index" => 0,
                 "content_index" => 0,
                 "transcript" => "Hello"
               }
             ]
    end

    test "defaults missing text to an empty transcript" do
      assert [done] = Translate.output_text_end(%{}, "resp_1", "item_2")
      assert done["transcript"] == ""
    end
  end

  describe "output_audio/3" do
    test "emits exactly one audio delta per frame" do
      assert Translate.output_audio(%{"audio" => "AAAA"}, "resp_1", "item_2") == [
               %{
                 "type" => "response.output_audio.delta",
                 "response_id" => "resp_1",
                 "item_id" => "item_2",
                 "output_index" => 0,
                 "content_index" => 0,
                 "delta" => "AAAA"
               }
             ]
    end

    test "emits one empty delta even when audio is missing" do
      assert [delta] = Translate.output_audio(%{}, "resp_1", "item_2")
      assert delta["type"] == "response.output_audio.delta"
      assert delta["delta"] == ""
    end
  end

  describe "output_heard/3" do
    test "emits conversation.item.truncated for the output item" do
      message = %{
        "type" => "agent_output_heard",
        "output_index" => 2,
        "text" => "Hello"
      }

      assert Translate.output_heard(message, "resp_1", "item_2") == [
               %{
                 "type" => "conversation.item.truncated",
                 "item_id" => "item_2",
                 "content_index" => 0,
                 "audio_end_ms" => 0
               }
             ]
    end

    test "uses the provided audio_end_ms" do
      message = %{
        "type" => "agent_output_heard",
        "output_index" => 2,
        "text" => "Hello",
        "audio_end_ms" => 1250
      }

      assert Translate.output_heard(message, "resp_1", "item_2") == [
               %{
                 "type" => "conversation.item.truncated",
                 "item_id" => "item_2",
                 "content_index" => 0,
                 "audio_end_ms" => 1250
               }
             ]
    end

    test "defaults audio_end_ms to 0 when missing or negative" do
      assert Translate.output_heard(%{}, "resp_1", "item_2") == [
               %{
                 "type" => "conversation.item.truncated",
                 "item_id" => "item_2",
                 "content_index" => 0,
                 "audio_end_ms" => 0
               }
             ]

      assert [event] = Translate.output_heard(%{"audio_end_ms" => -5}, "resp_1", "item_2")
      assert event["audio_end_ms"] == 0
    end
  end

  describe "output_cancelled/3" do
    test "emits response.done with status cancelled" do
      message = %{"type" => "agent_output_cancel", "output_index" => 2, "cause" => "app"}

      assert Translate.output_cancelled(message, "resp_1", "item_2") == [
               %{
                 "type" => "response.done",
                 "response" => %{"id" => "resp_1", "status" => "cancelled", "output" => []}
               }
             ]
    end

    test "ignores a message missing its fields" do
      assert Translate.output_cancelled(%{}, "resp_1", "item_2") == [
               %{
                 "type" => "response.done",
                 "response" => %{"id" => "resp_1", "status" => "cancelled", "output" => []}
               }
             ]
    end
  end

  describe "cancel_response/0" do
    test "maps to Omnio stop_agent_output" do
      assert Translate.cancel_response() == %{"type" => "stop_agent_output"}
    end
  end

  describe "truncate/2" do
    test "maps audio_end_ms to a final played position" do
      event = %{"type" => "conversation.item.truncate", "audio_end_ms" => 1500}

      assert Translate.truncate(event, 2) ==
               {:ok,
                %{
                  "type" => "position",
                  "output_index" => 2,
                  "played_s" => 1.5,
                  "done" => true
                }}
    end

    test "accepts a float audio_end_ms and zero" do
      assert Translate.truncate(%{"audio_end_ms" => 1750.0}, 0) ==
               {:ok,
                %{"type" => "position", "output_index" => 0, "played_s" => 1.75, "done" => true}}

      assert Translate.truncate(%{"audio_end_ms" => 0}, 1) ==
               {:ok,
                %{"type" => "position", "output_index" => 1, "played_s" => 0.0, "done" => true}}
    end

    test "returns an error event when audio_end_ms is missing" do
      assert {:error, error} = Translate.truncate(%{"type" => "conversation.item.truncate"}, 0)
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_truncate"
    end

    test "returns an error event when audio_end_ms is not a number" do
      assert {:error, error} = Translate.truncate(%{"audio_end_ms" => "1500"}, 0)
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_truncate"
    end

    test "returns an error event when audio_end_ms is negative" do
      assert {:error, error} = Translate.truncate(%{"audio_end_ms" => -1}, 0)
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_truncate"

      assert {:error, error} = Translate.truncate(%{"audio_end_ms" => -0.5}, 0)
      assert error["error"]["code"] == "invalid_truncate"
    end
  end

  describe "played_position/3" do
    test "builds an Omnio position report" do
      assert Translate.played_position(2, 1.25, false) == %{
               "type" => "position",
               "output_index" => 2,
               "played_s" => 1.25,
               "done" => false
             }
    end

    test "marks the final position as done" do
      assert Translate.played_position(0, 3, true) == %{
               "type" => "position",
               "output_index" => 0,
               "played_s" => 3,
               "done" => true
             }
    end
  end

  describe "validate_session_update/1" do
    test "rejects a non-map session with invalid_session_update" do
      assert {:error, error} = Translate.validate_session_update(%{"session" => "not a map"})
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_session_update"
    end

    test "accepts PCM16 formats" do
      format = %{"type" => "audio/pcm", "rate" => 24_000}

      assert :ok =
               Translate.validate_session_update(%{
                 "session" => %{
                   "audio" => %{
                     "input" => %{"format" => format},
                     "output" => %{"format" => format}
                   }
                 }
               })
    end
  end

  describe "pcm16_session_update/1" do
    test "normalizes formats and keeps other session fields" do
      event = %{
        "type" => "session.update",
        "session" => %{
          "instructions" => "Hello",
          "tools" => [],
          "audio" => %{
            "input" => %{"format" => %{"type" => "audio/pcmu"}},
            "output" => %{
              "format" => %{"type" => "audio/pcmu"},
              "voice" => "Emma"
            }
          }
        }
      }

      updated = Translate.pcm16_session_update(event)
      format = %{"type" => "audio/pcm", "rate" => 24_000}

      assert updated["session"]["instructions"] == "Hello"
      assert updated["session"]["audio"]["input"]["format"] == format
      assert updated["session"]["audio"]["output"]["format"] == format
      assert updated["session"]["audio"]["output"]["voice"] == "Emma"
    end
  end

  describe "function_call_output/1" do
    test "maps a completed output from the full conversation.item.create event" do
      assert Translate.function_call_output(output_event("completed", "42")) ==
               {:ok, %{"type" => "tool_result", "call_id" => "call_1", "result" => "42"}}
    end

    test "accepts the item map directly for a failed output" do
      item = output_event("failed", "boom")["item"]

      assert Translate.function_call_output(item) ==
               {:ok, %{"type" => "tool_result", "call_id" => "call_1", "error" => "boom"}}
    end

    test "maps deferred to the fixed pending answer" do
      assert Translate.function_call_output(output_event("deferred", "ignored")) ==
               {:ok,
                %{
                  "type" => "tool_result",
                  "call_id" => "call_1",
                  "result" => "The answer is not ready yet; it will come later."
                }}
    end

    test "maps cancelled to the fixed cancelled error" do
      assert Translate.function_call_output(output_event("cancelled", "ignored")) ==
               {:ok,
                %{
                  "type" => "tool_result",
                  "call_id" => "call_1",
                  "error" => "The tool call was cancelled."
                }}
    end

    test "returns invalid_tool_output for malformed output JSON" do
      event = %{
        "type" => "conversation.item.create",
        "item" => %{
          "type" => "function_call_output",
          "call_id" => "call_1",
          "output" => "not json"
        }
      }

      assert {:error, error} = Translate.function_call_output(event)
      assert error["type"] == "error"
      assert error["error"]["code"] == "invalid_tool_output"
    end

    test "forwards the raw output as result for an unknown status" do
      raw = JSON.encode!(%{"status" => "weird", "answer" => "x"})

      assert Translate.function_call_output(output_event("weird", "x")) ==
               {:ok, %{"type" => "tool_result", "call_id" => "call_1", "result" => raw}}
    end

    test "forwards play_animation outputs as raw results for every animation status" do
      for status <- ["started", "busy", "unavailable", "cancelled"] do
        raw = JSON.encode!(%{"status" => status, "effect" => "confetti"})

        item = %{
          "type" => "function_call_output",
          "call_id" => "call_1",
          "output" => raw
        }

        assert Translate.function_call_output(item, "play_animation") ==
                 {:ok, %{"type" => "tool_result", "call_id" => "call_1", "result" => raw}}
      end
    end

    test "keeps malformed output JSON invalid for play_animation" do
      item = %{
        "type" => "function_call_output",
        "call_id" => "call_1",
        "output" => "not json"
      }

      assert {:error, error} = Translate.function_call_output(item, "play_animation")
      assert error["error"]["code"] == "invalid_tool_output"
    end

    test "returns invalid_tool_output when call_id is missing or not a string" do
      item = %{
        "type" => "function_call_output",
        "output" => JSON.encode!(%{"status" => "completed", "answer" => "x"})
      }

      assert {:error, error} = Translate.function_call_output(item)
      assert error["error"]["code"] == "invalid_tool_output"

      item = Map.put(item, "call_id", 123)
      assert {:error, error} = Translate.function_call_output(item)
      assert error["error"]["code"] == "invalid_tool_output"
    end

    test "returns invalid_tool_output when output is not a JSON object string" do
      item = %{"type" => "function_call_output", "call_id" => "call_1", "output" => "[]"}
      assert {:error, error} = Translate.function_call_output(item)
      assert error["error"]["code"] == "invalid_tool_output"

      item = Map.put(item, "output", 42)
      assert {:error, error} = Translate.function_call_output(item)
      assert error["error"]["code"] == "invalid_tool_output"
    end

    test "leaves answers at or under 65,536 bytes unchanged" do
      answer = String.duplicate("a", 65_536)

      assert {:ok, %{"result" => result}} =
               Translate.function_call_output(output_event("completed", answer))

      assert result == answer
      assert byte_size(result) == 65_536
    end

    test "cuts a 70 KB multibyte answer at a UTF-8 boundary with the note" do
      answer = String.duplicate("é", 35_000)

      assert {:ok, %{"result" => result}} =
               Translate.function_call_output(output_event("completed", answer))

      assert byte_size(result) <= 65_536
      assert String.valid?(result)
      assert String.ends_with?(result, @cut_note)
    end

    test "cuts cleanly when a multibyte character straddles the byte limit" do
      limit = 65_536 - byte_size(@cut_note)
      answer = String.duplicate("a", limit - 1) <> "€" <> String.duplicate("b", 100)

      assert {:ok, %{"result" => result}} =
               Translate.function_call_output(output_event("completed", answer))

      assert result == String.duplicate("a", limit - 1) <> @cut_note
      assert byte_size(result) <= 65_536
      assert String.valid?(result)
    end

    test "cuts a 70 KB multibyte answer whose character straddles the cut boundary" do
      limit = 65_536 - byte_size(@cut_note)
      answer = String.duplicate("😀", 20_000)
      assert byte_size(answer) > 70_000
      assert rem(limit, 4) != 0

      assert {:ok, %{"result" => result}} =
               Translate.function_call_output(output_event("completed", answer))

      assert byte_size(result) <= 65_536
      assert String.valid?(result)
      assert String.ends_with?(result, @cut_note)
    end
  end

  describe "tool_call/3" do
    test "emits response.created, function call item, argument deltas and response.done" do
      message = %{
        "type" => "tool_call",
        "call_id" => "call_1",
        "name" => "search",
        "arguments" => "{\"q\":\"hi\"}"
      }

      assert Translate.tool_call(message, "resp_1", "item_2") == [
               %{
                 "type" => "response.created",
                 "response" => %{
                   "id" => "resp_1",
                   "object" => "realtime.response",
                   "status" => "in_progress",
                   "output" => []
                 }
               },
               %{
                 "type" => "response.output_item.added",
                 "response_id" => "resp_1",
                 "output_index" => 0,
                 "item" => %{
                   "id" => "item_2",
                   "object" => "realtime.item",
                   "type" => "function_call",
                   "status" => "in_progress",
                   "call_id" => "call_1",
                   "name" => "search",
                   "arguments" => ""
                 }
               },
               %{
                 "type" => "response.function_call_arguments.delta",
                 "response_id" => "resp_1",
                 "item_id" => "item_2",
                 "output_index" => 0,
                 "call_id" => "call_1",
                 "delta" => "{\"q\":\"hi\"}"
               },
               %{
                 "type" => "response.function_call_arguments.done",
                 "response_id" => "resp_1",
                 "item_id" => "item_2",
                 "output_index" => 0,
                 "call_id" => "call_1",
                 "name" => "search",
                 "arguments" => "{\"q\":\"hi\"}"
               },
               %{
                 "type" => "response.output_item.done",
                 "response_id" => "resp_1",
                 "output_index" => 0,
                 "item" => %{
                   "id" => "item_2",
                   "object" => "realtime.item",
                   "type" => "function_call",
                   "status" => "completed",
                   "call_id" => "call_1",
                   "name" => "search",
                   "arguments" => "{\"q\":\"hi\"}"
                 }
               }
             ]
    end

    test "defaults missing or non-string name and arguments to empty strings" do
      [_, added, delta, done, item_done] =
        Translate.tool_call(
          %{"call_id" => "call_1", "name" => :bad, "arguments" => 7},
          "resp_1",
          "item_2"
        )

      assert added["item"]["name"] == ""
      assert added["item"]["arguments"] == ""
      assert delta["delta"] == ""
      assert done["name"] == ""
      assert done["arguments"] == ""
      assert item_done["item"]["name"] == ""
      assert item_done["item"]["arguments"] == ""
    end
  end

  describe "tool_call_done/1" do
    test "emits response.done with status completed" do
      assert Translate.tool_call_done("resp_1") == [
               %{
                 "type" => "response.done",
                 "response" => %{"id" => "resp_1", "status" => "completed", "output" => []}
               }
             ]
    end
  end

  describe "tool_cancel/3" do
    test "emits response.done with status cancelled" do
      assert Translate.tool_cancel(%{}, "resp_1", "item_2") == [
               %{
                 "type" => "response.done",
                 "response" => %{"id" => "resp_1", "status" => "cancelled", "output" => []}
               }
             ]
    end
  end

  describe "build_create/2 model" do
    test "maps OpenAI realtime defaults to omnio-v1 and passes other models through" do
      event = %{"type" => "session.update", "session" => %{"tools" => []}}

      for model <- [
            nil,
            "",
            "gpt-realtime-2.1-mini",
            "gpt-4o-realtime-preview",
            "gpt-4o-mini-realtime-preview"
          ] do
        assert {:ok, payload} = Translate.build_create(event, model: model)
        assert payload["model"] == "omnio-v1"
      end

      assert {:ok, payload} = Translate.build_create(event, model: "omnio-v2")
      assert payload["model"] == "omnio-v2"
    end
  end

  describe "build_create/2 tool timeout" do
    test "injects timeout_seconds 600 into the generate_chat_completion function tool" do
      tool = %{"type" => "function", "name" => "generate_chat_completion", "parameters" => %{}}
      event = %{"type" => "session.update", "session" => %{"tools" => [tool]}}

      assert {:ok, payload} = Translate.build_create(event)
      assert payload["tools"] == [Map.put(tool, "timeout_seconds", 600)]
    end

    test "overrides timeout_seconds when tool_timeout_s is given" do
      tool = %{"type" => "function", "name" => "generate_chat_completion"}
      event = %{"type" => "session.update", "session" => %{"tools" => [tool]}}

      assert {:ok, payload} = Translate.build_create(event, tool_timeout_s: 5)
      assert payload["tools"] == [Map.put(tool, "timeout_seconds", 5)]
    end

    test "passes other tools through unchanged and preserves order" do
      other = %{"type" => "function", "name" => "other_tool", "parameters" => %{}}
      chat = %{"type" => "function", "name" => "generate_chat_completion"}
      non_function = %{"type" => "custom", "name" => "generate_chat_completion"}

      event = %{
        "type" => "session.update",
        "session" => %{"tools" => [other, chat, non_function]}
      }

      assert {:ok, payload} = Translate.build_create(event)
      assert payload["tools"] == [other, Map.put(chat, "timeout_seconds", 600), non_function]
    end
  end

  describe "output_ended/3" do
    test "emits audio done, item done then response done" do
      assert Translate.output_ended(%{}, "resp_1", "item_2") == [
               %{
                 "type" => "response.output_audio.done",
                 "response_id" => "resp_1",
                 "item_id" => "item_2",
                 "output_index" => 0,
                 "content_index" => 0
               },
               %{
                 "type" => "response.output_item.done",
                 "response_id" => "resp_1",
                 "output_index" => 0,
                 "item" => %{
                   "id" => "item_2",
                   "object" => "realtime.item",
                   "type" => "message",
                   "status" => "completed",
                   "role" => "assistant",
                   "content" => []
                 }
               },
               %{
                 "type" => "response.done",
                 "response" => %{"id" => "resp_1", "status" => "completed", "output" => []}
               }
             ]
    end
  end
end

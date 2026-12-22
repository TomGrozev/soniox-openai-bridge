defmodule SonioxOpenaiBridge.Realtime.TranslateTest do
  use ExUnit.Case, async: true

  alias SonioxOpenaiBridge.Realtime.Translate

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

    test "emits speech_stopped when text is empty and started" do
      assert Translate.user_hearing(%{}, item_id: "item_1", started?: true) == [
               %{
                 "type" => "input_audio_buffer.speech_stopped",
                 "item_id" => "item_1",
                 "audio_end_ms" => 0
               }
             ]
    end

    test "emits nothing when text is empty and not started" do
      assert Translate.user_hearing(%{}, item_id: "item_1") == []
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

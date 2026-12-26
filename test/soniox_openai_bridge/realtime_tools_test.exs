defmodule SonioxOpenaiBridge.RealtimeToolsTest do
  use SonioxOpenaiBridge.RealtimeCase

  alias SonioxOpenaiBridge.{Config, RealtimeClient}

  @app :soniox_openai_bridge
  @tool_events [
    "response.created",
    "response.output_item.added",
    "response.function_call_arguments.delta",
    "response.function_call_arguments.done",
    "response.output_item.done"
  ]

  test "Omnio tool_call reaches client and completed, failed and deferred outputs return tool results" do
    {client, omnio} = ready_call()

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "response.create",
               "response" => %{
                 "metadata" => %{"input_item_id" => "item_1"},
                 "tools" => [],
                 "tool_choice" => "none"
               }
             })

    [ack_created, ack_done] = recv_client_events(client, 2)
    assert ack_created["type"] == "response.created"
    assert ack_done["type"] == "response.done"
    refute Map.has_key?(ack_created["response"], "metadata")

    cases = [
      {"call_done", "completed", "the answer", "result", "the answer", "error"},
      {"call_fail", "failed", "boom", "error", "boom", "result"},
      {"call_defer", "deferred", "ignored answer", "result",
       "The answer is not ready yet; it will come later.", "error"}
    ]

    for {call_id, status, answer, key, expected, other_key} <- cases do
      arguments = ~s({"prompt":"#{call_id}"})

      send(
        omnio,
        {:fake_send,
         %{
           "type" => "tool_call",
           "call_id" => call_id,
           "name" => "generate_chat_completion",
           "arguments" => arguments
         }}
      )

      events = recv_client_events(client, 5)
      assert Enum.map(events, & &1["type"]) == @tool_events
      assert hd(events)["response"]["metadata"] == %{"input_item_id" => "item_1"}
      resp_id = hd(events)["response"]["id"]
      refute_receive {:realtime_client, ^client, {:text, %{"type" => "response.done"}}}, 100

      added = Enum.at(events, 1)
      assert added["item"]["type"] == "function_call"
      assert added["item"]["call_id"] == call_id
      assert added["item"]["name"] == "generate_chat_completion"
      assert added["item"]["arguments"] == ""

      delta = Enum.at(events, 2)
      assert delta["call_id"] == call_id
      assert delta["delta"] == arguments

      done = Enum.at(events, 4)
      assert done["item"]["type"] == "function_call"
      assert done["item"]["call_id"] == call_id
      assert done["item"]["name"] == "generate_chat_completion"
      assert done["item"]["arguments"] == arguments

      assert :ok =
               RealtimeClient.send_event(client, function_call_output(call_id, status, answer))

      tool_result = recv_omnio_json(omnio)
      assert tool_result["type"] == "tool_result"
      assert tool_result["call_id"] == call_id
      assert tool_result[key] == expected
      refute Map.has_key?(tool_result, other_key)

      done_response = recv_client_event_of_type(client, "response.done")
      assert done_response["response"]["id"] == resp_id
      assert done_response["response"]["status"] == "completed"
    end
  end

  test "play_animation outputs forward raw results and finish the response" do
    {client, omnio} = ready_call()

    for {call_id, status} <- [
          {"call_anim_started", "started"},
          {"call_anim_cancelled", "cancelled"}
        ] do
      send(
        omnio,
        {:fake_send,
         %{
           "type" => "tool_call",
           "call_id" => call_id,
           "name" => "play_animation",
           "arguments" => ~s({"effect":"confetti"})
         }}
      )

      events = recv_client_events(client, 5)
      assert Enum.map(events, & &1["type"]) == @tool_events
      resp_id = hd(events)["response"]["id"]

      raw = JSON.encode!(%{"status" => status, "effect" => "confetti"})

      assert :ok =
               RealtimeClient.send_event(client, %{
                 "type" => "conversation.item.create",
                 "item" => %{
                   "type" => "function_call_output",
                   "call_id" => call_id,
                   "output" => raw
                 }
               })

      tool_result = recv_omnio_json(omnio)

      assert tool_result == %{
               "type" => "tool_result",
               "call_id" => call_id,
               "result" => raw
             }

      done = recv_client_event_of_type(client, "response.done")
      assert done["response"]["id"] == resp_id
      assert done["response"]["status"] == "completed"
      refute_receive {:realtime_client, ^client, {:text, %{"type" => "error"}}}, 100
    end
  end

  test "a 70 KB answer is cut to a valid UTF-8 prefix ending in the cut note" do
    {client, omnio} = ready_call()
    answer = String.duplicate("é", 35_000)
    assert byte_size(answer) == 70_000

    send(omnio, {:fake_send, tool_call("call_big")})
    recv_client_events(client, 5)

    assert :ok =
             RealtimeClient.send_event(
               client,
               function_call_output("call_big", "completed", answer)
             )

    tool_result = recv_omnio_json(omnio)
    result = tool_result["result"]
    note = "\n\n[answer cut: exceeded 65,536 bytes]"

    assert tool_result["type"] == "tool_result"
    assert tool_result["call_id"] == "call_big"
    assert byte_size(result) <= 65_536
    assert String.valid?(result)
    assert String.ends_with?(result, note)

    done = recv_client_event_of_type(client, "response.done")
    assert done["response"]["status"] == "completed"
  end

  test "an unanswered tool call times out with a cancelled response.done and ignores late output" do
    override_tool_timeout(1)
    {client, omnio} = ready_call()

    send(omnio, {:fake_send, tool_call("call_timeout")})
    events = recv_client_events(client, 5)
    resp_id = hd(events)["response"]["id"]
    refute_receive {:realtime_client, ^client, {:text, %{"type" => "response.done"}}}, 100

    done = recv_client_event_of_type(client, "response.done", 5_000)
    assert done["response"]["id"] == resp_id
    assert done["response"]["status"] == "cancelled"

    assert :ok =
             RealtimeClient.send_event(
               client,
               function_call_output("call_timeout", "completed", "late")
             )

    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 150
    refute_receive {:realtime_client, ^client, {:text, _}}, 150
  end

  test "Omnio tool_cancel yields response.done cancelled and ignores late output" do
    {client, omnio} = ready_call()

    send(omnio, {:fake_send, tool_call("call_cancel")})
    events = recv_client_events(client, 5)
    resp_id = hd(events)["response"]["id"]
    refute_receive {:realtime_client, ^client, {:text, %{"type" => "response.done"}}}, 100

    send(omnio, {:fake_send, %{"type" => "tool_cancel", "call_id" => "call_cancel"}})

    done = recv_client_event_of_type(client, "response.done")
    assert done["response"]["id"] == resp_id
    assert done["response"]["status"] == "cancelled"

    assert :ok =
             RealtimeClient.send_event(
               client,
               function_call_output("call_cancel", "completed", "late")
             )

    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 150
    refute_receive {:realtime_client, ^client, {:text, _}}, 150
  end

  test "duplicate function_call_output sends only one tool_result" do
    {client, omnio} = ready_call()

    send(omnio, {:fake_send, tool_call("call_dup")})
    events = recv_client_events(client, 5)
    resp_id = hd(events)["response"]["id"]

    event = function_call_output("call_dup", "completed", "only once")
    assert :ok = RealtimeClient.send_event(client, event)
    tool_result = recv_omnio_json(omnio)
    assert tool_result["type"] == "tool_result"
    assert tool_result["call_id"] == "call_dup"
    assert tool_result["result"] == "only once"

    done = recv_client_event_of_type(client, "response.done")
    assert done["response"]["id"] == resp_id
    assert done["response"]["status"] == "completed"

    assert :ok = RealtimeClient.send_event(client, event)
    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 150
    refute_receive {:realtime_client, ^client, {:text, %{"type" => "response.done"}}}, 100
  end

  test "response.create is acknowledged without an Omnio message and tool calls carry the last transcribed input item" do
    {client, omnio} = ready_call()

    assert :ok = RealtimeClient.send_event(client, %{"type" => "response.create"})

    assert Enum.map(recv_client_events(client, 2), & &1["type"]) == [
             "response.created",
             "response.done"
           ]

    assert :ok =
             RealtimeClient.send_event(client, %{
               "type" => "conversation.item.create",
               "item" => %{"type" => "message", "role" => "user", "content" => []}
             })

    refute_receive {:realtime_client, ^client, {:text, _}}, 150
    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 150

    send(omnio, {:fake_send, %{"type" => "user_input", "text" => "hello"}})
    [_, completed] = recv_client_events(client, 2)
    input_item_id = completed["item_id"]

    send(omnio, {:fake_send, tool_call("call_after_input")})
    tool_events = recv_client_events(client, 5)
    assert Enum.map(tool_events, & &1["type"]) == @tool_events
    assert hd(tool_events)["response"]["metadata"]["input_item_id"] == input_item_id
  end

  test "tool call telemetry stops exactly once per finished call" do
    attach_tool_telemetry()
    {client, omnio} = ready_call()

    send(omnio, {:fake_send, tool_call("call_telemetry_done")})
    recv_client_events(client, 5)

    event = function_call_output("call_telemetry_done", "completed", "done")
    assert :ok = RealtimeClient.send_event(client, event)

    tool_result = recv_omnio_json(omnio)
    assert tool_result["call_id"] == "call_telemetry_done"
    done = recv_client_event_of_type(client, "response.done")
    assert done["response"]["status"] == "completed"

    assert_receive {:telemetry, [:soniox_openai_bridge, :tool_call, :stop],
                    %{count: 1, duration: duration}, %{}},
                   1_000

    assert is_integer(duration) and duration >= 0

    assert :ok = RealtimeClient.send_event(client, event)
    refute_receive {:telemetry, _, _, _}, 150
    refute_receive {:fake_omnio_websocket_frame, ^omnio, [opcode: :text], _payload}, 100
    refute_receive {:realtime_client, ^client, {:text, %{"type" => "response.done"}}}, 100

    send(omnio, {:fake_send, tool_call("call_telemetry_cancel")})
    recv_client_events(client, 5)

    send(
      omnio,
      {:fake_send, %{"type" => "tool_cancel", "call_id" => "call_telemetry_cancel"}}
    )

    done = recv_client_event_of_type(client, "response.done")
    assert done["response"]["status"] == "cancelled"

    assert_receive {:telemetry, [:soniox_openai_bridge, :tool_call, :stop],
                    %{count: 1, duration: duration}, %{}},
                   1_000

    assert is_integer(duration) and duration >= 0
    refute_receive {:telemetry, _, _, _}, 150
  end

  @spec handle_tool_telemetry([atom()], map(), map(), pid()) :: term()
  def handle_tool_telemetry(event, measurements, metadata, test_pid) do
    send(test_pid, {:telemetry, event, measurements, metadata})
  end

  defp tool_call(call_id) do
    %{
      "type" => "tool_call",
      "call_id" => call_id,
      "name" => "generate_chat_completion",
      "arguments" => ~s({"prompt":"hi"})
    }
  end

  defp function_call_output(call_id, status, answer) do
    %{
      "type" => "conversation.item.create",
      "item" => %{
        "type" => "function_call_output",
        "call_id" => call_id,
        "output" => JSON.encode!(%{"status" => status, "answer" => answer})
      }
    }
  end

  defp attach_tool_telemetry do
    test_pid = self()
    handler_id = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler_id,
      [:soniox_openai_bridge, :tool_call, :stop],
      &__MODULE__.handle_tool_telemetry/4,
      test_pid
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp override_tool_timeout(seconds) do
    config = Application.fetch_env!(@app, Config)
    Application.put_env(@app, Config, %{config | omnio_tool_timeout_s: seconds})
  end
end

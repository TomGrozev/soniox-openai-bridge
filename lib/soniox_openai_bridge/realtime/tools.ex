defmodule SonioxOpenaiBridge.Realtime.Tools do
  @moduledoc false

  require Logger

  alias SonioxOpenaiBridge.Realtime.{
    CallLifecycle,
    CallState,
    ClientQueue,
    OmnioTransport,
    Translate
  }

  alias SonioxOpenaiBridge.Realtime.CallState.ToolCall
  alias SonioxOpenaiBridge.Telemetry

  @spec handle_tool_message(String.t(), map(), CallState.t()) :: WebSock.handle_result()
  def handle_tool_message("tool_call", message, state) do
    with call_id when is_binary(call_id) <- Map.get(message, "call_id"),
         name when is_binary(name) <- Map.get(message, "name"),
         false <- Map.has_key?(state.tool_calls, call_id) do
      start_tool_call(message, call_id, name, state)
    else
      _other ->
        Logger.debug("ignoring Omnio tool call", call_id: state.call_id, event: "tool_call")
        {:ok, state}
    end
  end

  def handle_tool_message("tool_cancel", %{"call_id" => call_id}, state)
      when is_binary(call_id) do
    case Map.fetch(state.tool_calls, call_id) do
      {:ok, tool_call} ->
        cancel_tool_call(state, tool_call)

      :error ->
        Logger.debug("ignoring Omnio tool cancel",
          call_id: state.call_id,
          event: "tool_cancel"
        )

        {:ok, state}
    end
  end

  def handle_tool_message("tool_cancel", _message, state) do
    Logger.debug("ignoring Omnio tool cancel", call_id: state.call_id, event: "tool_cancel")
    {:ok, state}
  end

  @spec handle_timeout(CallState.t(), String.t(), reference()) :: WebSock.handle_result()
  def handle_timeout(state, call_id, token) do
    case Map.fetch(state.tool_calls, call_id) do
      {:ok, %ToolCall{token: ^token} = tool_call} ->
        cancel_tool_call(state, tool_call)

      _other ->
        {:ok, state}
    end
  end

  @spec handle_function_call_output(map(), CallState.t()) :: WebSock.handle_result()
  def handle_function_call_output(event, state) do
    tool_name = tool_name_for(event, state)

    case Translate.function_call_output(event, tool_name) do
      {:ok, %{"call_id" => call_id} = tool_result} ->
        case Map.fetch(state.tool_calls, call_id) do
          {:ok, tool_call} ->
            state = finish_tool_call(state, tool_call)
            send_tool_result(tool_result, tool_call, state)

          :error ->
            Logger.debug("ignoring tool output for unknown call",
              call_id: state.call_id,
              event: "tool_output"
            )

            {:ok, state}
        end

      {:error, error} ->
        ClientQueue.push(state, [error])
    end
  end

  defp start_tool_call(message, call_id, name, state) do
    {resp_id, state} = CallState.allocate_id(state, "resp")
    {item_id, state} = CallState.allocate_id(state, "item")
    tool_call = new_tool_call(call_id, name, resp_id, item_id, state.config)
    state = put_tool_call(state, tool_call)

    Logger.debug("tool call started",
      call_id: state.call_id,
      event: "tool_call"
    )

    metadata = CallState.tool_metadata(state)
    ClientQueue.push(state, Translate.tool_call(message, resp_id, item_id, metadata))
  end

  defp new_tool_call(call_id, name, resp_id, item_id, config) do
    token = make_ref()

    timer =
      Process.send_after(
        self(),
        {:tool_timeout, call_id, token},
        config.omnio_tool_timeout_s * 1000
      )

    %ToolCall{
      call_id: call_id,
      resp_id: resp_id,
      item_id: item_id,
      name: name,
      timer: timer,
      token: token,
      started_at: System.monotonic_time()
    }
  end

  defp put_tool_call(state, %ToolCall{} = tool_call) do
    %{
      state
      | tool_calls: Map.put(state.tool_calls, tool_call.call_id, tool_call),
        tool_count: state.tool_count + 1
    }
  end

  defp tool_name_for(%{"item" => %{"call_id" => call_id}}, state) when is_binary(call_id) do
    case Map.fetch(state.tool_calls, call_id) do
      {:ok, tool_call} -> tool_call.name
      :error -> nil
    end
  end

  defp tool_name_for(_event, _state), do: nil

  defp send_tool_result(tool_result, tool_call, state) do
    case OmnioTransport.send_message(state, tool_result) do
      {:ok, state} ->
        ClientQueue.push(state, Translate.tool_call_done(tool_call.resp_id))

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send tool result to Omnio")
        )
    end
  end

  defp cancel_tool_call(state, %ToolCall{} = tool_call) do
    state = finish_tool_call(state, tool_call)
    ClientQueue.push(state, Translate.tool_cancel(%{}, tool_call.resp_id, tool_call.item_id))
  end

  defp finish_tool_call(state, %ToolCall{} = tool_call) do
    CallState.cancel_timer(tool_call.timer)
    duration = System.monotonic_time() - tool_call.started_at
    Telemetry.tool_call_finished(duration)
    %{state | tool_calls: Map.delete(state.tool_calls, tool_call.call_id)}
  end
end

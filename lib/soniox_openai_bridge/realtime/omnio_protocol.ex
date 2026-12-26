defmodule SonioxOpenaiBridge.Realtime.OmnioProtocol do
  @moduledoc false

  require Logger

  alias SonioxOpenaiBridge.Realtime.{
    CallLifecycle,
    CallState,
    ClientQueue,
    OmnioTransport,
    Outputs,
    Tools,
    Translate
  }

  alias SonioxOpenaiBridge.Realtime.CallState.Utterance

  @spec handle_stream_data(CallState.t(), term()) :: WebSock.handle_result()
  def handle_stream_data(state, message) do
    case OmnioTransport.stream(state, message, &handle_frame/2) do
      {:ok, state} ->
        {:ok, state}

      {:stop, _, _, _, _} = stop ->
        stop

      {:decode_failed, state} ->
        fail_decode(state)

      {:stream_error, state} ->
        CallLifecycle.fail(
          state,
          :omnio_connection_error,
          Translate.error_event("omnio_connection_error", "Omnio connection failed")
        )
    end
  end

  @spec connection_closed(CallState.t()) :: WebSock.handle_result()
  def connection_closed(state) do
    CallLifecycle.fail(
      state,
      :omnio_closed,
      Translate.error_event("omnio_closed", "Omnio closed the connection")
    )
  end

  @spec connection_error(CallState.t()) :: WebSock.handle_result()
  def connection_error(state) do
    CallLifecycle.fail(
      state,
      :omnio_connection_error,
      Translate.error_event("omnio_connection_error", "Omnio connection failed")
    )
  end

  defp handle_frame({:text, payload}, state) do
    case JSON.decode(payload) do
      {:ok, %{"type" => type} = message} when is_binary(type) ->
        handle_message(type, message, state)

      {:ok, _other} ->
        {:ok, state}

      {:error, _reason} ->
        CallLifecycle.fail(
          state,
          :omnio_invalid_json,
          Translate.error_event("omnio_invalid_json", "Omnio sent invalid JSON")
        )
    end
  end

  defp handle_frame({:ping, data}, state) do
    case OmnioTransport.send_frame(state, {:pong, data}) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not answer Omnio ping")
        )
    end
  end

  defp handle_frame({:pong, _data}, state), do: {:ok, state}

  defp handle_frame({:binary, _data}, state) do
    Logger.debug("ignoring Omnio binary frame", call_id: state.call_id)
    {:ok, state}
  end

  defp handle_frame({:close, _code, _reason}, state), do: connection_closed(state)

  defp handle_frame({:error, _reason}, state), do: fail_decode(state)

  defp fail_decode(state) do
    CallLifecycle.fail(
      state,
      :omnio_decode_error,
      Translate.error_event("omnio_decode_error", "could not decode Omnio frame")
    )
  end

  defp handle_message(type, message, state)
       when type in ["interaction_ready", "error", "interaction_ended"] do
    handle_lifecycle_message(type, message, state)
  end

  defp handle_message(type, message, state)
       when type in ["user_hearing", "user_input"] do
    handle_user_message(type, message, state)
  end

  defp handle_message(type, message, state)
       when type in [
              "agent_output_start",
              "agent_output_end",
              "agent_output_cancel",
              "agent_output_heard"
            ] do
    Outputs.handle_output_lifecycle(type, message, state)
  end

  defp handle_message(type, message, state)
       when type in ["agent_output_text", "agent_output_text_end", "agent_output_audio"] do
    Outputs.handle_output_content(type, message, state)
  end

  defp handle_message(type, message, state)
       when type in ["tool_call", "tool_cancel"] do
    Tools.handle_tool_message(type, message, state)
  end

  defp handle_message(type, _message, state) do
    Logger.debug("ignoring Omnio message", call_id: state.call_id, event: type)
    {:ok, state}
  end

  defp handle_lifecycle_message(
         "interaction_ready",
         _message,
         %CallState{session_update: nil} = state
       ) do
    {:ok, state}
  end

  defp handle_lifecycle_message(
         "interaction_ready",
         _message,
         %CallState{session_updated?: true} = state
       ) do
    {:ok, state}
  end

  defp handle_lifecycle_message(
         "interaction_ready",
         _message,
         %CallState{session_update: event} = state
       ) do
    session = Map.get(event, "session", %{})
    state = %{state | session_updated?: true}
    ClientQueue.push(state, [Translate.session_updated(session)])
  end

  defp handle_lifecycle_message("error", _message, state) do
    CallLifecycle.fail(
      state,
      :omnio_error,
      Translate.error_event("omnio_error", "Omnio reported an error")
    )
  end

  defp handle_lifecycle_message("interaction_ended", _message, state) do
    CallLifecycle.fail(
      state,
      :interaction_ended,
      Translate.error_event("interaction_ended", "Omnio ended the interaction unexpectedly")
    )
  end

  defp handle_user_message("user_hearing", message, %CallState{user_utterance: nil} = state) do
    case hearing_text(message) do
      "" -> {:ok, state}
      text -> handle_user_hearing(message, text, state)
    end
  end

  defp handle_user_message("user_hearing", message, state) do
    handle_user_hearing(message, hearing_text(message), state)
  end

  defp handle_user_message("user_input", message, state) do
    {item_id, started?, state} = current_utterance(state)
    events = Translate.user_input(message, item_id, started?)

    state = %{
      state
      | user_utterance: nil,
        last_input_item_id: item_id,
        response_metadata: nil
    }

    ClientQueue.push(state, events)
  end

  defp handle_user_hearing(message, text, state) do
    {utterance, state} = ensure_utterance(state)

    events =
      Translate.user_hearing(message,
        item_id: utterance.item_id,
        started?: utterance.started?
      )

    state =
      if text == "" do
        %{state | user_utterance: nil}
      else
        %{state | user_utterance: %{utterance | started?: true}}
      end

    ClientQueue.push(state, events)
  end

  defp hearing_text(message) do
    text_or_empty(message, "final") <> text_or_empty(message, "nonfinal")
  end

  defp text_or_empty(message, key) do
    case Map.get(message, key) do
      value when is_binary(value) -> value
      _other -> ""
    end
  end

  defp ensure_utterance(%CallState{user_utterance: %Utterance{} = utterance} = state),
    do: {utterance, state}

  defp ensure_utterance(state) do
    {item_id, state} = CallState.allocate_id(state, "item")
    {%Utterance{item_id: item_id}, state}
  end

  defp current_utterance(%CallState{user_utterance: %Utterance{} = utterance} = state),
    do: {utterance.item_id, utterance.started?, state}

  defp current_utterance(state) do
    {item_id, state} = CallState.allocate_id(state, "item")
    {item_id, false, state}
  end
end

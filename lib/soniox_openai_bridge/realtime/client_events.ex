defmodule SonioxOpenaiBridge.Realtime.ClientEvents do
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

  @spec handle_text(binary(), CallState.t()) :: WebSock.handle_result()
  def handle_text(payload, state) do
    case JSON.decode(payload) do
      {:ok, event} ->
        dispatch(event, state)

      {:error, _reason} ->
        ClientQueue.push(state, [
          Translate.error_event("invalid_json", "client message must be JSON")
        ])
    end
  end

  defp dispatch(%{"type" => "session.update"} = event, state) do
    handle_session_update(event, state)
  end

  defp dispatch(%{"type" => "input_audio_buffer.append"} = event, state) do
    handle_append(event, state)
  end

  defp dispatch(%{"type" => "conversation.item.truncate"} = event, state) do
    Outputs.handle_truncate(event, state)
  end

  defp dispatch(%{"type" => "conversation.item.create"} = event, state) do
    handle_item_create(event, state)
  end

  defp dispatch(%{"type" => "response.cancel"}, state) do
    handle_cancel(state)
  end

  defp dispatch(%{"type" => "response.create"} = event, state) do
    {resp_id, state} = CallState.allocate_id(state, "resp")
    state = %{state | response_metadata: response_metadata(event)}
    ClientQueue.push(state, Translate.response_ack(resp_id))
  end

  defp dispatch(%{"type" => type}, state) when is_binary(type) do
    Logger.debug("ignoring client event", call_id: state.call_id, event: type)
    {:ok, state}
  end

  defp dispatch(_other, state), do: {:ok, state}

  defp handle_session_update(event, %CallState{session_update: nil} = state) do
    case Translate.validate_session_update(event) do
      {:error, error} ->
        normalized = Translate.pcm16_session_update(event)
        ClientQueue.push(%{state | last_session_event: normalized}, [error])

      :ok ->
        build_and_send_create(event, state)
    end
  end

  defp handle_session_update(_event, state) do
    ClientQueue.push(state, [
      Translate.error_event(
        "session_already_configured",
        "session.update was already sent"
      )
    ])
  end

  defp build_and_send_create(event, state) do
    case Translate.build_create(event, create_opts(state)) do
      {:error, error} ->
        CallLifecycle.fail(state, :session_too_large, error)

      {:ok, create} ->
        send_create(event, create, state)
    end
  end

  defp send_create(event, create, state) do
    log_voice_fallback(event, create, state)
    state = %{state | session_update: event}

    case OmnioTransport.send_message(state, create) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send session to Omnio")
        )
    end
  end

  defp log_voice_fallback(event, create, state) do
    requested_voice = get_in(event, ["session", "audio", "output", "voice"])

    if requested_voice != create["voice"] do
      Logger.debug("voice fallback applied",
        call_id: state.call_id,
        requested_voice: requested_voice,
        voice: create["voice"]
      )
    end
  end

  defp handle_append(event, state) do
    case Translate.append_audio(event) do
      {:ok, []} ->
        {:ok, state}

      {:ok, chunks} ->
        Logger.debug("forwarding client audio",
          call_id: state.call_id,
          bytes: Enum.reduce(chunks, 0, fn chunk, acc -> acc + byte_size(chunk) end)
        )

        ensure_create_then_send_audio(chunks, state)

      {:error, error} ->
        ClientQueue.push(state, [error])
    end
  end

  defp ensure_create_then_send_audio(chunks, %CallState{session_update: nil} = state) do
    session_event =
      state.last_session_event || %{"type" => "session.update", "session" => %{}}

    case Translate.build_create(session_event, create_opts(state)) do
      {:error, error} ->
        CallLifecycle.fail(state, :session_too_large, error)

      {:ok, create} ->
        case send_create(session_event, create, state) do
          {:ok, state} -> send_audio_chunks(chunks, state)
          stop -> stop
        end
    end
  end

  defp ensure_create_then_send_audio(chunks, state), do: send_audio_chunks(chunks, state)

  defp create_opts(state) do
    [
      model: state.model,
      default_voice: state.config.omnio_voice,
      max_duration_ms: CallState.max_call_duration_ms(),
      tool_timeout_s: state.config.omnio_tool_timeout_s
    ]
  end

  defp send_audio_chunks([], state), do: {:ok, state}

  defp send_audio_chunks([chunk | rest], state) do
    case OmnioTransport.send_frame(state, {:binary, chunk}) do
      {:ok, state} ->
        state = %{state | input_audio_bytes: state.input_audio_bytes + byte_size(chunk)}
        send_audio_chunks(rest, state)

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send audio to Omnio")
        )
    end
  end

  defp handle_item_create(%{"item" => %{"type" => "function_call_output"}} = event, state) do
    Tools.handle_function_call_output(event, state)
  end

  defp handle_item_create(
         %{"item" => %{"role" => "system"}},
         %CallState{session_update: nil} = state
       ) do
    Logger.debug("ignoring chat context before session.update", call_id: state.call_id)
    {:ok, state}
  end

  defp handle_item_create(%{"item" => %{"role" => "system"} = item}, state) do
    case Translate.chat_context_text(item) do
      {:ok, text} -> send_chat_context(text, state)
      :error -> {:ok, state}
    end
  end

  defp handle_item_create(event, state) do
    Logger.debug("ignoring client event",
      call_id: state.call_id,
      event: event["type"]
    )

    {:ok, state}
  end

  defp send_chat_context(text, state) do
    {updates, chunks} = Translate.chat_context_state_updates(text, state.chat_context_chunks)
    send_omnio_messages(updates, %{state | chat_context_chunks: chunks})
  end

  defp send_omnio_messages([], state), do: {:ok, state}

  defp send_omnio_messages([message | rest], state) do
    case OmnioTransport.send_message(state, message) do
      {:ok, state} ->
        send_omnio_messages(rest, state)

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send chat context to Omnio")
        )
    end
  end

  defp response_metadata(%{"response" => %{"metadata" => metadata}}) when is_map(metadata),
    do: metadata

  defp response_metadata(_event), do: nil

  defp handle_cancel(%CallState{active_output: nil} = state), do: {:ok, state}

  defp handle_cancel(state) do
    case OmnioTransport.send_message(state, Translate.cancel_response()) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not cancel Omnio output")
        )
    end
  end
end

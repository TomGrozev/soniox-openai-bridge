defmodule SonioxOpenaiBridge.Realtime.Outputs do
  @moduledoc false

  require Logger

  alias SonioxOpenaiBridge.Realtime.{
    CallLifecycle,
    CallState,
    ClientQueue,
    OmnioTransport,
    Translate
  }

  @spec handle_output_lifecycle(String.t(), map(), CallState.t()) :: WebSock.handle_result()
  def handle_output_lifecycle("agent_output_start", message, state) do
    case Map.get(message, "output_index") do
      output_index when is_integer(output_index) ->
        {resp_id, state} = CallState.allocate_id(state, "resp")
        {item_id, state} = CallState.allocate_id(state, "item")

        output = %{
          resp_id: resp_id,
          item_id: item_id,
          bytes_sent: 0,
          started_at_ms: System.monotonic_time(:millisecond),
          status: :generating,
          final_position_sent?: false,
          final_position_ms: nil
        }

        state = %{
          state
          | outputs: Map.put(state.outputs, output_index, output),
            active_output: output_index
        }

        state = start_position_timer(state, output_index)

        ClientQueue.push(
          state,
          Translate.output_started(message, resp_id, item_id, CallState.response_metadata(state))
        )

      _other ->
        Logger.debug("ignoring Omnio output start", call_id: state.call_id)
        {:ok, state}
    end
  end

  def handle_output_lifecycle("agent_output_end", message, state) do
    output_index = message["output_index"]

    case Map.fetch(state.outputs, output_index) do
      {:ok, %{status: :generating} = output} ->
        events = Translate.output_ended(message, output.resp_id, output.item_id)
        state = CallState.update_output(state, output_index, &%{&1 | status: :ended})
        handle_output_end(output_index, output, state, events)

      _other ->
        ignore_unknown_output("agent_output_end", message, state)
    end
  end

  def handle_output_lifecycle("agent_output_cancel", message, state) do
    output_index = message["output_index"]

    case Map.fetch(state.outputs, output_index) do
      {:ok, %{status: :generating} = output} ->
        case send_final_position(state, output_index, output) do
          {:ok, state} ->
            state = close_output(state, output_index)

            ClientQueue.push(
              state,
              Translate.output_cancelled(message, output.resp_id, output.item_id)
            )

          stop ->
            stop
        end

      {:ok, %{status: :ended} = output} ->
        case send_final_position(state, output_index, output) do
          {:ok, state} -> {:ok, close_output(state, output_index)}
          stop -> stop
        end

      _other ->
        ignore_unknown_output("agent_output_cancel", message, state)
    end
  end

  def handle_output_lifecycle("agent_output_heard", message, state) do
    case Map.fetch(state.outputs, message["output_index"]) do
      {:ok, output} ->
        message = Map.put(message, "audio_end_ms", output.final_position_ms)
        ClientQueue.push(state, Translate.output_heard(message, output.resp_id, output.item_id))

      :error ->
        ignore_unknown_output("agent_output_heard", message, state)
    end
  end

  @spec handle_output_content(String.t(), map(), CallState.t()) :: WebSock.handle_result()
  def handle_output_content("agent_output_text", message, state) do
    with_output(state, message, fn output ->
      ClientQueue.push(state, Translate.output_text(message, output.resp_id, output.item_id))
    end)
  end

  def handle_output_content("agent_output_text_end", message, state) do
    with_output(state, message, fn output ->
      ClientQueue.push(state, Translate.output_text_end(message, output.resp_id, output.item_id))
    end)
  end

  def handle_output_content("agent_output_audio", message, state) do
    with_output(state, message, fn output ->
      output_index = message["output_index"]
      decoded = decoded_audio_bytes(message["audio"])
      updated = %{output | bytes_sent: output.bytes_sent + decoded}

      state = %{
        state
        | outputs: Map.put(state.outputs, output_index, updated),
          output_audio_bytes: state.output_audio_bytes + decoded
      }

      ClientQueue.push(state, Translate.output_audio(message, output.resp_id, output.item_id))
    end)
  end

  @spec handle_truncate(map(), CallState.t()) :: WebSock.handle_result()
  def handle_truncate(event, state) do
    case CallState.find_output_by_item_id(state, Map.get(event, "item_id")) do
      :error ->
        Logger.debug("ignoring truncate for unknown item", call_id: state.call_id)
        {:ok, state}

      {:ok, _output_index, %{final_position_sent?: true}} ->
        Logger.debug("ignoring truncate after final position", call_id: state.call_id)
        {:ok, state}

      {:ok, output_index, _output} ->
        case Translate.truncate(event, output_index) do
          {:ok, position} ->
            send_truncate_position(state, output_index, event["audio_end_ms"], position)

          {:error, _error} ->
            Logger.debug("ignoring truncate with invalid arguments", call_id: state.call_id)
            {:ok, state}
        end
    end
  end

  @spec position_tick(CallState.t(), non_neg_integer(), reference()) :: WebSock.handle_result()
  def position_tick(state, output_index, token) do
    case Map.fetch(state.outputs, output_index) do
      {:ok, %{status: :generating} = output} ->
        send_cadence_position(state, output_index, output, token)

      {:ok, %{status: :ended} = output} ->
        send_ended_output_tick(state, output_index, output, token)

      _other ->
        {:ok, stop_position_timer(state)}
    end
  end

  defp send_truncate_position(state, output_index, audio_end_ms, position) do
    case send_position(state, position) do
      {:ok, state} ->
        state =
          CallState.update_output(state, output_index, fn output ->
            %{output | final_position_sent?: true, final_position_ms: audio_end_ms}
          end)

        state = stop_output_position_timer(state, output_index)
        {:ok, close_truncated_output(state, output_index)}

      stop ->
        stop
    end
  end

  defp close_truncated_output(state, output_index) do
    case Map.fetch!(state.outputs, output_index) do
      %{status: :ended} ->
        state
        |> CallState.clear_active_output_state(output_index)
        |> CallState.update_output(output_index, &%{&1 | status: :closed})

      %{status: :generating} ->
        state
    end
  end

  defp handle_output_end(output_index, %{final_position_sent?: true}, state, events) do
    state = close_output(state, output_index)
    ClientQueue.push(state, events)
  end

  defp handle_output_end(output_index, output, state, events) do
    now_ms = System.monotonic_time(:millisecond)

    if CallState.playback_finished?(output, now_ms) do
      case send_final_position(state, output_index, output) do
        {:ok, state} ->
          state = close_output(state, output_index)
          ClientQueue.push(state, events)

        stop ->
          stop
      end
    else
      ClientQueue.push(state, events)
    end
  end

  defp send_ended_output_tick(state, output_index, output, token) do
    now_ms = System.monotonic_time(:millisecond)

    if CallState.playback_finished?(output, now_ms) do
      finalize_ended_output(state, output_index, output)
    else
      send_cadence_position(state, output_index, output, token)
    end
  end

  defp finalize_ended_output(state, output_index, output) do
    case send_final_position(state, output_index, output) do
      {:ok, state} -> {:ok, close_output(state, output_index)}
      stop -> stop
    end
  end

  defp send_cadence_position(state, output_index, output, token) do
    played_s = played_seconds(output, System.monotonic_time(:millisecond))
    position = Translate.played_position(output_index, played_s, false)

    case send_position(state, position) do
      {:ok, state} -> {:ok, schedule_position_tick(state, output_index, token)}
      stop -> stop
    end
  end

  defp close_output(state, output_index) do
    state = stop_output_position_timer(state, output_index)
    state = CallState.update_output(state, output_index, &%{&1 | status: :closed})
    CallState.clear_active_output_state(state, output_index)
  end

  defp send_final_position(state, _output_index, %{final_position_sent?: true}) do
    {:ok, state}
  end

  defp send_final_position(state, output_index, output) do
    played_s = played_seconds(output, System.monotonic_time(:millisecond))
    position = Translate.played_position(output_index, played_s, true)

    case send_position(state, position) do
      {:ok, state} ->
        {:ok,
         CallState.update_output(state, output_index, fn current ->
           %{
             current
             | final_position_sent?: true,
               final_position_ms: round(played_s * 1000)
           }
         end)}

      stop ->
        stop
    end
  end

  defp send_position(state, position) do
    case OmnioTransport.send_message(state, position) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        CallLifecycle.fail(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send position to Omnio")
        )
    end
  end

  defp played_seconds(output, now_ms) do
    bytes_s = CallState.audio_seconds(output.bytes_sent)
    elapsed_s = max(now_ms - output.started_at_ms, 0) / 1000
    Float.round(min(bytes_s, elapsed_s), 3)
  end

  defp start_position_timer(state, output_index) do
    state = stop_position_timer(state)
    token = make_ref()
    schedule_position_tick(state, output_index, token)
  end

  defp schedule_position_tick(state, output_index, token) do
    timer =
      Process.send_after(
        self(),
        {:position_tick, token, output_index},
        CallState.position_interval_ms()
      )

    %{state | position_timer: timer, position_token: token}
  end

  defp stop_position_timer(state) do
    CallState.cancel_timer(state.position_timer)
    %{state | position_timer: nil, position_token: nil}
  end

  defp stop_output_position_timer(state, output_index) do
    case state.active_output do
      ^output_index -> stop_position_timer(state)
      _other -> state
    end
  end

  defp with_output(state, message, fun) do
    case Map.fetch(state.outputs, message["output_index"]) do
      {:ok, %{status: :generating} = output} -> fun.(output)
      _other -> ignore_unknown_output(message["type"], message, state)
    end
  end

  defp ignore_unknown_output(type, _message, state) do
    Logger.debug("ignoring Omnio output event",
      call_id: state.call_id,
      event: type
    )

    {:ok, state}
  end

  defp decoded_audio_bytes(audio) when is_binary(audio) do
    case Base.decode64(audio) do
      {:ok, decoded} -> byte_size(decoded)
      :error -> 0
    end
  end

  defp decoded_audio_bytes(_audio), do: 0
end

defmodule SonioxOpenaiBridge.Realtime.CallLifecycle do
  @moduledoc false

  require Logger

  alias SonioxOpenaiBridge.Realtime.{CallState, OmnioTransport}
  alias SonioxOpenaiBridge.Telemetry

  @websocket_close_code 1000

  @type failure_result ::
          {:stop, :normal, pos_integer(), [{:text, String.t()}], CallState.t()}

  @spec fail(CallState.t(), atom(), map()) :: failure_result()
  def fail(state, reason, error) do
    if omnio_failure?(reason) do
      Telemetry.upstream_error("omnio", Atom.to_string(reason))
    end

    _ = CallState.cancel_timer(state.flush_timer)

    state = %{
      state
      | client_queue: [],
        queued_client_bytes: 0,
        flush_timer: nil,
        flush_token: nil
    }

    state = finalize(state, reason)

    {:stop, :normal, @websocket_close_code, [{:text, JSON.encode!(error)}], state}
  end

  @spec terminate(WebSock.close_reason(), CallState.t()) :: :ok
  def terminate(reason, state) do
    _ = finalize(state, termination_reason(reason))
    :ok
  end

  defp finalize(%CallState{end_reason: nil} = state, reason) do
    duration_ms = System.monotonic_time(:millisecond) - state.started_at_ms
    duration_native = System.convert_time_unit(duration_ms, :millisecond, :native)
    reason_string = Atom.to_string(reason)

    cancel_call_timers(state)
    finish_remaining_tool_calls(state.tool_calls)
    OmnioTransport.close(state)
    log_call_ended(state, reason_string, duration_ms)
    Telemetry.call_ended(reason_string, duration_native)
    reset_call_state(state, reason)
  end

  defp finalize(state, _reason), do: state

  defp cancel_call_timers(state) do
    CallState.cancel_timer(state.max_call_timer)
    CallState.cancel_timer(state.position_timer)
  end

  defp finish_remaining_tool_calls(tool_calls) do
    Enum.each(tool_calls, fn {_call_id, tool_call} ->
      CallState.cancel_timer(tool_call.timer)
      Telemetry.tool_call_finished(System.monotonic_time() - tool_call.started_at)
    end)
  end

  defp log_call_ended(state, reason_string, duration_ms) do
    Logger.info("call ended",
      endpoint: "/v1/realtime",
      call_id: state.call_id,
      duration_ms: duration_ms,
      reason: reason_string,
      input_audio_seconds: Float.round(CallState.audio_seconds(state.input_audio_bytes), 3),
      output_audio_seconds: Float.round(CallState.audio_seconds(state.output_audio_bytes), 3),
      tool_count: state.tool_count
    )
  end

  defp reset_call_state(state, reason) do
    %{
      state
      | end_reason: reason,
        max_call_timer: nil,
        position_timer: nil,
        position_token: nil,
        tool_calls: %{},
        client_queue: [],
        queued_client_bytes: 0,
        flush_timer: nil,
        flush_token: nil
    }
  end

  defp omnio_failure?(reason) do
    reason in [
      :omnio_connect_failed,
      :omnio_send_failed,
      :omnio_connection_error,
      :omnio_closed,
      :omnio_decode_error,
      :omnio_invalid_json,
      :omnio_error,
      :interaction_ended
    ]
  end

  defp termination_reason(:normal), do: :client_closed
  defp termination_reason(:remote), do: :client_closed
  defp termination_reason(:shutdown), do: :shutdown
  defp termination_reason(:timeout), do: :client_timeout
  defp termination_reason({:error, _reason}), do: :client_error
  defp termination_reason(_reason), do: :client_closed
end

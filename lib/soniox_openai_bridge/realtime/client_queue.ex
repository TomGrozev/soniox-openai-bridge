defmodule SonioxOpenaiBridge.Realtime.ClientQueue do
  @moduledoc false

  alias SonioxOpenaiBridge.Realtime.{CallLifecycle, CallState, Translate}

  @max_queued_client_bytes 512 * 1024

  @spec push(CallState.t(), [map()]) :: WebSock.handle_result()
  def push(state, []), do: {:ok, state}

  def push(state, events) do
    frames = Enum.map(events, fn event -> {:text, JSON.encode!(event)} end)
    bytes = Enum.sum(for {:text, payload} <- frames, do: byte_size(payload))
    queued = state.queued_client_bytes + bytes

    if queued > @max_queued_client_bytes do
      CallLifecycle.fail(
        state,
        :client_backlog,
        Translate.error_event("client_backlog_exceeded", "outbound client queue exceeds 512 KiB")
      )
    else
      state = %{
        state
        | client_queue: Enum.reverse(frames) ++ state.client_queue,
          queued_client_bytes: queued
      }

      arm_flush_timer(state)
    end
  end

  @spec flush(CallState.t()) :: WebSock.handle_result()
  def flush(state) do
    queue = state.client_queue

    state = %{
      state
      | client_queue: [],
        queued_client_bytes: 0,
        flush_timer: nil,
        flush_token: nil
    }

    case Enum.reverse(queue) do
      [] -> {:ok, state}
      frames -> {:push, frames, state}
    end
  end

  defp arm_flush_timer(%CallState{flush_timer: nil} = state) do
    token = make_ref()
    timer = Process.send_after(self(), {:flush_client_queue, token}, 2)
    {:ok, %CallState{state | flush_timer: timer, flush_token: token}}
  end

  defp arm_flush_timer(state), do: {:ok, state}
end

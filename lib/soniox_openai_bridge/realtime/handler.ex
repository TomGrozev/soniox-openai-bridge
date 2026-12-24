defmodule SonioxOpenaiBridge.Realtime.Handler do
  @moduledoc """
  WebSock handler and Call process for one `/v1/realtime` call.

  One process owns both the client WebSocket and the Omnio Mint.WebSocket connection
  (ADR 0003), along with its timers and generated IDs. Protocol translation lives in
  `SonioxOpenaiBridge.Realtime.Translate`.
  """

  @behaviour WebSock

  import Plug.Conn

  require Logger

  alias SonioxOpenaiBridge.{Config, Telemetry}
  alias SonioxOpenaiBridge.Realtime.Translate

  @app :soniox_openai_bridge
  @call_registry SonioxOpenaiBridge.Realtime.CallRegistry
  @default_max_call_duration_ms 7_200_000
  @max_queued_client_bytes 512 * 1024
  @connect_timeout_ms 5_000
  @websocket_close_code 1000
  @position_interval_ms 250
  @playback_bytes_per_second 48_000
  @playback_bytes_per_millisecond 48

  @type option :: {:model, String.t()} | {:call_id, String.t()}
  @type options :: [option()]

  defmodule Utterance do
    @moduledoc false

    @type t :: %__MODULE__{item_id: String.t(), started?: boolean()}

    defstruct [:item_id, started?: false]
  end

  defmodule ToolCall do
    @moduledoc false

    @type t :: %__MODULE__{
            call_id: String.t(),
            resp_id: String.t(),
            item_id: String.t(),
            name: String.t(),
            timer: reference() | nil,
            token: reference(),
            started_at: integer()
          }

    defstruct [:call_id, :resp_id, :item_id, :name, :timer, :token, :started_at]
  end

  defmodule State do
    @moduledoc false

    @type output_status :: :generating | :ended | :closed

    @type output :: %{
            resp_id: String.t(),
            item_id: String.t(),
            bytes_sent: non_neg_integer(),
            started_at_ms: integer(),
            status: output_status(),
            final_position_sent?: boolean(),
            final_position_ms: number() | nil
          }

    @type t :: %__MODULE__{
            call_id: String.t(),
            model: String.t() | nil,
            config: SonioxOpenaiBridge.Config.t(),
            omnio: term(),
            omnio_ref: term() | nil,
            session_update: map() | nil,
            last_session_event: map() | nil,
            session_updated?: boolean(),
            outputs: %{optional(non_neg_integer()) => output()},
            active_output: non_neg_integer() | nil,
            user_utterance: SonioxOpenaiBridge.Realtime.Handler.Utterance.t() | nil,
            tool_calls: %{
              optional(String.t()) => SonioxOpenaiBridge.Realtime.Handler.ToolCall.t()
            },
            input_audio_bytes: non_neg_integer(),
            output_audio_bytes: non_neg_integer(),
            tool_count: non_neg_integer(),
            next_id: pos_integer(),
            client_queue: [{:text | :binary, binary()}],
            queued_client_bytes: non_neg_integer(),
            flush_timer: reference() | nil,
            flush_token: reference() | nil,
            started_at_ms: integer(),
            max_call_timer: reference() | nil,
            position_timer: reference() | nil,
            position_token: reference() | nil,
            end_reason: atom() | nil
          }

    defstruct [
      :call_id,
      :model,
      :config,
      :omnio,
      :omnio_ref,
      :session_update,
      :last_session_event,
      :active_output,
      :user_utterance,
      :started_at_ms,
      :max_call_timer,
      :position_timer,
      :position_token,
      :end_reason,
      session_updated?: false,
      outputs: %{},
      tool_calls: %{},
      input_audio_bytes: 0,
      output_audio_bytes: 0,
      tool_count: 0,
      next_id: 1,
      client_queue: [],
      queued_client_bytes: 0,
      flush_timer: nil,
      flush_token: nil
    ]
  end

  @doc """
  Refuses `/v1/realtime` when Omnio is not configured or the call cap is reached,
  otherwise upgrades the connection to the call WebSock handler.
  """
  @spec upgrade(Plug.Conn.t()) :: Plug.Conn.t()
  def upgrade(conn) do
    config = Application.fetch_env!(@app, Config)

    case config.omnio_api_key do
      nil ->
        refuse(conn, 503, "realtime is disabled: SONIOX_OMNIO_API_KEY is not set")

      _key ->
        model = query_model(conn)
        call_id = generate_call_id()
        register_call(call_id)

        if Registry.count(@call_registry) > config.omnio_max_calls do
          Registry.unregister(@call_registry, call_id)
          Telemetry.call_rejected()
          refuse(conn, 429, "too many active calls")
        else
          WebSockAdapter.upgrade(conn, __MODULE__, [model: model, call_id: call_id], [])
        end
    end
  end

  defp register_call(call_id) do
    case Registry.register(@call_registry, call_id, nil) do
      {:ok, _} -> :ok
      {:error, {:already_registered, pid}} when pid == self() -> :ok
    end
  end

  @doc """
  Starts the call process and opens the Omnio connection for the requested model.
  """
  @spec init(options()) :: WebSock.handle_result()
  @impl WebSock
  def init(opts) do
    config = Application.fetch_env!(@app, Config)
    call_id = Keyword.get(opts, :call_id) || generate_call_id()
    model = Keyword.get(opts, :model)

    started_at_ms = System.monotonic_time(:millisecond)
    timer = Process.send_after(self(), :max_call_duration, max_call_duration_ms())

    state = %State{
      call_id: call_id,
      model: model,
      config: config,
      started_at_ms: started_at_ms,
      max_call_timer: timer
    }

    Logger.info("call started",
      endpoint: "/v1/realtime",
      call_id: call_id,
      model: model,
      voice: config.omnio_voice
    )

    Telemetry.call_started()

    case connect_omnio(state) do
      {:ok, state} ->
        case push_client(state, [Translate.session_created(model: model)]) do
          {:ok, state} -> {:ok, state}
          stop -> stop
        end

      {:error, _reason} ->
        fail_call(
          state,
          :omnio_connect_failed,
          Translate.error_event("omnio_connect_failed", "could not connect to Omnio")
        )
    end
  end

  @doc """
  Handles one frame from the Open WebUI client.

  Text frames carry JSON events such as `session.update`; binary frames are not
  part of the client protocol.
  """
  @spec handle_in({binary(), opcode: :text | :binary}, State.t()) :: WebSock.handle_result()
  @impl WebSock
  def handle_in({payload, opcode: :text}, state) do
    case JSON.decode(payload) do
      {:ok, event} ->
        dispatch_client_event(event, state)

      {:error, _reason} ->
        push_client(
          state,
          [Translate.error_event("invalid_json", "client message must be JSON")]
        )
    end
  end

  def handle_in({_payload, opcode: :binary}, state) do
    Logger.debug("ignoring binary client frame", call_id: state.call_id)
    {:ok, state}
  end

  defp dispatch_client_event(%{"type" => "session.update"} = event, state) do
    handle_session_update(event, state)
  end

  defp dispatch_client_event(%{"type" => "input_audio_buffer.append"} = event, state) do
    handle_client_append(event, state)
  end

  defp dispatch_client_event(%{"type" => "conversation.item.truncate"} = event, state) do
    handle_client_truncate(event, state)
  end

  defp dispatch_client_event(%{"type" => "conversation.item.create"} = event, state) do
    handle_client_item_create(event, state)
  end

  defp dispatch_client_event(%{"type" => "response.cancel"}, state) do
    handle_client_cancel(state)
  end

  defp dispatch_client_event(%{"type" => type}, state) when is_binary(type) do
    Logger.debug("ignoring client event", call_id: state.call_id, event: type)
    {:ok, state}
  end

  defp dispatch_client_event(_other, state), do: {:ok, state}

  @doc """
  Handles Omnio socket data, timers and call lifecycle messages.
  """
  @spec handle_info(term(), State.t()) :: WebSock.handle_result()
  @impl WebSock
  def handle_info(:flush_client_queue, state), do: flush_queued_frames(state)

  def handle_info({:flush_client_queue, token}, %State{flush_token: token} = state) do
    flush_queued_frames(state)
  end

  def handle_info({:flush_client_queue, _stale_token}, state), do: {:ok, state}

  def handle_info(
        {:position_tick, token, output_index},
        %State{position_token: token, active_output: output_index} = state
      ) do
    send_position_tick(state, output_index, token)
  end

  def handle_info({:position_tick, _stale_token, _output_index}, state), do: {:ok, state}

  def handle_info({:tool_timeout, call_id, token}, state) do
    case Map.fetch(state.tool_calls, call_id) do
      {:ok, %ToolCall{token: ^token} = tool_call} ->
        cancel_tool_call(state, tool_call)

      _other ->
        {:ok, state}
    end
  end

  def handle_info(:max_call_duration, state) do
    fail_call(
      state,
      :max_call_duration,
      Translate.error_event("max_call_duration", "call exceeded the maximum duration")
    )
  end

  def handle_info({tag, socket, data}, %State{omnio: %{socket: socket}} = state)
      when tag in [:tcp, :ssl] do
    handle_omnio_stream_data({tag, socket, data}, state)
  end

  def handle_info({tag, socket}, %State{omnio: %{socket: socket}} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    fail_call(
      state,
      :omnio_closed,
      Translate.error_event("omnio_closed", "Omnio closed the connection")
    )
  end

  def handle_info({tag, socket, _reason}, %State{omnio: %{socket: socket}} = state)
      when tag in [:tcp_error, :ssl_error] do
    fail_call(
      state,
      :omnio_connection_error,
      Translate.error_event("omnio_connection_error", "Omnio connection failed")
    )
  end

  def handle_info(_message, state) do
    {:ok, state}
  end

  defp flush_queued_frames(state) do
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

  @doc """
  Closes the Omnio socket and writes the call end log line.
  """
  @spec terminate(WebSock.close_reason(), State.t()) :: :ok
  @impl WebSock
  def terminate(reason, state) do
    _ = finalize(state, termination_reason(reason))
    :ok
  end

  defp handle_client_truncate(event, state) do
    case find_output_by_item_id(state, Map.get(event, "item_id")) do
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

  defp send_truncate_position(state, output_index, audio_end_ms, position) do
    case send_position(state, position) do
      {:ok, state} ->
        state =
          update_output(state, output_index, fn output ->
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
        |> clear_active_output_state(output_index)
        |> update_output(output_index, &%{&1 | status: :closed})

      %{status: :generating} ->
        state
    end
  end

  defp handle_client_cancel(%State{active_output: nil} = state), do: {:ok, state}

  defp handle_client_cancel(state) do
    case send_omnio(state, Translate.cancel_response()) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        fail_call(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not cancel Omnio output")
        )
    end
  end

  defp handle_client_append(event, state) do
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
        push_client(state, [error])
    end
  end

  defp ensure_create_then_send_audio(chunks, %State{session_update: nil} = state) do
    session_event =
      state.last_session_event || %{"type" => "session.update", "session" => %{}}

    opts = [
      default_voice: state.config.omnio_voice,
      max_duration_ms: max_call_duration_ms(),
      tool_timeout_s: state.config.omnio_tool_timeout_s
    ]

    case Translate.build_create(session_event, opts) do
      {:error, error} ->
        fail_call(state, :session_too_large, error)

      {:ok, create} ->
        case send_create(session_event, create, state) do
          {:ok, state} -> send_audio_chunks(chunks, state)
          stop -> stop
        end
    end
  end

  defp ensure_create_then_send_audio(chunks, state), do: send_audio_chunks(chunks, state)

  defp send_audio_chunks([], state), do: {:ok, state}

  defp send_audio_chunks([chunk | rest], state) do
    case send_omnio_frame(state, {:binary, chunk}) do
      {:ok, state} ->
        state = %{state | input_audio_bytes: state.input_audio_bytes + byte_size(chunk)}
        send_audio_chunks(rest, state)

      {:error, _reason, state} ->
        fail_call(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send audio to Omnio")
        )
    end
  end

  defp handle_session_update(event, %State{session_update: nil} = state) do
    case Translate.validate_session_update(event) do
      {:error, error} ->
        normalized = Translate.pcm16_session_update(event)
        push_client(%{state | last_session_event: normalized}, [error])

      :ok ->
        build_and_send_create(event, state)
    end
  end

  defp handle_session_update(_event, state) do
    push_client(
      state,
      [
        Translate.error_event(
          "session_already_configured",
          "session.update was already sent"
        )
      ]
    )
  end

  defp build_and_send_create(event, state) do
    opts = [
      default_voice: state.config.omnio_voice,
      max_duration_ms: max_call_duration_ms(),
      tool_timeout_s: state.config.omnio_tool_timeout_s
    ]

    case Translate.build_create(event, opts) do
      {:error, error} ->
        fail_call(state, :session_too_large, error)

      {:ok, create} ->
        send_create(event, create, state)
    end
  end

  defp send_create(event, create, state) do
    log_voice_fallback(event, create, state)
    state = %{state | session_update: event}

    case send_omnio(state, create) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        fail_call(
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

  defp handle_omnio_stream_data(message, state) do
    case Mint.WebSocket.stream(state.omnio.conn, message) do
      {:ok, conn, responses} ->
        state = put_omnio_conn(state, conn)
        process_omnio_responses(state, responses)

      {:error, conn, _reason, responses} ->
        state = put_omnio_conn(state, conn)
        handle_stream_error_responses(state, responses)

      :unknown ->
        {:ok, state}
    end
  end

  defp handle_stream_error_responses(state, responses) do
    case process_omnio_responses(state, responses) do
      {:stop, _reason, _code, _messages, _state} = stop ->
        stop

      _result ->
        fail_call(
          state,
          :omnio_connection_error,
          Translate.error_event("omnio_connection_error", "Omnio connection failed")
        )
    end
  end

  defp put_omnio_conn(state, conn), do: %{state | omnio: %{state.omnio | conn: conn}}

  defp process_omnio_responses(state, responses) do
    case apply_omnio_responses(responses, state, []) do
      {:ok, state, []} -> {:ok, state}
      {:ok, state, messages} -> {:push, messages, state}
      {:stop, reason, code, messages, state} -> {:stop, reason, code, messages, state}
    end
  end

  defp apply_omnio_responses([], state, messages), do: {:ok, state, messages}

  defp apply_omnio_responses([{:data, ref, data} | rest], state, messages)
       when ref == state.omnio_ref do
    case Mint.WebSocket.decode(state.omnio.ws, data) do
      {:ok, ws, frames} ->
        state = %{state | omnio: %{state.omnio | ws: ws}}

        case process_omnio_frames(frames, state, messages) do
          {:ok, state, messages} -> apply_omnio_responses(rest, state, messages)
          {:stop, reason, code, messages, state} -> {:stop, reason, code, messages, state}
        end

      {:error, _ws, _reason} ->
        fail_call(
          state,
          :omnio_decode_error,
          Translate.error_event("omnio_decode_error", "could not decode Omnio frame")
        )
    end
  end

  defp apply_omnio_responses([_other | rest], state, messages) do
    apply_omnio_responses(rest, state, messages)
  end

  defp process_omnio_frames([], state, messages), do: {:ok, state, messages}

  defp process_omnio_frames([frame | rest], state, messages) do
    case handle_omnio_frame(frame, state) do
      {:ok, state} ->
        process_omnio_frames(rest, state, messages)

      {:stop, reason, code, new_messages, state} ->
        {:stop, reason, code, messages ++ new_messages, state}
    end
  end

  defp handle_omnio_frame({:text, payload}, state) do
    case JSON.decode(payload) do
      {:ok, %{"type" => type} = message} when is_binary(type) ->
        handle_omnio_message(type, message, state)

      {:ok, _other} ->
        {:ok, state}

      {:error, _reason} ->
        fail_call(
          state,
          :omnio_invalid_json,
          Translate.error_event("omnio_invalid_json", "Omnio sent invalid JSON")
        )
    end
  end

  defp handle_omnio_frame({:ping, data}, state) do
    case send_omnio_frame(state, {:pong, data}) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        fail_call(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not answer Omnio ping")
        )
    end
  end

  defp handle_omnio_frame({:pong, _data}, state), do: {:ok, state}

  defp handle_omnio_frame({:binary, _data}, state) do
    Logger.debug("ignoring Omnio binary frame", call_id: state.call_id)
    {:ok, state}
  end

  defp handle_omnio_frame({:close, _code, _reason}, state) do
    fail_call(
      state,
      :omnio_closed,
      Translate.error_event("omnio_closed", "Omnio closed the connection")
    )
  end

  defp handle_omnio_frame({:error, _reason}, state) do
    fail_call(
      state,
      :omnio_decode_error,
      Translate.error_event("omnio_decode_error", "could not decode Omnio frame")
    )
  end

  defp handle_omnio_message(type, message, state)
       when type in ["interaction_ready", "error", "interaction_ended"] do
    handle_lifecycle_message(type, message, state)
  end

  defp handle_omnio_message(type, message, state)
       when type in ["user_hearing", "user_input"] do
    handle_user_message(type, message, state)
  end

  defp handle_omnio_message(type, message, state)
       when type in [
              "agent_output_start",
              "agent_output_end",
              "agent_output_cancel",
              "agent_output_heard"
            ] do
    handle_output_lifecycle(type, message, state)
  end

  defp handle_omnio_message(type, message, state)
       when type in ["agent_output_text", "agent_output_text_end", "agent_output_audio"] do
    handle_output_content(type, message, state)
  end

  defp handle_omnio_message(type, message, state)
       when type in ["tool_call", "tool_cancel"] do
    handle_tool_message(type, message, state)
  end

  defp handle_omnio_message(type, _message, state) do
    Logger.debug("ignoring Omnio message", call_id: state.call_id, event: type)
    {:ok, state}
  end

  defp handle_lifecycle_message(
         "interaction_ready",
         _message,
         %State{session_update: nil} = state
       ) do
    {:ok, state}
  end

  defp handle_lifecycle_message(
         "interaction_ready",
         _message,
         %State{session_updated?: true} = state
       ) do
    {:ok, state}
  end

  defp handle_lifecycle_message(
         "interaction_ready",
         _message,
         %State{session_update: event} = state
       ) do
    session = Map.get(event, "session", %{})
    state = %{state | session_updated?: true}
    push_client(state, [Translate.session_updated(session)])
  end

  defp handle_lifecycle_message("error", _message, state) do
    fail_call(
      state,
      :omnio_error,
      Translate.error_event("omnio_error", "Omnio reported an error")
    )
  end

  defp handle_lifecycle_message("interaction_ended", _message, state) do
    fail_call(
      state,
      :interaction_ended,
      Translate.error_event("interaction_ended", "Omnio ended the interaction unexpectedly")
    )
  end

  defp handle_user_message("user_hearing", message, %State{user_utterance: nil} = state) do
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
    push_events(%{state | user_utterance: nil}, events)
  end

  defp handle_output_lifecycle("agent_output_start", message, state) do
    case Map.get(message, "output_index") do
      output_index when is_integer(output_index) ->
        {resp_id, state} = allocate_id(state, "resp")
        {item_id, state} = allocate_id(state, "item")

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
        push_events(state, Translate.output_started(message, resp_id, item_id))

      _other ->
        Logger.debug("ignoring Omnio output start", call_id: state.call_id)
        {:ok, state}
    end
  end

  defp handle_output_lifecycle("agent_output_end", message, state) do
    output_index = message["output_index"]

    case Map.fetch(state.outputs, output_index) do
      {:ok, %{status: :generating} = output} ->
        events = Translate.output_ended(message, output.resp_id, output.item_id)
        state = update_output(state, output_index, &%{&1 | status: :ended})
        handle_output_end(output_index, output, state, events)

      _other ->
        ignore_unknown_output("agent_output_end", message, state)
    end
  end

  defp handle_output_lifecycle("agent_output_cancel", message, state) do
    output_index = message["output_index"]

    case Map.fetch(state.outputs, output_index) do
      {:ok, %{status: :generating} = output} ->
        case send_final_position(state, output_index, output) do
          {:ok, state} ->
            state = close_output(state, output_index)

            push_events(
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

  defp handle_output_lifecycle("agent_output_heard", message, state) do
    case Map.fetch(state.outputs, message["output_index"]) do
      {:ok, output} ->
        message = Map.put(message, "audio_end_ms", output.final_position_ms)
        push_events(state, Translate.output_heard(message, output.resp_id, output.item_id))

      :error ->
        ignore_unknown_output("agent_output_heard", message, state)
    end
  end

  defp handle_output_content("agent_output_text", message, state) do
    with_output(state, message, fn output ->
      push_events(state, Translate.output_text(message, output.resp_id, output.item_id))
    end)
  end

  defp handle_output_content("agent_output_text_end", message, state) do
    with_output(state, message, fn output ->
      push_events(state, Translate.output_text_end(message, output.resp_id, output.item_id))
    end)
  end

  defp handle_output_content("agent_output_audio", message, state) do
    with_output(state, message, fn output ->
      output_index = message["output_index"]
      decoded = decoded_audio_bytes(message["audio"])
      updated = %{output | bytes_sent: output.bytes_sent + decoded}

      state = %{
        state
        | outputs: Map.put(state.outputs, output_index, updated),
          output_audio_bytes: state.output_audio_bytes + decoded
      }

      push_events(state, Translate.output_audio(message, output.resp_id, output.item_id))
    end)
  end

  defp handle_tool_message("tool_call", message, state) do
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

  defp handle_tool_message("tool_cancel", %{"call_id" => call_id}, state)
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

  defp handle_tool_message("tool_cancel", _message, state) do
    Logger.debug("ignoring Omnio tool cancel", call_id: state.call_id, event: "tool_cancel")
    {:ok, state}
  end

  defp start_tool_call(message, call_id, name, state) do
    {resp_id, state} = allocate_id(state, "resp")
    {item_id, state} = allocate_id(state, "item")
    tool_call = new_tool_call(call_id, name, resp_id, item_id, state.config)
    state = put_tool_call(state, tool_call)

    Logger.debug("tool call started",
      call_id: state.call_id,
      event: "tool_call"
    )

    push_events(state, Translate.tool_call(message, resp_id, item_id))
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

  defp handle_client_item_create(%{"item" => %{"type" => "function_call_output"}} = event, state) do
    handle_function_call_output(event, state)
  end

  defp handle_client_item_create(event, state) do
    Logger.debug("ignoring client event",
      call_id: state.call_id,
      event: event["type"]
    )

    {:ok, state}
  end

  defp handle_function_call_output(event, state) do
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
        push_client(state, [error])
    end
  end

  defp tool_name_for(%{"item" => %{"call_id" => call_id}}, state) when is_binary(call_id) do
    case Map.fetch(state.tool_calls, call_id) do
      {:ok, tool_call} -> tool_call.name
      :error -> nil
    end
  end

  defp tool_name_for(_event, _state), do: nil

  defp send_tool_result(tool_result, tool_call, state) do
    case send_omnio(state, tool_result) do
      {:ok, state} ->
        push_events(state, Translate.tool_call_done(tool_call.resp_id))

      {:error, _reason, state} ->
        fail_call(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send tool result to Omnio")
        )
    end
  end

  defp cancel_tool_call(state, %ToolCall{} = tool_call) do
    state = finish_tool_call(state, tool_call)
    push_events(state, Translate.tool_cancel(%{}, tool_call.resp_id, tool_call.item_id))
  end

  defp finish_tool_call(state, %ToolCall{} = tool_call) do
    cancel_timer(tool_call.timer)
    duration = System.monotonic_time() - tool_call.started_at
    Telemetry.tool_call_finished(duration)
    %{state | tool_calls: Map.delete(state.tool_calls, tool_call.call_id)}
  end

  defp handle_output_end(output_index, %{final_position_sent?: true}, state, events) do
    state = close_output(state, output_index)
    push_events(state, events)
  end

  defp handle_output_end(output_index, output, state, events) do
    now_ms = System.monotonic_time(:millisecond)

    if playback_finished?(output, now_ms) do
      case send_final_position(state, output_index, output) do
        {:ok, state} ->
          state = close_output(state, output_index)
          push_events(state, events)

        stop ->
          stop
      end
    else
      push_events(state, events)
    end
  end

  defp close_output(state, output_index) do
    state = stop_output_position_timer(state, output_index)
    state = update_output(state, output_index, &%{&1 | status: :closed})
    clear_active_output_state(state, output_index)
  end

  defp clear_active_output_state(state, output_index) do
    case state.active_output do
      ^output_index -> %{state | active_output: nil}
      _other -> state
    end
  end

  defp update_output(state, output_index, fun) do
    %{state | outputs: Map.update!(state.outputs, output_index, fun)}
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
         update_output(state, output_index, fn current ->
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
    case send_omnio(state, position) do
      {:ok, state} ->
        {:ok, state}

      {:error, _reason, state} ->
        fail_call(
          state,
          :omnio_send_failed,
          Translate.error_event("omnio_send_failed", "could not send position to Omnio")
        )
    end
  end

  defp send_position_tick(state, output_index, token) do
    case Map.fetch(state.outputs, output_index) do
      {:ok, %{status: :generating} = output} ->
        send_cadence_position(state, output_index, output, token)

      {:ok, %{status: :ended} = output} ->
        send_ended_output_tick(state, output_index, output, token)

      _other ->
        {:ok, stop_position_timer(state)}
    end
  end

  defp send_ended_output_tick(state, output_index, output, token) do
    now_ms = System.monotonic_time(:millisecond)

    if playback_finished?(output, now_ms) do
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

  defp playback_finished?(output, now_ms) do
    elapsed_ms = max(now_ms - output.started_at_ms, 0)
    elapsed_ms * @playback_bytes_per_millisecond >= output.bytes_sent
  end

  defp played_seconds(output, now_ms) do
    bytes_s = output.bytes_sent / @playback_bytes_per_second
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
        position_interval_ms()
      )

    %{state | position_timer: timer, position_token: token}
  end

  defp stop_position_timer(state) do
    cancel_timer(state.position_timer)
    %{state | position_timer: nil, position_token: nil}
  end

  defp stop_output_position_timer(state, output_index) do
    case state.active_output do
      ^output_index -> stop_position_timer(state)
      _other -> state
    end
  end

  defp find_output_by_item_id(state, item_id) do
    case Enum.find(state.outputs, fn {_index, output} -> output.item_id == item_id end) do
      {output_index, output} -> {:ok, output_index, output}
      nil -> :error
    end
  end

  defp handle_user_hearing(message, text, state) do
    {utterance, state} = ensure_utterance(state)

    events =
      Translate.user_hearing(message,
        item_id: utterance.item_id,
        started?: utterance.started?
      )

    utterance = %{utterance | started?: text != ""}
    push_events(%{state | user_utterance: utterance}, events)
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

  defp ensure_utterance(%State{user_utterance: %Utterance{} = utterance} = state),
    do: {utterance, state}

  defp ensure_utterance(state) do
    {item_id, state} = allocate_id(state, "item")
    {%Utterance{item_id: item_id}, state}
  end

  defp current_utterance(%State{user_utterance: %Utterance{} = utterance} = state),
    do: {utterance.item_id, utterance.started?, state}

  defp current_utterance(state) do
    {item_id, state} = allocate_id(state, "item")
    {item_id, false, state}
  end

  defp allocate_id(state, prefix) do
    id = "#{prefix}_#{state.next_id}"
    {id, %{state | next_id: state.next_id + 1}}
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

  defp push_events(state, []), do: {:ok, state}
  defp push_events(state, events), do: push_client(state, events)

  defp push_client(state, events) do
    frames = Enum.map(events, fn event -> {:text, JSON.encode!(event)} end)
    bytes = Enum.sum(for {:text, payload} <- frames, do: byte_size(payload))
    queued = state.queued_client_bytes + bytes

    if queued > @max_queued_client_bytes do
      fail_call(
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

  defp arm_flush_timer(%State{flush_timer: nil} = state) do
    token = make_ref()
    timer = Process.send_after(self(), {:flush_client_queue, token}, 2)
    {:ok, %{state | flush_timer: timer, flush_token: token}}
  end

  defp arm_flush_timer(state), do: {:ok, state}

  defp fail_call(state, reason, error) do
    if omnio_failure?(reason) do
      Telemetry.upstream_error("omnio", Atom.to_string(reason))
    end

    if state.flush_timer, do: _ = Process.cancel_timer(state.flush_timer)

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

  defp finalize(%State{end_reason: nil} = state, reason) do
    duration_ms = System.monotonic_time(:millisecond) - state.started_at_ms
    duration_native = System.convert_time_unit(duration_ms, :millisecond, :native)
    reason_string = Atom.to_string(reason)

    cancel_call_timers(state)
    finish_remaining_tool_calls(state.tool_calls)
    close_omnio(state)
    log_call_ended(state, reason_string, duration_ms)
    Telemetry.call_ended(reason_string, duration_native)
    reset_call_state(state, reason)
  end

  defp finalize(state, _reason), do: state

  defp cancel_call_timers(state) do
    cancel_timer(state.max_call_timer)
    cancel_timer(state.position_timer)
  end

  defp finish_remaining_tool_calls(tool_calls) do
    Enum.each(tool_calls, fn {_call_id, tool_call} ->
      cancel_timer(tool_call.timer)
      Telemetry.tool_call_finished(System.monotonic_time() - tool_call.started_at)
    end)
  end

  defp log_call_ended(state, reason_string, duration_ms) do
    Logger.info("call ended",
      endpoint: "/v1/realtime",
      call_id: state.call_id,
      duration_ms: duration_ms,
      reason: reason_string,
      input_audio_seconds: Float.round(state.input_audio_bytes / @playback_bytes_per_second, 3),
      output_audio_seconds: Float.round(state.output_audio_bytes / @playback_bytes_per_second, 3),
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

  defp close_omnio(%State{omnio: %{conn: conn, ws: ws}} = state) do
    ref = state.omnio_ref

    case Mint.WebSocket.encode(ws, :close) do
      {:ok, _ws, data} ->
        case Mint.WebSocket.stream_request_body(conn, ref, data) do
          {:ok, conn} -> _ = Mint.HTTP.close(conn)
          {:error, conn, _reason} -> _ = Mint.HTTP.close(conn)
        end

      {:error, _ws, _reason} ->
        _ = Mint.HTTP.close(conn)
    end

    :ok
  end

  defp close_omnio(_state), do: :ok

  defp send_omnio(state, message) do
    send_omnio_frame(state, {:text, JSON.encode!(message)})
  end

  defp send_omnio_frame(%State{omnio: %{ws: ws} = omnio} = state, frame) do
    case Mint.WebSocket.encode(ws, frame) do
      {:ok, ws, data} ->
        stream_encoded_frame(%{state | omnio: %{omnio | ws: ws}}, data)

      {:error, ws, reason} ->
        {:error, reason, %{state | omnio: %{omnio | ws: ws}}}
    end
  end

  defp send_omnio_frame(state, _frame), do: {:error, :not_connected, state}

  defp stream_encoded_frame(state, data) do
    case Mint.WebSocket.stream_request_body(state.omnio.conn, state.omnio_ref, data) do
      {:ok, conn} ->
        {:ok, put_omnio_conn(state, conn)}

      {:error, conn, reason} ->
        {:error, reason, put_omnio_conn(state, conn)}
    end
  end

  defp connect_omnio(state) do
    uri = URI.parse(Application.fetch_env!(@app, :omnio_base_url))
    {connect_scheme, ws_scheme} = schemes(uri.scheme)
    port = uri.port || default_port(connect_scheme)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    headers = [{"authorization", "Bearer " <> state.config.omnio_api_key}]
    deadline = System.monotonic_time(:millisecond) + @connect_timeout_ms

    case Mint.HTTP.connect(connect_scheme, uri.host, port,
           protocols: [:http1],
           mode: :passive,
           transport_opts: [timeout: @connect_timeout_ms]
         ) do
      {:ok, conn} ->
        upgrade_omnio(conn, ws_scheme, path, headers, deadline, state)

      {:error, _reason} ->
        {:error, :connect_failed}
    end
  end

  defp upgrade_omnio(conn, ws_scheme, path, headers, deadline, state) do
    case Mint.WebSocket.upgrade(ws_scheme, conn, path, headers) do
      {:ok, conn, ref} ->
        case await_upgrade(conn, ref, nil, nil, deadline) do
          {:ok, conn, 101, response_headers} ->
            activate_omnio(conn, ref, response_headers, connect_scheme(ws_scheme), state)

          {:ok, conn, _status, _headers} ->
            _ = Mint.HTTP.close(conn)
            {:error, :upgrade_failed}

          {:error, _reason} ->
            {:error, :upgrade_failed}
        end

      {:error, conn, _reason} ->
        _ = Mint.HTTP.close(conn)
        {:error, :upgrade_failed}
    end
  end

  defp await_upgrade(conn, ref, status, headers, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0,
      do: upgrade_timeout(conn),
      else: recv_upgrade(conn, ref, status, headers, deadline, remaining)
  end

  defp upgrade_timeout(conn) do
    _ = Mint.HTTP.close(conn)
    {:error, :timeout}
  end

  defp recv_upgrade(conn, ref, status, headers, deadline, remaining) do
    case Mint.HTTP.recv(conn, 0, remaining) do
      {:ok, conn, responses} ->
        {status, headers, done?} = collect_upgrade(responses, ref, status, headers)
        finish_upgrade(conn, ref, status, headers, deadline, done?)

      {:error, conn, _reason, _responses} ->
        _ = Mint.HTTP.close(conn)
        {:error, :closed}
    end
  end

  defp finish_upgrade(conn, ref, status, headers, deadline, false) do
    await_upgrade(conn, ref, status, headers, deadline)
  end

  defp finish_upgrade(conn, _ref, status, headers, _deadline, true) do
    {:ok, conn, status, headers || []}
  end

  defp collect_upgrade(responses, ref, status, headers) do
    Enum.reduce(responses, {status, headers, false}, fn
      {:status, ^ref, value}, {_status, headers, _done?} ->
        {value, headers, false}

      {:headers, ^ref, value}, {status, _headers, _done?} ->
        {status, value, false}

      {:done, ^ref}, {status, headers, _done?} ->
        {status, headers, true}

      _other, acc ->
        acc
    end)
  end

  defp activate_omnio(conn, ref, response_headers, transport, state) do
    case Mint.HTTP.set_mode(conn, :active) do
      {:ok, conn} ->
        case Mint.WebSocket.new(conn, ref, 101, response_headers, mode: :active) do
          {:ok, conn, ws} ->
            socket = Mint.HTTP.get_socket(conn)

            {:ok,
             %{
               state
               | omnio: %{conn: conn, ws: ws, socket: socket, transport: transport},
                 omnio_ref: ref
             }}

          {:error, conn, _reason} ->
            _ = Mint.HTTP.close(conn)
            {:error, :upgrade_failed}
        end

      {:error, _reason} ->
        _ = Mint.HTTP.close(conn)
        {:error, :upgrade_failed}
    end
  end

  defp schemes("wss"), do: {:https, :wss}
  defp schemes("ws"), do: {:http, :ws}

  defp default_port(:https), do: 443
  defp default_port(:http), do: 80

  defp connect_scheme(:wss), do: :ssl
  defp connect_scheme(:ws), do: :tcp

  defp query_model(conn) do
    conn = fetch_query_params(conn)

    case conn.query_params["model"] do
      value when is_binary(value) and value != "" -> value
      _other -> nil
    end
  end

  defp refuse(conn, status, message) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(%{error: %{message: message, type: "bridge_error"}}))
  end

  defp generate_call_id do
    "call_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
  end

  defp max_call_duration_ms do
    Application.get_env(@app, :max_call_duration_ms, @default_max_call_duration_ms)
  end

  defp position_interval_ms do
    Application.get_env(@app, :position_interval_ms, @position_interval_ms)
  end

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer)

  defp termination_reason(:normal), do: :client_closed
  defp termination_reason(:remote), do: :client_closed
  defp termination_reason(:shutdown), do: :shutdown
  defp termination_reason(:timeout), do: :client_timeout
  defp termination_reason({:error, _reason}), do: :client_error
  defp termination_reason(_reason), do: :client_closed
end

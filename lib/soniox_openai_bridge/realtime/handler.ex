defmodule SonioxOpenaiBridge.Realtime.Handler do
  @moduledoc """
  WebSock handler and Call process for one `/v1/realtime` call.

  One process owns both the client WebSocket and the Omnio Mint.WebSocket connection
  (ADR 0003), along with its timers and generated IDs. Protocol translation lives in
  `SonioxOpenaiBridge.Realtime.Translate`; this module only wires the WebSock
  callbacks and Omnio socket messages to the focused realtime modules.
  """

  @behaviour WebSock

  import Plug.Conn

  require Logger

  alias SonioxOpenaiBridge.{Config, Telemetry}

  alias SonioxOpenaiBridge.Realtime.{
    Admission,
    CallLifecycle,
    CallState,
    ClientEvents,
    ClientQueue,
    OmnioProtocol,
    OmnioTransport,
    Outputs,
    Tools,
    Translate
  }

  @app :soniox_openai_bridge

  @type option :: {:model, String.t()} | {:call_id, String.t()}
  @type options :: [option()]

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

        case Admission.admit(config.omnio_max_calls) do
          {:ok, call_id} ->
            WebSockAdapter.upgrade(conn, __MODULE__, [model: model, call_id: call_id], [])

          :at_capacity ->
            Telemetry.call_rejected()
            refuse(conn, 429, "too many active calls")
        end
    end
  end

  @doc """
  Starts the call process and opens the Omnio connection for the requested model.
  """
  @spec init(options()) :: WebSock.handle_result()
  @impl WebSock
  def init(opts) do
    config = Application.fetch_env!(@app, Config)
    call_id = Keyword.get(opts, :call_id) || Admission.generate_call_id()
    model = Keyword.get(opts, :model)

    started_at_ms = System.monotonic_time(:millisecond)
    timer = Process.send_after(self(), :max_call_duration, CallState.max_call_duration_ms())

    state = %CallState{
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

    case OmnioTransport.connect(state) do
      {:ok, state} ->
        case ClientQueue.push(state, [Translate.session_created(model: model)]) do
          {:ok, state} -> {:ok, state}
          stop -> stop
        end

      {:error, _reason} ->
        CallLifecycle.fail(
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
  @spec handle_in({binary(), opcode: :text | :binary}, CallState.t()) :: WebSock.handle_result()
  @impl WebSock
  def handle_in({payload, opcode: :text}, state) do
    ClientEvents.handle_text(payload, state)
  end

  def handle_in({_payload, opcode: :binary}, state) do
    Logger.debug("ignoring binary client frame", call_id: state.call_id)
    {:ok, state}
  end

  @doc """
  Handles Omnio socket data, timers and call lifecycle messages.
  """
  @spec handle_info(term(), CallState.t()) :: WebSock.handle_result()
  @impl WebSock
  def handle_info(:flush_client_queue, state), do: ClientQueue.flush(state)

  def handle_info({:flush_client_queue, token}, %CallState{flush_token: token} = state) do
    ClientQueue.flush(state)
  end

  def handle_info({:flush_client_queue, _stale_token}, state), do: {:ok, state}

  def handle_info(
        {:position_tick, token, output_index},
        %CallState{position_token: token, active_output: output_index} = state
      ) do
    Outputs.position_tick(state, output_index, token)
  end

  def handle_info({:position_tick, _stale_token, _output_index}, state), do: {:ok, state}

  def handle_info({:tool_timeout, call_id, token}, state) do
    Tools.handle_timeout(state, call_id, token)
  end

  def handle_info(:max_call_duration, state) do
    CallLifecycle.fail(
      state,
      :max_call_duration,
      Translate.error_event("max_call_duration", "call exceeded the maximum duration")
    )
  end

  def handle_info({tag, socket, data}, %CallState{omnio: %{socket: socket}} = state)
      when tag in [:tcp, :ssl] do
    OmnioProtocol.handle_stream_data(state, {tag, socket, data})
  end

  def handle_info({tag, socket}, %CallState{omnio: %{socket: socket}} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    OmnioProtocol.connection_closed(state)
  end

  def handle_info({tag, socket, _reason}, %CallState{omnio: %{socket: socket}} = state)
      when tag in [:tcp_error, :ssl_error] do
    OmnioProtocol.connection_error(state)
  end

  def handle_info(_message, state) do
    {:ok, state}
  end

  @doc """
  Closes the Omnio socket and writes the call end log line.
  """
  @spec terminate(WebSock.close_reason(), CallState.t()) :: :ok
  @impl WebSock
  def terminate(reason, state) do
    CallLifecycle.terminate(reason, state)
  end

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
end

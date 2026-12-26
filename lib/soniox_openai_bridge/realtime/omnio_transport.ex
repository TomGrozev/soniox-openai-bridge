defmodule SonioxOpenaiBridge.Realtime.OmnioTransport do
  @moduledoc false

  alias SonioxOpenaiBridge.Realtime.CallState

  @app :soniox_openai_bridge
  @connect_timeout_ms 5_000

  @type frame_result :: {:ok, CallState.t()} | {:error, term(), CallState.t()}
  @type stop_result :: {:stop, :normal, pos_integer(), [{:text, String.t()}], CallState.t()}
  @type stream_result ::
          {:ok, CallState.t()}
          | {:stream_error, CallState.t()}
          | {:decode_failed, CallState.t()}
          | stop_result()

  @spec connect(CallState.t()) :: {:ok, CallState.t()} | {:error, atom()}
  def connect(state) do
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

  @spec send_message(CallState.t(), map()) :: frame_result()
  def send_message(state, message) do
    send_frame(state, {:text, JSON.encode!(message)})
  end

  @spec send_frame(CallState.t(), Mint.WebSocket.frame()) :: frame_result()
  def send_frame(%CallState{omnio: %{ws: ws} = omnio} = state, frame) do
    case Mint.WebSocket.encode(ws, frame) do
      {:ok, ws, data} ->
        stream_encoded_frame(%{state | omnio: %{omnio | ws: ws}}, data)

      {:error, ws, reason} ->
        {:error, reason, %{state | omnio: %{omnio | ws: ws}}}
    end
  end

  def send_frame(state, _frame), do: {:error, :not_connected, state}

  @spec close(CallState.t()) :: :ok
  def close(%CallState{omnio: %{conn: conn, ws: ws}} = state) do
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

  def close(_state), do: :ok

  @doc false
  @spec stream(CallState.t(), term(), (Mint.WebSocket.frame(), CallState.t() ->
                                         {:ok, CallState.t()} | stop_result())) ::
          stream_result()
  def stream(state, message, frame_fun) do
    case Mint.WebSocket.stream(state.omnio.conn, message) do
      {:ok, conn, responses} ->
        state = put_omnio_conn(state, conn)
        apply_responses(responses, state, frame_fun)

      {:error, conn, _reason, responses} ->
        state = put_omnio_conn(state, conn)

        case apply_responses(responses, state, frame_fun) do
          {:ok, state} -> {:stream_error, state}
          other -> other
        end

      :unknown ->
        {:ok, state}
    end
  end

  defp apply_responses([], state, _frame_fun), do: {:ok, state}

  defp apply_responses([{:data, ref, data} | rest], state, frame_fun)
       when ref == state.omnio_ref do
    case Mint.WebSocket.decode(state.omnio.ws, data) do
      {:ok, ws, frames} ->
        state = %{state | omnio: %{state.omnio | ws: ws}}

        case apply_frames(frames, state, frame_fun) do
          {:ok, state} -> apply_responses(rest, state, frame_fun)
          other -> other
        end

      {:error, _ws, _reason} ->
        {:decode_failed, state}
    end
  end

  defp apply_responses([_other | rest], state, frame_fun) do
    apply_responses(rest, state, frame_fun)
  end

  defp apply_frames([], state, _frame_fun), do: {:ok, state}

  defp apply_frames([frame | rest], state, frame_fun) do
    case frame_fun.(frame, state) do
      {:ok, state} -> apply_frames(rest, state, frame_fun)
      stop -> stop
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

  defp stream_encoded_frame(state, data) do
    case Mint.WebSocket.stream_request_body(state.omnio.conn, state.omnio_ref, data) do
      {:ok, conn} ->
        {:ok, put_omnio_conn(state, conn)}

      {:error, conn, reason} ->
        {:error, reason, put_omnio_conn(state, conn)}
    end
  end

  defp put_omnio_conn(state, conn), do: %{state | omnio: %{state.omnio | conn: conn}}

  defp schemes("wss"), do: {:https, :wss}
  defp schemes("ws"), do: {:http, :ws}

  defp default_port(:https), do: 443
  defp default_port(:http), do: 80

  defp connect_scheme(:wss), do: :ssl
  defp connect_scheme(:ws), do: :tcp
end

defmodule SonioxOpenaiBridge.Speech.Pool do
  @moduledoc """
  Warm Soniox TTS WebSocket pool.

  Connections are kept open with keepalive frames, up to five concurrent
  streams share each connection, and callers past `SONIOX_TTS_MAX_STREAMS` wait
  in FIFO order. A 429 error is retried before the first audio chunk arrives.
  """

  use GenServer

  require Logger

  alias SonioxOpenaiBridge.{Config, Telemetry}

  @app :soniox_openai_bridge
  @websocket_path "/tts-websocket"
  @max_streams_per_connection 5
  @connect_timeout_ms 5_000
  @default_retry_delays_ms [500, 1_000, 2_000, 4_000]

  defmodule Connection do
    @moduledoc false
    defstruct [:id, :http, :ws, :ref, :socket, :streams, :keepalive_timer]
  end

  @type error :: %{status: pos_integer(), message: String.t()}

  @doc """
  Synthesizes `text` with the given Soniox TTS options, calling `on_chunk` with
  each decoded audio chunk as it arrives.
  """
  @spec synthesize(map(), String.t(), (binary() -> any())) :: :ok | {:error, error()}
  def synthesize(options, text, on_chunk)
      when is_map(options) and is_binary(text) and is_function(on_chunk, 1) do
    GenServer.call(__MODULE__, {:synthesize, options, text, on_chunk}, :infinity)
  end

  @doc """
  Starts the pool process.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, nil, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    {:ok, %{conns: %{}, active: %{}, by_stream: %{}, queue: :queue.new()}}
  end

  @impl true
  def handle_call({:synthesize, options, text, on_chunk}, from, state) do
    req = %{
      id: make_ref(),
      from: from,
      options: options,
      text: text,
      on_chunk: on_chunk,
      retries: 0,
      delivered?: false,
      stream_id: nil,
      conn_id: nil,
      timer: nil,
      status: :queued
    }

    if map_size(state.active) < max_streams() do
      state = put_active(state, req)
      {:noreply, start_attempt(state, req.id)}
    else
      {:noreply, %{state | queue: :queue.in(req, state.queue)}}
    end
  end

  @impl true
  def handle_info({tag, socket, _data} = message, state) when tag in [:tcp, :ssl] do
    case conn_by_socket(state, socket) do
      nil -> {:noreply, state}
      conn_id -> {:noreply, handle_socket_data(state, conn_id, message)}
    end
  end

  def handle_info({tag, socket}, state) when tag in [:tcp_closed, :ssl_closed] do
    case conn_by_socket(state, socket) do
      nil -> {:noreply, state}
      conn_id -> {:noreply, connection_failed(state, conn_id, "closed")}
    end
  end

  def handle_info({tag, socket, reason}, state) when tag in [:tcp_error, :ssl_error] do
    case conn_by_socket(state, socket) do
      nil -> {:noreply, state}
      conn_id -> {:noreply, connection_failed(state, conn_id, format_reason(reason))}
    end
  end

  def handle_info({:keepalive, conn_id}, state) do
    case state.conns[conn_id] do
      nil ->
        {:noreply, state}

      _conn ->
        case send_json(state, conn_id, %{"keep_alive" => true}) do
          {:ok, state} ->
            timer =
              Process.send_after(self(), {:keepalive, conn_id}, keepalive_interval_ms())

            {:noreply, update_conn(state, conn_id, &%{&1 | keepalive_timer: timer})}

          {:error, reason, state} ->
            {:noreply, connection_failed(state, conn_id, format_reason(reason))}
        end
    end
  end

  def handle_info({:retry, req_id}, state) do
    case state.active[req_id] do
      %{status: :retrying} -> {:noreply, start_attempt(state, req_id)}
      _other -> {:noreply, state}
    end
  end

  def handle_info({:stream_timeout, req_id, stream_id}, state) do
    case state.active[req_id] do
      %{stream_id: ^stream_id, status: :running} ->
        Telemetry.upstream_error("soniox_tts", "timeout")

        {:noreply,
         complete(state, req_id, {:error, %{status: 502, message: "Soniox TTS stream timed out"}})}

      _other ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def format_status(status) do
    Map.new(status, fn {key, value} -> {key, redact(value)} end)
  end

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.conns, fn {_id, conn} -> close_socket(conn) end)
    :ok
  end

  defp start_attempt(state, req_id) do
    req = Map.fetch!(state.active, req_id)

    case claim_connection(state) do
      {:ok, conn_id, state} ->
        attach_and_send(state, req, conn_id)

      {:error, reason, state} ->
        Telemetry.upstream_error("soniox_tts", "connection_failed")
        complete(state, req_id, {:error, connection_error(reason)})
    end
  end

  defp claim_connection(state) do
    case Enum.find(state.conns, fn {_conn_id, conn} ->
           map_size(conn.streams) < @max_streams_per_connection
         end) do
      {conn_id, _conn} -> {:ok, conn_id, state}
      nil -> dial_new(state)
    end
  end

  defp dial_new(state) do
    case dial(state) do
      {:ok, conn, state} -> {:ok, conn.id, state}
      {:error, reason, state} -> {:error, reason, state}
    end
  end

  defp dial(state) do
    endpoint = websocket_endpoint()

    case do_dial(endpoint) do
      {:ok, http, ws, ref} ->
        conn = start_connection(http: http, ws: ws, ref: ref)
        {:ok, conn, put_in(state.conns[conn.id], conn)}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp websocket_endpoint do
    uri = URI.parse(Application.fetch_env!(@app, :tts_base_url))
    config = Application.fetch_env!(@app, Config)
    {ws_scheme, http_scheme} = scheme_pair(uri.scheme)

    %{
      host: uri.host,
      port: uri.port || default_port(ws_scheme),
      ws_scheme: ws_scheme,
      http_scheme: http_scheme,
      path: String.trim_trailing(uri.path || "", "/") <> @websocket_path,
      headers: [{"authorization", "Bearer " <> config.api_key}]
    }
  end

  defp scheme_pair(uri_scheme) do
    case uri_scheme do
      "wss" -> {:wss, :https}
      "ws" -> {:ws, :http}
    end
  end

  defp default_port(:wss), do: 443
  defp default_port(:ws), do: 80

  defp start_connection(opts) do
    http = Keyword.fetch!(opts, :http)
    id = make_ref()
    timer = Process.send_after(self(), {:keepalive, id}, keepalive_interval_ms())

    %Connection{
      id: id,
      http: http,
      ws: Keyword.fetch!(opts, :ws),
      ref: Keyword.fetch!(opts, :ref),
      socket: Mint.HTTP.get_socket(http),
      streams: %{},
      keepalive_timer: timer
    }
  end

  defp do_dial(endpoint) do
    connect_opts = [mode: :passive, protocols: [:http1]]

    case Mint.HTTP.connect(endpoint.http_scheme, endpoint.host, endpoint.port, connect_opts) do
      {:ok, http} ->
        upgrade_connection(http, endpoint)

      {:error, error} ->
        {:error, format_reason(error)}
    end
  end

  defp upgrade_connection(http, endpoint) do
    deadline = System.monotonic_time(:millisecond) + @connect_timeout_ms

    case Mint.WebSocket.upgrade(endpoint.ws_scheme, http, endpoint.path, endpoint.headers) do
      {:ok, http, ref} ->
        case await_upgrade(http, ref, nil, nil, deadline) do
          {:ok, http, status, response_headers} ->
            activate_connection(http, ref, status, response_headers)

          {:error, http, reason} ->
            close_and_error(http, reason)
        end

      {:error, http, error} ->
        close_and_error(http, error)
    end
  end

  defp await_upgrade(http, ref, status, headers, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, http, :timeout}
    else
      recv_upgrade(http, ref, status, headers, deadline, remaining)
    end
  end

  defp recv_upgrade(http, ref, status, headers, deadline, remaining) do
    case Mint.HTTP.recv(http, 0, remaining) do
      {:ok, http, responses} ->
        {status, headers, done?} = collect_upgrade(responses, ref, status, headers)
        continue_upgrade(http, ref, status, headers, done?, deadline)

      {:error, http, reason, _responses} ->
        {:error, http, reason}
    end
  end

  defp collect_upgrade(responses, ref, status, headers) do
    Enum.reduce(responses, {status, headers, false}, fn
      {:status, ^ref, value}, {_status, headers, done?} -> {value, headers, done?}
      {:headers, ^ref, value}, {status, _headers, done?} -> {status, value, done?}
      {:done, ^ref}, {status, headers, _done?} -> {status, headers, true}
      _other, acc -> acc
    end)
  end

  defp continue_upgrade(http, _ref, status, headers, true, _deadline) do
    {:ok, http, status, headers || []}
  end

  defp continue_upgrade(http, ref, status, headers, false, deadline) do
    await_upgrade(http, ref, status, headers, deadline)
  end

  defp activate_connection(http, ref, status, response_headers) do
    with {:ok, http} <- Mint.HTTP.set_mode(http, :active),
         {:ok, http, ws} <- Mint.WebSocket.new(http, ref, status, response_headers, mode: :active) do
      {:ok, http, ws, ref}
    else
      {:error, error} -> close_and_error(http, error)
      {:error, http, error} -> close_and_error(http, error)
    end
  end

  defp close_and_error(http, error) do
    _ = Mint.HTTP.close(http)
    {:error, format_reason(error)}
  end

  defp attach_and_send(state, req, conn_id) do
    stream_id = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    state =
      update_conn(state, conn_id, fn conn ->
        %{conn | streams: Map.put(conn.streams, stream_id, req.id)}
      end)

    req = %{
      req
      | stream_id: stream_id,
        conn_id: conn_id,
        status: :running,
        delivered?: false,
        timer: nil
    }

    state =
      state
      |> put_active(req)
      |> Map.put(:by_stream, Map.put(state.by_stream, stream_id, req.id))

    options_payload = Map.put(req.options, "stream_id", stream_id)
    text_payload = %{"text" => req.text, "text_end" => true, "stream_id" => stream_id}

    with {:ok, state} <- send_json(state, conn_id, options_payload),
         {:ok, state} <- send_json(state, conn_id, text_payload) do
      timer =
        Process.send_after(self(), {:stream_timeout, req.id, stream_id}, stream_timeout_ms())

      put_active(state, %{Map.fetch!(state.active, req.id) | timer: timer})
    else
      {:error, reason, state} ->
        connection_failed(state, conn_id, format_reason(reason))
    end
  end

  defp handle_socket_data(state, conn_id, message) do
    conn = Map.fetch!(state.conns, conn_id)

    case Mint.WebSocket.stream(conn.http, message) do
      {:ok, http, responses} ->
        state = update_conn(state, conn_id, &%{&1 | http: http})
        process_responses(state, conn_id, responses)

      {:error, http, reason, responses} ->
        state = update_conn(state, conn_id, &%{&1 | http: http})
        state = process_responses(state, conn_id, responses)

        if Map.has_key?(state.conns, conn_id) do
          connection_failed(state, conn_id, format_reason(reason))
        else
          state
        end

      :unknown ->
        state
    end
  end

  defp process_responses(state, conn_id, responses) do
    Enum.reduce_while(responses, state, &process_response(&1, &2, conn_id))
  end

  defp process_response({:data, _ref, data}, state, conn_id) do
    if Map.has_key?(state.conns, conn_id) do
      decode_response(state, conn_id, data)
    else
      {:halt, state}
    end
  end

  defp process_response(_other, state, _conn_id), do: {:cont, state}

  defp decode_response(state, conn_id, data) do
    conn = Map.fetch!(state.conns, conn_id)

    case Mint.WebSocket.decode(conn.ws, data) do
      {:ok, ws, frames} ->
        state = update_conn(state, conn_id, &%{&1 | ws: ws})
        {:cont, process_frames(state, conn_id, frames)}

      {:error, _ws, reason} ->
        {:halt, connection_failed(state, conn_id, format_reason(reason))}
    end
  end

  defp process_frames(state, conn_id, frames) do
    Enum.reduce_while(frames, state, &process_frame(&1, &2, conn_id))
  end

  defp process_frame(frame, state, conn_id) do
    if Map.has_key?(state.conns, conn_id) do
      handle_frame(state, conn_id, frame) |> frame_result()
    else
      {:halt, state}
    end
  end

  defp frame_result({:ok, state}), do: {:cont, state}
  defp frame_result({:halt, state}), do: {:halt, state}

  defp handle_frame(state, _conn_id, {:text, payload}) do
    case JSON.decode(payload) do
      {:ok, decoded} when is_map(decoded) -> dispatch_payload(state, decoded)
      _other -> {:ok, state}
    end
  end

  defp handle_frame(state, conn_id, {:ping, data}) do
    case send_frame(state, conn_id, {:pong, data}) do
      {:ok, state} ->
        {:ok, state}

      {:error, reason, state} ->
        {:halt, connection_failed(state, conn_id, format_reason(reason))}
    end
  end

  defp handle_frame(state, conn_id, {:close, _code, _reason}) do
    {:halt, connection_failed(state, conn_id, "peer closed connection")}
  end

  defp handle_frame(state, _conn_id, _frame), do: {:ok, state}

  defp dispatch_payload(state, %{"stream_id" => stream_id} = payload)
       when is_binary(stream_id) do
    case state.by_stream[stream_id] do
      nil ->
        {:ok, state}

      req_id ->
        req = Map.fetch!(state.active, req_id)
        handle_stream_payload(state, req_id, req, payload)
    end
  end

  defp dispatch_payload(state, _payload), do: {:ok, state}

  defp handle_stream_payload(state, req_id, _req, %{"error_code" => code} = payload)
       when code not in [nil, 0, ""] do
    handle_error_frame(state, req_id, code, payload)
  end

  defp handle_stream_payload(state, req_id, req, payload) do
    case decode_audio(payload["audio"]) do
      {:ok, nil} ->
        finish_if_terminated(state, req_id, payload)

      {:ok, bytes} ->
        req.on_chunk.(bytes)
        state = put_active(state, %{req | delivered?: true})
        finish_if_terminated(state, req_id, payload)

      {:error, message} ->
        Telemetry.upstream_error("soniox_tts", "error")
        {:ok, complete(state, req_id, {:error, %{status: 502, message: message}})}
    end
  end

  defp finish_if_terminated(state, req_id, %{"terminated" => true}) do
    {:ok, complete(state, req_id, :ok)}
  end

  defp finish_if_terminated(state, _req_id, _payload), do: {:ok, state}

  defp decode_audio(nil), do: {:ok, nil}
  defp decode_audio(""), do: {:ok, nil}

  defp decode_audio(audio) when is_binary(audio) do
    case Base.decode64(audio) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, "Soniox TTS error: invalid audio encoding"}
    end
  end

  defp decode_audio(_other), do: {:error, "Soniox TTS error: invalid audio encoding"}

  defp handle_error_frame(state, req_id, code, payload) do
    message = error_message(payload)
    state = detach_stream(state, req_id)
    req = Map.fetch!(state.active, req_id)
    delays = retry_delays()

    if retryable?(code) and not req.delivered? and req.retries < length(delays) do
      delay = Enum.at(delays, req.retries)
      Logger.info("soniox tts limit reached, retrying", delay_ms: delay)
      Telemetry.tts_stream_limit_retry()
      Process.send_after(self(), {:retry, req_id}, delay)

      req = %{req | retries: req.retries + 1, status: :retrying, conn_id: nil, timer: nil}
      {:ok, put_active(state, req)}
    else
      Telemetry.upstream_error("soniox_tts", "error")
      {:ok, complete(state, req_id, {:error, %{status: 502, message: message}})}
    end
  end

  defp error_message(payload) do
    value = payload["error_message"] || payload["error_type"]

    text =
      cond do
        is_binary(value) -> value
        is_nil(value) -> ""
        true -> inspect(value)
      end

    "Soniox TTS error: " <> text
  end

  defp complete(state, req_id, reply) do
    req = Map.fetch!(state.active, req_id)
    state = detach_stream(state, req_id)
    GenServer.reply(req.from, reply)
    state = %{state | active: Map.delete(state.active, req_id)}
    drain_queue(state)
  end

  defp detach_stream(state, req_id) do
    req = Map.fetch!(state.active, req_id)

    if req.timer, do: Process.cancel_timer(req.timer)

    state = remove_stream(state, req)
    put_active(state, %{req | stream_id: nil, timer: nil})
  end

  defp remove_stream(state, %{stream_id: nil}), do: state

  defp remove_stream(state, %{stream_id: stream_id, conn_id: conn_id}) do
    state = %{state | by_stream: Map.delete(state.by_stream, stream_id)}
    remove_conn_stream(state, conn_id, stream_id)
  end

  defp remove_conn_stream(state, conn_id, stream_id) do
    if Map.has_key?(state.conns, conn_id) do
      update_conn(state, conn_id, fn conn ->
        %{conn | streams: Map.delete(conn.streams, stream_id)}
      end)
    else
      state
    end
  end

  defp connection_failed(state, conn_id, reason) do
    case state.conns[conn_id] do
      nil -> state
      conn -> fail_connection(state, conn, reason)
    end
  end

  defp fail_connection(state, conn, reason) do
    Telemetry.upstream_error("soniox_tts", "connection_failed")
    state = close_connection(state, conn.id)
    error = connection_error(reason)

    conn.streams
    |> Map.values()
    |> Enum.uniq()
    |> Enum.reduce(state, fn req_id, state -> complete_if_active(state, req_id, error) end)
  end

  defp complete_if_active(state, req_id, error) do
    if Map.has_key?(state.active, req_id) do
      complete(state, req_id, {:error, error})
    else
      state
    end
  end

  defp close_connection(state, conn_id) do
    case state.conns[conn_id] do
      nil ->
        state

      conn ->
        if conn.keepalive_timer, do: Process.cancel_timer(conn.keepalive_timer)
        close_socket(conn)
        dropped_reqs = conn.streams |> Map.values() |> MapSet.new()

        by_stream =
          state.by_stream
          |> Enum.reject(fn {_stream_id, req_id} -> MapSet.member?(dropped_reqs, req_id) end)
          |> Map.new()

        %{
          state
          | conns: Map.delete(state.conns, conn_id),
            by_stream: by_stream
        }
    end
  end

  defp close_socket(conn) do
    _ =
      with {:ok, ws, data} <- Mint.WebSocket.encode(conn.ws, :close),
           {:ok, _http} <- Mint.WebSocket.stream_request_body(conn.http, conn.ref, data) do
        _ = ws
        :ok
      else
        _other -> :ok
      end

    _ = Mint.HTTP.close(conn.http)
    :ok
  end

  defp drain_queue(state) do
    if map_size(state.active) < max_streams() do
      case :queue.out(state.queue) do
        {{:value, req}, queue} ->
          state = %{state | queue: queue} |> put_active(req)
          state = start_attempt(state, req.id)
          drain_queue(state)

        {:empty, _queue} ->
          state
      end
    else
      state
    end
  end

  defp send_json(state, conn_id, payload) do
    send_frame(state, conn_id, {:text, JSON.encode!(payload)})
  end

  defp send_frame(state, conn_id, frame) do
    conn = Map.fetch!(state.conns, conn_id)

    case Mint.WebSocket.encode(conn.ws, frame) do
      {:ok, ws, data} ->
        case Mint.WebSocket.stream_request_body(conn.http, conn.ref, data) do
          {:ok, http} ->
            {:ok, update_conn(state, conn_id, &%{&1 | ws: ws, http: http})}

          {:error, http, reason} ->
            state = update_conn(state, conn_id, &%{&1 | ws: ws, http: http})
            {:error, reason, state}
        end

      {:error, _ws, reason} ->
        {:error, reason, state}
    end
  end

  defp update_conn(state, conn_id, fun) do
    %{state | conns: Map.update!(state.conns, conn_id, fun)}
  end

  defp conn_by_socket(state, socket) do
    Enum.find_value(state.conns, fn {conn_id, conn} ->
      if conn.socket == socket, do: conn_id
    end)
  end

  defp put_active(state, req), do: %{state | active: Map.put(state.active, req.id, req)}

  defp retryable?(code), do: code in [429, "429"]

  defp connection_error(reason) do
    %{status: 502, message: "Soniox TTS connection failed: " <> reason}
  end

  defp max_streams do
    @app |> Application.fetch_env!(Config) |> Map.fetch!(:tts_max_streams)
  end

  defp retry_delays do
    Application.get_env(@app, :tts_retry_delays_ms, @default_retry_delays_ms)
  end

  defp stream_timeout_ms do
    Application.fetch_env!(@app, :tts_stream_timeout_ms)
  end

  defp keepalive_interval_ms do
    Application.fetch_env!(@app, :tts_keepalive_interval_ms)
  end

  defp format_reason(%{reason: reason}) when not is_nil(reason), do: format_reason(reason)
  defp format_reason(%{status_code: status}), do: "upgrade failed with status #{status}"
  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)

  defp redact({:synthesize, options, _text, on_chunk}),
    do: {:synthesize, options, "[REDACTED]", on_chunk}

  defp redact({:"$gen_call", from, {:synthesize, options, _text, on_chunk}}),
    do: {:"$gen_call", from, {:synthesize, options, "[REDACTED]", on_chunk}}

  defp redact(%{__struct__: _} = struct), do: struct

  defp redact(map) when is_map(map) do
    Map.new(map, fn
      {key, _value} when key in [:text, "text"] -> {key, "[REDACTED]"}
      {key, value} -> {key, redact(value)}
    end)
  end

  defp redact(tuple) when is_tuple(tuple) do
    tuple |> Tuple.to_list() |> Enum.map(&redact/1) |> List.to_tuple()
  end

  defp redact(list) when is_list(list), do: Enum.map(list, &redact/1)
  defp redact(other), do: other
end

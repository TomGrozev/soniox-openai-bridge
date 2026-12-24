defmodule SonioxOpenaiBridge.RealtimeClient do
  @moduledoc """
  Minimal Mint.WebSocket client used by tests to exercise `/v1/realtime`.

  The client process owns the socket and forwards decoded frames to its `:owner`:

    * `{:realtime_client, pid, {:text, decoded_json}}`
    * `{:realtime_client, pid, {:close, code, reason}}`
    * `{:realtime_client, pid, {:binary, data}}`
    * `{:realtime_client, pid, :closed}`

  When the HTTP upgrade is refused, `connect/1` returns
  `{:error, {:http_status, status, headers, body}}`.
  """

  use GenServer

  alias SonioxOpenaiBridge.Config

  @app :soniox_openai_bridge
  @timeout_ms 5_000

  @spec connect(keyword()) :: GenServer.on_start()
  def connect(opts \\ []) do
    owner = Keyword.get(opts, :owner, self())
    config = Application.fetch_env!(@app, Config)
    port = Keyword.get(opts, :port, config.listen_port)
    path = Keyword.get(opts, :path, "/v1/realtime")
    path = add_model(path, Keyword.get(opts, :model))

    spec = %{
      id: make_ref(),
      start: {__MODULE__, :start_link, [{owner, port, path}]},
      restart: :temporary
    }

    case ExUnit.Callbacks.start_supervised(spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {reason, _child}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  @spec start_link({pid(), non_neg_integer(), String.t()}) :: GenServer.on_start()
  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  @spec send_event(pid(), map()) :: :ok | {:error, term()}
  def send_event(pid, event) when is_map(event) do
    GenServer.call(pid, {:send, {:text, JSON.encode!(event)}})
  end

  @spec send_batch(pid(), [map()]) :: :ok | {:error, term()}
  def send_batch(pid, events) when is_list(events) do
    frames = Enum.map(events, &{:text, JSON.encode!(&1)})
    GenServer.call(pid, {:send_batch, frames})
  end

  @spec send_text(pid(), String.t()) :: :ok | {:error, term()}
  def send_text(pid, text) when is_binary(text) do
    GenServer.call(pid, {:send, {:text, text}})
  end

  @spec close(pid()) :: :ok
  def close(pid) do
    GenServer.call(pid, :close)
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init({owner, port, path}) do
    case Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http1], mode: :passive) do
      {:ok, conn} ->
        case Mint.WebSocket.upgrade(:ws, conn, path, []) do
          {:ok, conn, ref} ->
            deadline = System.monotonic_time(:millisecond) + @timeout_ms

            await_upgrade(
              %{owner: owner, conn: conn, ref: ref, path: path, socket: nil, ws: nil},
              deadline,
              nil,
              nil,
              "",
              false
            )

          {:error, conn, reason} ->
            _ = Mint.HTTP.close(conn)
            {:stop, {:connect_error, reason}}
        end

      {:error, reason} ->
        {:stop, {:connect_error, reason}}
    end
  end

  @impl true
  def handle_call({:send, frame}, _from, state) do
    case encode_and_send(state, frame) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:send_batch, frames}, _from, state) do
    case encode_and_send_batch(state, frames) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call(:close, _from, state) do
    _ = encode_and_send(state, :close)
    _ = Mint.HTTP.close(state.conn)
    {:stop, :normal, :ok, state}
  end

  @impl true
  def handle_info({tag, socket, data}, %{socket: socket} = state) when tag in [:tcp, :ssl] do
    case Mint.WebSocket.stream(state.conn, {tag, socket, data}) do
      {:ok, conn, responses} ->
        process_responses(%{state | conn: conn}, responses)

      {:error, conn, reason, responses} ->
        state = %{state | conn: conn}
        state = for_each_response(state, responses)
        send(state.owner, {:realtime_client, self(), {:error, reason}})
        {:stop, :normal, state}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info({tag, socket}, %{socket: socket} = state)
      when tag in [:tcp_closed, :ssl_closed] do
    send(state.owner, {:realtime_client, self(), :closed})
    {:stop, :normal, state}
  end

  def handle_info({tag, socket, reason}, %{socket: socket} = state)
      when tag in [:tcp_error, :ssl_error] do
    send(state.owner, {:realtime_client, self(), {:error, reason}})
    {:stop, :normal, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp await_upgrade(state, deadline, status, headers, body, done?) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0,
      do: upgrade_timeout(state),
      else: recv_upgrade(state, deadline, remaining, status, headers, body, done?)
  end

  defp upgrade_timeout(state) do
    _ = Mint.HTTP.close(state.conn)
    {:stop, :timeout}
  end

  defp recv_upgrade(state, deadline, remaining, status, headers, body, done?) do
    case Mint.HTTP.recv(state.conn, 0, remaining) do
      {:ok, conn, responses} ->
        {status, headers, body, done?} =
          collect_upgrade(responses, state.ref, status, headers, body, done?)

        finish_upgrade(%{state | conn: conn}, deadline, status, headers, body, done?)

      {:error, conn, reason, _responses} ->
        _ = Mint.HTTP.close(conn)
        {:stop, {:connect_error, reason}}
    end
  end

  defp finish_upgrade(state, deadline, status, headers, body, false) do
    await_upgrade(state, deadline, status, headers, body, false)
  end

  defp finish_upgrade(state, _deadline, status, headers, _body, true) when status == 101 do
    activate(state, status, headers || [])
  end

  defp finish_upgrade(state, _deadline, status, headers, body, true) do
    _ = Mint.HTTP.close(state.conn)
    {:stop, {:http_status, status, headers || [], body}}
  end

  defp collect_upgrade(responses, ref, status, headers, body, done?) do
    Enum.reduce(responses, {status, headers, body, done?}, fn
      {:status, ^ref, value}, {_status, headers, body, done?} ->
        {value, headers, body, done?}

      {:headers, ^ref, value}, {status, _headers, body, done?} ->
        {status, value, body, done?}

      {:data, ^ref, value}, {status, headers, body, done?} ->
        {status, headers, body <> value, done?}

      {:done, ^ref}, {status, headers, body, _done?} ->
        {status, headers, body, true}

      _other, acc ->
        acc
    end)
  end

  defp activate(state, status, headers) do
    case Mint.HTTP.set_mode(state.conn, :active) do
      {:ok, conn} ->
        case Mint.WebSocket.new(conn, state.ref, status, headers, mode: :active) do
          {:ok, conn, ws} ->
            socket = Mint.HTTP.get_socket(conn)
            {:ok, %{state | conn: conn, ws: ws, socket: socket}}

          {:error, conn, reason} ->
            _ = Mint.HTTP.close(conn)
            {:stop, {:connect_error, reason}}
        end

      {:error, reason} ->
        _ = Mint.HTTP.close(state.conn)
        {:stop, {:connect_error, reason}}
    end
  end

  defp process_responses(state, responses) do
    {:noreply, for_each_response(state, responses)}
  end

  defp for_each_response(state, responses) do
    Enum.reduce(responses, state, fn
      {:data, ref, data}, state ->
        if ref == state.ref do
          decode_data(state, data)
        else
          state
        end

      _other, state ->
        state
    end)
  end

  defp decode_data(state, data) do
    case Mint.WebSocket.decode(state.ws, data) do
      {:ok, ws, frames} ->
        state = %{state | ws: ws}
        Enum.each(frames, &notify_frame(state, &1))
        state

      {:error, _ws, reason} ->
        send(state.owner, {:realtime_client, self(), {:decode_error, reason}})
        state
    end
  end

  defp notify_frame(state, {:text, payload}) do
    case JSON.decode(payload) do
      {:ok, event} -> send(state.owner, {:realtime_client, self(), {:text, event}})
      {:error, _reason} -> send(state.owner, {:realtime_client, self(), {:text_raw, payload}})
    end
  end

  defp notify_frame(state, {:close, code, reason}) do
    send(state.owner, {:realtime_client, self(), {:close, code, reason}})
  end

  defp notify_frame(state, {:binary, data}) do
    send(state.owner, {:realtime_client, self(), {:binary, data}})
  end

  defp notify_frame(state, {opcode, data}) when opcode in [:ping, :pong] do
    send(state.owner, {:realtime_client, self(), {opcode, data}})
  end

  defp encode_and_send(state, frame) do
    case Mint.WebSocket.encode(state.ws, frame) do
      {:ok, ws, data} ->
        case Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
          {:ok, conn} -> {:ok, %{state | conn: conn, ws: ws}}
          {:error, conn, reason} -> {:error, reason, %{state | conn: conn, ws: ws}}
        end

      {:error, ws, reason} ->
        {:error, reason, %{state | ws: ws}}
    end
  end

  defp encode_and_send_batch(state, frames) do
    result =
      Enum.reduce_while(frames, {:ok, state.ws, []}, fn frame, {:ok, ws, acc} ->
        case Mint.WebSocket.encode(ws, frame) do
          {:ok, ws, data} -> {:cont, {:ok, ws, [acc, data]}}
          {:error, ws, reason} -> {:halt, {:error, ws, reason}}
        end
      end)

    case result do
      {:ok, ws, data} ->
        case Mint.WebSocket.stream_request_body(
               state.conn,
               state.ref,
               IO.iodata_to_binary(data)
             ) do
          {:ok, conn} -> {:ok, %{state | conn: conn, ws: ws}}
          {:error, conn, reason} -> {:error, reason, %{state | conn: conn, ws: ws}}
        end

      {:error, ws, reason} ->
        {:error, reason, %{state | ws: ws}}
    end
  end

  defp add_model(path, nil), do: path

  defp add_model(path, model) do
    separator = if String.contains?(path, "?"), do: "&", else: "?"
    path <> separator <> "model=" <> URI.encode_www_form(to_string(model))
  end
end

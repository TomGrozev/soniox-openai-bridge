defmodule SonioxOpenaiBridge.FakeSoniox do
  @moduledoc """
  In-process fake Soniox server for tests: Plug and WebSock on Bandit, bound to port 0.

  `start/1` runs the server under the test supervisor
  (`ExUnit.Callbacks.start_supervised!/1`), points the app's Soniox base URLs at
  the fake, and forwards received HTTP requests and WebSocket frames to the
  `:owner` process (default `self()`). The server restores the previous base
  URLs when it terminates. `stop/1` stops it early.

  Because the app's base URLs are global config, only one fake may run at a
  time; `start/1` raises if the base URLs are not at their configured defaults.

  ## Options

  - `:owner` - process receiving request and frame messages (default `self()`)
  - `:http` - `fn conn -> conn end` that scripts the HTTP response; the request
    is still forwarded to the owner. Return a sent conn, or an unsent conn for
    the default 200 JSON response.

  ## Messages to the owner

  - `{:fake_soniox_request, %{method:, path:, query_string:, body:}}`
  - `{:fake_soniox_websocket_connected, socket_pid}`
  - `{:fake_soniox_websocket_frame, socket_pid, opcode, payload}`
  - `{:fake_soniox_websocket_control, socket_pid, opcode, payload}`

  ## Scripted WebSocket messages

  Send these to the socket pid from the connected message:

  - `{:fake_send, payload}` - send a text frame to the client
  - `{:fake_close, code, reason}` - close the connection with the given code
  """

  @app :soniox_openai_bridge

  alias SonioxOpenaiBridge.FakeSoniox.{Endpoint, Router, Server, WebSocket}

  @allowed_base_urls %{
    stt_base_url: [
      "https://api.soniox.com",
      "https://api.eu.soniox.com",
      "https://api.jp.soniox.com"
    ],
    tts_base_url: [
      "wss://tts-rt.soniox.com",
      "wss://tts-rt.eu.soniox.com",
      "wss://tts-rt.jp.soniox.com"
    ],
    omnio_base_url: ["wss://interactions-rt.soniox.com/v1/interactions-websocket"]
  }

  @type previous :: %{
          stt_base_url: String.t(),
          tts_base_url: String.t(),
          omnio_base_url: String.t()
        }

  @type t :: %{url: String.t(), pid: pid(), previous: previous()}

  @doc """
  Starts a fake Soniox server under the test supervisor and points the app's
  base URLs at it. Returns `%{url: http_url, pid: pid, previous: previous}`,
  where `previous` holds the base URLs replaced by the fake.
  """
  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    ensure_default_base_urls!()

    owner = Keyword.get(opts, :owner, self())
    http = Keyword.get(opts, :http)

    pid =
      ExUnit.Callbacks.start_supervised!(%{
        id: {Server, System.unique_integer([:positive])},
        start: {Server, :start_link, [[owner: owner, http: http]]}
      })

    port = GenServer.call(pid, :port)
    previous = GenServer.call(pid, :previous)
    http_url = "http://127.0.0.1:#{port}"
    omnio_path = URI.parse(Application.fetch_env!(@app, :omnio_base_url)).path

    Application.put_env(@app, :stt_base_url, http_url)
    Application.put_env(@app, :tts_base_url, "ws://127.0.0.1:#{port}")
    Application.put_env(@app, :omnio_base_url, "ws://127.0.0.1:#{port}#{omnio_path}")

    %{url: http_url, pid: pid, previous: previous}
  end

  @doc """
  Stops the fake and restores the base URLs it replaced.
  """
  @spec stop(t()) :: :ok
  def stop(%{pid: pid}) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid)
      catch
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  defp ensure_default_base_urls! do
    case Enum.find(@allowed_base_urls, fn {key, allowed} ->
           Application.fetch_env!(@app, key) not in allowed
         end) do
      nil ->
        :ok

      {key, allowed} ->
        raise ArgumentError,
              "FakeSoniox cannot start: #{key} is " <>
                "#{inspect(Application.fetch_env!(@app, key))}, expected one of " <>
                "#{inspect(allowed)}; another fake or override is active"
    end
  end

  # Runs Bandit linked to the supervised server and remembers the app config it
  # replaced, since `stop/1` only receives the fake's public map.
  defmodule Server do
    @moduledoc false
    use GenServer

    @app :soniox_openai_bridge

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(opts) do
      GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      Process.flag(:trap_exit, true)

      previous =
        Map.new([:stt_base_url, :tts_base_url, :omnio_base_url], fn key ->
          {key, Application.fetch_env!(@app, key)}
        end)

      {:ok, bandit} =
        Bandit.start_link(
          plug: {Endpoint, owner: Keyword.fetch!(opts, :owner), http: Keyword.get(opts, :http)},
          scheme: :http,
          ip: {127, 0, 0, 1},
          port: 0,
          startup_log: false
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      {:ok, %{bandit: bandit, port: port, previous: previous}}
    end

    @impl true
    def handle_call(:port, _from, state) do
      {:reply, state.port, state}
    end

    @impl true
    def handle_call(:previous, _from, state) do
      {:reply, state.previous, state}
    end

    @impl true
    def handle_info({:EXIT, pid, reason}, %{bandit: pid} = state) do
      {:stop, reason, state}
    end

    def handle_info(_message, state), do: {:noreply, state}

    @impl true
    def terminate(_reason, state) do
      if Process.alive?(state.bandit), do: Supervisor.stop(state.bandit, :normal)

      Enum.each(state.previous, fn {key, value} ->
        Application.put_env(@app, key, value)
      end)

      :ok
    end
  end

  defmodule Endpoint do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: %{owner: Keyword.fetch!(opts, :owner), http: Keyword.get(opts, :http)}

    @impl true
    def call(conn, %{owner: owner, http: http}) do
      if websocket_upgrade?(conn) do
        WebSockAdapter.upgrade(conn, WebSocket, %{owner: owner}, [])
      else
        conn
        |> put_private(:fake_soniox_owner, owner)
        |> put_private(:fake_soniox_http, http)
        |> Router.call([])
      end
    end

    defp websocket_upgrade?(conn) do
      conn.method == "GET" and
        conn
        |> get_req_header("upgrade")
        |> Enum.any?(&(String.downcase(&1) == "websocket"))
    end
  end

  defmodule Router do
    @moduledoc false
    use Plug.Router
    import Plug.Conn

    plug(:match)
    plug(:dispatch)

    match _ do
      {body, conn} = read_full_body(conn, [])

      send(
        conn.private.fake_soniox_owner,
        {:fake_soniox_request,
         %{
           method: conn.method,
           path: conn.request_path,
           query_string: conn.query_string,
           body: body
         }}
      )

      conn =
        case conn.private.fake_soniox_http do
          nil -> conn
          http -> http.(conn)
        end

      if conn.state == :sent do
        conn
      else
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, JSON.encode!(%{ok: true}))
      end
    end

    defp read_full_body(conn, chunks) do
      case read_body(conn) do
        {:ok, chunk, conn} ->
          {chunks |> Enum.reverse([chunk]) |> IO.iodata_to_binary(), conn}

        {:more, chunk, conn} ->
          read_full_body(conn, [chunk | chunks])
      end
    end
  end

  defmodule WebSocket do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(%{owner: owner} = state) do
      send(owner, {:fake_soniox_websocket_connected, self()})
      {:ok, state}
    end

    @impl true
    def handle_in({payload, opcode}, state) do
      send(state.owner, {:fake_soniox_websocket_frame, self(), opcode, payload})
      {:ok, state}
    end

    @impl true
    def handle_control({payload, opcode}, state) do
      send(state.owner, {:fake_soniox_websocket_control, self(), opcode, payload})
      {:ok, state}
    end

    @impl true
    def handle_info({:fake_send, payload}, state) do
      {:push, {:text, payload}, state}
    end

    def handle_info({:fake_close, code, reason}, state) do
      {:stop, :normal, {code, reason}, state}
    end

    def handle_info(_message, state), do: {:ok, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end
end

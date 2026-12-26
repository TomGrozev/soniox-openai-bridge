defmodule SonioxOpenaiBridge.FakeOmnio do
  @moduledoc """
  In-process fake Omnio server for tests: WebSock on Bandit, bound to port 0.

  `start/1` runs the server under the test supervisor
  (`ExUnit.Callbacks.start_supervised!/1`), points the app's Omnio base URL at the
  fake, and forwards every received frame to the `:owner` process (default `self()`).
  The server restores the previous base URL when it terminates. `stop/1` stops it
  early.

  Because the app's Omnio base URL is global config, only one fake may run at a time;
  `start/1` raises if the base URL is not at its configured default.

  ## Options

  - `:owner` - process receiving connection and frame messages (default `self()`)

  ## Messages to the owner

  - `{:fake_omnio_websocket_connected, socket_pid}`
  - `{:fake_omnio_websocket_frame, socket_pid, opcode, payload}`
  - `{:fake_omnio_websocket_control, socket_pid, opcode, payload}`

  ## Scripted WebSocket messages

  Send these to the socket pid from the connected message:

  - `{:fake_send, map()}` - encode the map as JSON and send one text frame
  - `{:fake_send_binary, binary()}` - send one binary audio frame
  - `{:fake_close, code, reason}` - close the connection with the given code
  """

  @app :soniox_openai_bridge

  alias SonioxOpenaiBridge.FakeOmnio.{Endpoint, Server, WebSocket}

  @allowed_base_urls ["wss://interactions-rt.soniox.com/v1/interactions-websocket"]

  @type t :: %{url: String.t(), pid: pid()}

  @doc """
  Starts the fake Omnio server under the test supervisor and points the Omnio base
  URL at it. Returns the fake's URL and pid.
  """
  @spec start(keyword()) :: t()
  def start(opts \\ []) do
    ensure_default_base_url!()

    owner = Keyword.get(opts, :owner, self())
    omnio_path = URI.parse(Application.fetch_env!(@app, :omnio_base_url)).path

    pid =
      ExUnit.Callbacks.start_supervised!(%{
        id: {Server, System.unique_integer([:positive])},
        start: {Server, :start_link, [[owner: owner]]}
      })

    port = GenServer.call(pid, :port)
    url = "ws://127.0.0.1:#{port}#{omnio_path}"

    Application.put_env(@app, :omnio_base_url, url)

    %{url: url, pid: pid}
  end

  @doc """
  Stops the fake and restores the base URL it replaced.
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

  defp ensure_default_base_url! do
    current = Application.fetch_env!(@app, :omnio_base_url)

    if current not in @allowed_base_urls do
      raise ArgumentError,
            "FakeOmnio cannot start: omnio_base_url is #{inspect(current)}, " <>
              "expected one of #{inspect(@allowed_base_urls)}; another fake or override is active"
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
      previous = Application.fetch_env!(@app, :omnio_base_url)

      {:ok, bandit} =
        Bandit.start_link(
          plug: {Endpoint, owner: Keyword.fetch!(opts, :owner)},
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
    def handle_info({:EXIT, pid, reason}, %{bandit: pid} = state) do
      {:stop, reason, state}
    end

    def handle_info(_message, state), do: {:noreply, state}

    @impl true
    def terminate(_reason, state) do
      if Process.alive?(state.bandit), do: Supervisor.stop(state.bandit, :normal)
      Application.put_env(@app, :omnio_base_url, state.previous)
      :ok
    end
  end

  defmodule Endpoint do
    @moduledoc false
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts), do: %{owner: Keyword.fetch!(opts, :owner)}

    @impl true
    def call(conn, %{owner: owner}) do
      if websocket_upgrade?(conn) do
        WebSockAdapter.upgrade(conn, WebSocket, %{owner: owner}, [])
      else
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, JSON.encode!(%{ok: true}))
      end
    end

    defp websocket_upgrade?(conn) do
      conn.method == "GET" and
        conn
        |> get_req_header("upgrade")
        |> Enum.any?(&(String.downcase(&1) == "websocket"))
    end
  end

  defmodule WebSocket do
    @moduledoc false
    @behaviour WebSock

    @impl true
    def init(%{owner: owner} = state) do
      send(owner, {:fake_omnio_websocket_connected, self()})
      {:ok, state}
    end

    @impl true
    def handle_in({payload, opcode}, state) do
      send(state.owner, {:fake_omnio_websocket_frame, self(), opcode, payload})
      {:ok, state}
    end

    @impl true
    def handle_control({payload, opcode}, state) do
      send(state.owner, {:fake_omnio_websocket_control, self(), opcode, payload})
      {:ok, state}
    end

    @impl true
    def handle_info({:fake_send, map}, state) do
      {:push, {:text, JSON.encode!(map)}, state}
    end

    def handle_info({:fake_send_binary, binary}, state) do
      {:push, {:binary, binary}, state}
    end

    def handle_info({:fake_close, code, reason}, state) do
      {:stop, :normal, {code, reason}, state}
    end

    def handle_info(_message, state), do: {:ok, state}

    @impl true
    def terminate(_reason, _state), do: :ok
  end
end

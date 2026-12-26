defmodule SonioxOpenaiBridge.TelemetryTest do
  use ExUnit.Case, async: true

  alias SonioxOpenaiBridge.Config
  alias SonioxOpenaiBridge.Telemetry
  alias SonioxOpenaiBridge.Telemetry.RequestPlug

  @allowed_metadata_keys [:endpoint, :status, :service, :kind, :reason]

  defmodule StreamingRouter do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, _opts) do
      conn = Plug.Conn.send_chunked(conn, 200)
      {:ok, conn} = Plug.Conn.chunk(conn, "first")
      Process.sleep(25)
      {:ok, conn} = Plug.Conn.chunk(conn, "second")
      conn
    end
  end

  describe "public telemetry helpers" do
    test "request_stop emits the request stop event" do
      attach([[:soniox_openai_bridge, :request, :stop]])

      assert :ok = Telemetry.request_stop("/v1/audio/models", 200, 12_345)

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :request, :stop],
                      %{count: 1, duration: 12_345}, %{endpoint: "/v1/audio/models", status: 200}}
    end

    test "upstream_error emits the upstream error event" do
      attach([[:soniox_openai_bridge, :upstream_error]])

      assert :ok = Telemetry.upstream_error("soniox_stt_test", "timeout")

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :upstream_error], %{count: 1},
                      %{service: "soniox_stt_test", kind: "timeout"}}
    end

    test "tts_stream_limit_retry emits the stream limit retry event" do
      attach([[:soniox_openai_bridge, :tts, :stream_limit_retry]])

      assert :ok = Telemetry.tts_stream_limit_retry()

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :tts, :stream_limit_retry],
                      %{count: 1}, metadata}

      assert metadata == %{}
    end

    test "call_started emits an increment to active calls" do
      attach([[:soniox_openai_bridge, :call, :active]])

      assert :ok = Telemetry.call_started()

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :active], %{delta: 1},
                      metadata}

      assert metadata == %{}
    end

    test "call_rejected emits the rejected call event" do
      attach([[:soniox_openai_bridge, :call, :rejected]])

      assert :ok = Telemetry.call_rejected()

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :rejected], %{count: 1},
                      metadata}

      assert metadata == %{}
    end

    test "call_ended emits the ended event and decrements active calls" do
      attach([
        [:soniox_openai_bridge, :call, :ended],
        [:soniox_openai_bridge, :call, :active]
      ])

      assert :ok = Telemetry.call_ended("test_reason_ended", 98_765)

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :ended],
                      %{count: 1, duration: 98_765}, %{reason: "test_reason_ended"}}

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :call, :active], %{delta: -1},
                      metadata}

      assert metadata == %{}
    end

    test "tool_call_finished emits the tool call stop event" do
      attach([[:soniox_openai_bridge, :tool_call, :stop]])

      assert :ok = Telemetry.tool_call_finished(4321)

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :tool_call, :stop],
                      %{count: 1, duration: 4321}, metadata}

      assert metadata == %{}
    end

    test "helper metadata never carries call, user or voice identifiers" do
      attach([
        [:soniox_openai_bridge, :request, :stop],
        [:soniox_openai_bridge, :upstream_error],
        [:soniox_openai_bridge, :tts, :stream_limit_retry],
        [:soniox_openai_bridge, :call, :active],
        [:soniox_openai_bridge, :call, :rejected],
        [:soniox_openai_bridge, :call, :ended],
        [:soniox_openai_bridge, :tool_call, :stop]
      ])

      Telemetry.request_stop("/v1/audio/models", 200, 1)
      Telemetry.upstream_error("soniox_tts_test", "timeout")
      Telemetry.tts_stream_limit_retry()
      Telemetry.call_started()
      Telemetry.call_rejected()
      Telemetry.call_ended("test_reason_metadata", 1)
      Telemetry.tool_call_finished(1)

      for _ <- 1..8 do
        assert_receive {:telemetry_event, _event, _measurements, metadata}

        assert Map.keys(metadata) -- @allowed_metadata_keys == [],
               "unexpected metadata keys: #{inspect(Map.keys(metadata))}"
      end
    end
  end

  describe "request instrumentation on the speech listener" do
    test "GET /healthz emits a request stop event with the healthz endpoint" do
      attach([[:soniox_openai_bridge, :request, :stop]])

      assert %Req.Response{status: 200} = Req.get!(listener_url("/healthz"), retry: false)

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :request, :stop],
                      %{count: 1, duration: duration}, %{endpoint: "/healthz", status: 200}}

      assert is_integer(duration) and duration >= 0
    end

    test "unknown paths emit a request stop event with the other endpoint" do
      attach([[:soniox_openai_bridge, :request, :stop]])

      assert %Req.Response{status: 404} = Req.get!(listener_url("/unknown"), retry: false)

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :request, :stop],
                      %{count: 1, duration: duration}, %{endpoint: "other", status: 404}}

      assert is_integer(duration) and duration >= 0
    end

    test "request duration covers a streamed response until the handler returns" do
      attach([[:soniox_openai_bridge, :request, :stop]])

      conn = Plug.Test.conn(:get, "/v1/audio/voices")
      result = RequestPlug.call(conn, StreamingRouter)

      assert result.status == 200

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :request, :stop],
                      %{count: 1, duration: duration},
                      %{endpoint: "/v1/audio/voices", status: 200}}

      assert System.convert_time_unit(duration, :native, :millisecond) >= 20
    end

    test "the speech listener does not serve /metrics" do
      assert %Req.Response{status: 404} = Req.get!(listener_url("/metrics"), retry: false)
    end

    test "request event metadata never carries call, user or voice identifiers" do
      attach([[:soniox_openai_bridge, :request, :stop]])

      assert %Req.Response{status: 200} = Req.get!(listener_url("/healthz"), retry: false)

      assert_receive {:telemetry_event, [:soniox_openai_bridge, :request, :stop], _measurements,
                      metadata}

      assert Map.keys(metadata) -- @allowed_metadata_keys == [],
             "unexpected metadata keys: #{inspect(Map.keys(metadata))}"
    end
  end

  @spec handle_event([atom()], map(), map(), pid()) :: term()
  def handle_event(event, measurements, metadata, pid) do
    send(pid, {:telemetry_event, event, measurements, metadata})
  end

  defp attach(events) do
    id = {__MODULE__, make_ref()}
    :ok = :telemetry.attach_many(id, events, &__MODULE__.handle_event/4, self())
    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp listener_url(path) do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    "http://127.0.0.1:#{config.listen_port}#{path}"
  end
end

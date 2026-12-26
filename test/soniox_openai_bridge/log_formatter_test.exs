defmodule SonioxOpenaiBridge.LogFormatterTest.CrashServer do
  @moduledoc false

  use GenServer

  @spec init(String.t()) :: {:ok, %{secret: String.t()}}
  def init(secret), do: {:ok, %{secret: secret}}

  @spec handle_call({:boom, String.t()}, GenServer.from(), map()) :: no_return()
  def handle_call({:boom, secret}, _from, _state) do
    raise ArgumentError, "exception #{secret}"
  end
end

defmodule SonioxOpenaiBridge.LogFormatterTest do
  use ExUnit.Case, async: true

  require Logger

  alias SonioxOpenaiBridge.LogFormatter
  alias SonioxOpenaiBridge.LogFormatterTest.CrashServer

  @keys ~w(time level message metadata)

  test "formats one event as a single JSON object line" do
    event = %{
      level: :info,
      msg: {:string, "request completed"},
      meta: %{time: 1_700_000_000_000_000, call_id: "call-1", duration_ms: 12}
    }

    output = event |> LogFormatter.format(%{}) |> IO.chardata_to_string()
    assert String.ends_with?(output, "\n")
    assert [_line] = String.split(output, "\n", trim: true)

    decoded = JSON.decode!(output)
    assert Enum.all?(@keys, &Map.has_key?(decoded, &1))
    assert decoded["level"] == "info"
    assert decoded["message"] == "request completed"
    assert decoded["metadata"]["call_id"] == "call-1"
    assert decoded["metadata"]["duration_ms"] == 12
    assert {:ok, %DateTime{}, _offset} = DateTime.from_iso8601(decoded["time"])
  end

  test "Logger metadata flows through the formatter to one JSON line" do
    caller_metadata = [call_id: "call-42", endpoint: "/v1/realtime"]
    path = Path.join(System.tmp_dir!(), "soniox_log_#{System.unique_integer([:positive])}.log")
    handler = :"soniox_test_handler_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :logger.remove_handler(handler)
      File.rm(path)
    end)

    :ok =
      :logger.add_handler(handler, :logger_std_h, %{
        level: :all,
        config: %{type: {:file, String.to_charlist(path)}},
        formatter: {LogFormatter, %{}}
      })

    Logger.info("request completed", caller_metadata)
    Logger.flush()

    lines =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)
      |> Enum.filter(&(&1["message"] == "request completed"))

    assert [entry] = lines
    assert entry["level"] == "info"
    assert entry["metadata"]["call_id"] == "call-42"
    assert entry["metadata"]["endpoint"] == "/v1/realtime"
    assert Enum.all?(@keys, &Map.has_key?(entry, &1))
  end

  test "drops request credentials and renders structs as module names only" do
    conn = %Plug.Conn{req_headers: [{"authorization", "Bearer SECRET"}]}

    event = %{
      level: :error,
      msg: {:string, "request failed"},
      meta: %{
        time: 1_700_000_000_000_000,
        conn: conn,
        plug: %{authorization: "Bearer SECRET"},
        websock: "SECRET",
        crash_reason: "SECRET",
        request: %URI{host: "SECRET"}
      }
    }

    output = event |> LogFormatter.format(%{}) |> IO.chardata_to_string()
    refute output =~ "SECRET"

    decoded = JSON.decode!(output)
    assert decoded["metadata"]["request"] == "URI"
  end

  test "sanitizes invalid UTF-8 and handles odd metadata shapes in one JSON line" do
    event = %{
      level: :info,
      msg: {:string, "bad bytes"},
      meta: %{
        {1, 2} => "tuple key",
        time: 1_700_000_000_000_000,
        bad: <<255>>,
        empty: [],
        improper: [1 | 2]
      }
    }

    output = event |> LogFormatter.format(%{}) |> IO.chardata_to_string()
    assert String.valid?(output)
    assert String.ends_with?(output, "\n")
    assert [_line] = String.split(output, "\n", trim: true)

    decoded = JSON.decode!(output)
    assert decoded["metadata"]["bad"] == "\uFFFD"
    assert decoded["metadata"]["{1, 2}"] == "tuple key"
    assert decoded["metadata"]["empty"] == []
    assert decoded["metadata"]["improper"] == [1, 2]
  end

  test "redacts a real GenServer crash report to label, exception type and stack locations" do
    secret = "CRASH_SECRET_#{System.unique_integer([:positive])}"

    path =
      Path.join(System.tmp_dir!(), "soniox_crash_log_#{System.unique_integer([:positive])}.log")

    handler = :"soniox_crash_test_handler_#{System.unique_integer([:positive])}"

    on_exit(fn ->
      :logger.remove_handler(handler)
      File.rm(path)
    end)

    :ok =
      :logger.add_handler(handler, :logger_std_h, %{
        level: :all,
        config: %{type: {:file, String.to_charlist(path)}},
        formatter: {LogFormatter, %{}}
      })

    {:ok, pid} = GenServer.start(CrashServer, secret)

    try do
      GenServer.call(pid, {:boom, secret})
    catch
      :exit, _reason -> :ok
    end

    Logger.flush()

    raw_log = File.read!(path)
    refute raw_log =~ secret

    entries =
      raw_log
      |> String.split("\n", trim: true)
      |> Enum.map(&JSON.decode!/1)

    assert [entry] = Enum.filter(entries, &(&1["message"] =~ "CrashServer"))
    assert entry["level"] == "error"
    assert entry["message"] =~ "gen_server.terminate"
    assert entry["message"] =~ "exception: ArgumentError"
    assert entry["message"] =~ "CrashServer.handle_call/3"
    assert entry["message"] =~ "log_formatter_test.exs"
    refute Map.has_key?(entry["metadata"], "crash_reason")
    refute Map.has_key?(entry["metadata"], "error_logger")
  end

  test "the default handler uses the JSON-line formatter" do
    {:ok, handler_config} = :logger.get_handler_config(:default)
    formatter = handler_config[:config][:formatter] || handler_config[:formatter]

    assert formatter == {LogFormatter, %{}}
  end
end

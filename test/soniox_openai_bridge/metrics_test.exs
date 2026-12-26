defmodule SonioxOpenaiBridge.MetricsTest do
  use ExUnit.Case, async: false

  alias SonioxOpenaiBridge.{Config, Metrics, Telemetry}

  @allowed_labels ["endpoint", "status", "service", "kind", "reason", "le"]

  @metric_families [
    "soniox_openai_bridge_requests_total",
    "soniox_openai_bridge_request_duration_seconds_bucket",
    "soniox_openai_bridge_request_duration_seconds_sum",
    "soniox_openai_bridge_request_duration_seconds_count",
    "soniox_openai_bridge_upstream_errors_total",
    "soniox_openai_bridge_tts_stream_limit_retries_total",
    "soniox_openai_bridge_active_calls",
    "soniox_openai_bridge_rejected_calls_total",
    "soniox_openai_bridge_call_duration_seconds_bucket",
    "soniox_openai_bridge_call_duration_seconds_sum",
    "soniox_openai_bridge_call_duration_seconds_count",
    "soniox_openai_bridge_calls_total",
    "soniox_openai_bridge_tool_calls_total",
    "soniox_openai_bridge_tool_call_duration_seconds_bucket",
    "soniox_openai_bridge_tool_call_duration_seconds_sum",
    "soniox_openai_bridge_tool_call_duration_seconds_count",
    "soniox_openai_bridge_beam_memory_bytes",
    "soniox_openai_bridge_beam_run_queue_length"
  ]

  test "GET /metrics returns every metric family in Prometheus text format" do
    Telemetry.request_stop("/healthz", 200, 4_000_000)
    Telemetry.upstream_error("soniox_metrics_format", "timeout")
    Telemetry.tts_stream_limit_retry()
    Telemetry.call_started()
    Telemetry.call_rejected()
    Telemetry.call_ended("completed", 2_000_000_000)
    Telemetry.tool_call_finished(50_000_000)
    Metrics.emit_beam_measurements()

    response = scrape()

    assert response.status == 200
    assert response.headers["content-type"] |> hd() |> String.starts_with?("text/plain")
    assert response.body =~ "# HELP"
    assert response.body =~ "# TYPE"

    for family <- @metric_families do
      assert response.body =~ family, "missing metric family #{family}"
    end

    assert label_keys(response.body) -- @allowed_labels == []
  end

  test "a speech request raises the request counter for its endpoint and status" do
    sample = ~s(soniox_openai_bridge_requests_total{endpoint="/healthz",status="200"})
    before = metric_value(scrape().body, sample)

    assert %Req.Response{status: 200} = Req.get!(speech_url("/healthz"), retry: false)

    assert metric_value(scrape().body, sample) == before + 1
  end

  test "a completed call raises matching counters and returns active calls to zero" do
    completed_sample = ~s(soniox_openai_bridge_calls_total{reason="completed"})
    rejected_sample = "soniox_openai_bridge_rejected_calls_total"
    active_sample = "soniox_openai_bridge_active_calls"
    duration_count_sample = "soniox_openai_bridge_call_duration_seconds_count"

    before = scrape().body
    completed_before = metric_value(before, completed_sample)
    rejected_before = metric_value(before, rejected_sample)
    duration_count_before = metric_value(before, duration_count_sample)
    assert metric_value(before, active_sample) == 0

    Telemetry.call_started()
    assert metric_value(scrape().body, active_sample) == 1

    Telemetry.call_rejected()
    assert metric_value(scrape().body, rejected_sample) == rejected_before + 1

    Telemetry.call_ended("completed", 2_000_000_000)

    after_scrape = scrape().body
    assert metric_value(after_scrape, completed_sample) == completed_before + 1
    assert metric_value(after_scrape, duration_count_sample) == duration_count_before + 1
    assert metric_value(after_scrape, active_sample) == 0
  end

  test "upstream errors, TTS retries, tool calls and BEAM gauges are reported" do
    upstream_sample =
      ~s(soniox_openai_bridge_upstream_errors_total{kind="metrics_timeout",service="soniox_metrics_test"})

    tts_sample = "soniox_openai_bridge_tts_stream_limit_retries_total"
    tool_count_sample = "soniox_openai_bridge_tool_calls_total"
    tool_duration_count_sample = "soniox_openai_bridge_tool_call_duration_seconds_count"

    before = scrape().body
    upstream_before = metric_value(before, upstream_sample)
    tts_before = metric_value(before, tts_sample)
    tool_count_before = metric_value(before, tool_count_sample)
    tool_duration_count_before = metric_value(before, tool_duration_count_sample)

    Telemetry.upstream_error("soniox_metrics_test", "metrics_timeout")
    Telemetry.tts_stream_limit_retry()
    Telemetry.tool_call_finished(50_000_000)
    Metrics.emit_beam_measurements()

    after_scrape = scrape().body
    assert metric_value(after_scrape, upstream_sample) == upstream_before + 1
    assert metric_value(after_scrape, tts_sample) == tts_before + 1
    assert metric_value(after_scrape, tool_count_sample) == tool_count_before + 1

    assert metric_value(after_scrape, tool_duration_count_sample) ==
             tool_duration_count_before + 1

    memory = metric_value(after_scrape, "soniox_openai_bridge_beam_memory_bytes")
    run_queue = metric_value(after_scrape, "soniox_openai_bridge_beam_run_queue_length")

    assert memory > 0
    assert run_queue >= 0
  end

  test "metrics listener serves only /metrics and speech listener does not serve /metrics" do
    assert %Req.Response{status: 404} = Req.get!(metrics_url("/healthz"), retry: false)
    assert %Req.Response{status: 404} = Req.get!(speech_url("/metrics"), retry: false)
  end

  test "no metric label carries call, user or voice identifiers" do
    body = scrape().body

    refute body =~ ~r/\b(call_id|user|voice)=/
  end

  defp scrape do
    Req.get!(metrics_url("/metrics"), retry: false)
  end

  defp metrics_url(path), do: "http://127.0.0.1:#{config().metrics_port}#{path}"

  defp speech_url(path), do: "http://127.0.0.1:#{config().listen_port}#{path}"

  defp config do
    Application.fetch_env!(:soniox_openai_bridge, Config)
  end

  defp metric_value(body, sample) do
    body
    |> String.split("\n")
    |> Enum.find_value(0, fn line ->
      if String.starts_with?(line, sample <> " ") do
        line
        |> String.split(" ")
        |> List.last()
        |> String.to_integer()
      end
    end)
  end

  defp label_keys(body) do
    ~r/\{([^}]*)\}/
    |> Regex.scan(body, capture: :all_but_first)
    |> Enum.flat_map(fn [labels] ->
      labels
      |> String.split(",")
      |> Enum.map(fn pair -> pair |> String.split("=") |> List.first() end)
    end)
    |> Enum.uniq()
  end
end

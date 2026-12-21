defmodule SonioxOpenaiBridge.Metrics do
  @moduledoc """
  Prometheus metric definitions for the bridge.

  The exported families are:

    * `soniox_openai_bridge_requests_total{endpoint,status}` and
      `soniox_openai_bridge_request_duration_seconds` by endpoint and status.
    * `soniox_openai_bridge_upstream_errors_total{service,kind}`.
    * `soniox_openai_bridge_tts_stream_limit_retries_total`.
    * `soniox_openai_bridge_active_calls` gauge, `soniox_openai_bridge_rejected_calls_total`,
      `soniox_openai_bridge_call_duration_seconds` and
      `soniox_openai_bridge_calls_total{reason}`.
    * `soniox_openai_bridge_tool_calls_total` and
      `soniox_openai_bridge_tool_call_duration_seconds`.
    * `soniox_openai_bridge_beam_memory_bytes` and
      `soniox_openai_bridge_beam_run_queue_length`.

  Label keys are restricted to `endpoint`, `status`, `service`, `kind` and
  `reason`; no call, user or voice identifiers are recorded. Emit events
  through `SonioxOpenaiBridge.Telemetry` rather than calling this module.
  """

  alias TelemetryMetricsPrometheus.Core

  @request_buckets [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0]
  @call_buckets [0.1, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0, 60.0, 300.0, 600.0, 1800.0, 7200.0]
  @tool_call_buckets [0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0, 30.0, 60.0, 300.0, 600.0]

  @doc """
  Metric definitions tracked by the Prometheus reporter.
  """
  @spec metrics() :: [Telemetry.Metrics.t()]
  def metrics do
    [
      Telemetry.Metrics.counter("soniox_openai_bridge.requests.total",
        event_name: [:soniox_openai_bridge, :request, :stop],
        measurement: :count,
        tags: [:endpoint, :status]
      ),
      Telemetry.Metrics.distribution("soniox_openai_bridge.request.duration.seconds",
        event_name: [:soniox_openai_bridge, :request, :stop],
        measurement: :duration,
        unit: {:native, :second},
        tags: [:endpoint, :status],
        reporter_options: [buckets: @request_buckets]
      ),
      Telemetry.Metrics.counter("soniox_openai_bridge.upstream_errors.total",
        event_name: [:soniox_openai_bridge, :upstream_error],
        measurement: :count,
        tags: [:service, :kind]
      ),
      Telemetry.Metrics.counter("soniox_openai_bridge.tts_stream_limit_retries.total",
        event_name: [:soniox_openai_bridge, :tts, :stream_limit_retry],
        measurement: :count
      ),
      Telemetry.Metrics.sum("soniox_openai_bridge.active_calls",
        event_name: [:soniox_openai_bridge, :call, :active],
        measurement: :delta,
        reporter_options: [prometheus_type: :gauge]
      ),
      Telemetry.Metrics.counter("soniox_openai_bridge.rejected_calls.total",
        event_name: [:soniox_openai_bridge, :call, :rejected],
        measurement: :count
      ),
      Telemetry.Metrics.distribution("soniox_openai_bridge.call.duration.seconds",
        event_name: [:soniox_openai_bridge, :call, :ended],
        measurement: :duration,
        unit: {:native, :second},
        reporter_options: [buckets: @call_buckets]
      ),
      Telemetry.Metrics.counter("soniox_openai_bridge.calls.total",
        event_name: [:soniox_openai_bridge, :call, :ended],
        measurement: :count,
        tags: [:reason]
      ),
      Telemetry.Metrics.counter("soniox_openai_bridge.tool_calls.total",
        event_name: [:soniox_openai_bridge, :tool_call, :stop],
        measurement: :count
      ),
      Telemetry.Metrics.distribution("soniox_openai_bridge.tool_call.duration.seconds",
        event_name: [:soniox_openai_bridge, :tool_call, :stop],
        measurement: :duration,
        unit: {:native, :second},
        reporter_options: [buckets: @tool_call_buckets]
      ),
      Telemetry.Metrics.last_value("soniox_openai_bridge.beam.memory.bytes",
        event_name: [:vm, :memory],
        measurement: :total,
        unit: :byte
      ),
      Telemetry.Metrics.last_value("soniox_openai_bridge.beam.run_queue.length",
        event_name: [:vm, :total_run_queue_lengths],
        measurement: :total
      )
    ]
  end

  @doc """
  Child spec for the `TelemetryMetricsPrometheus.Core` reporter.

  `start_async: false` attaches all telemetry handlers during reporter
  init/1, so children started later in the supervision tree never emit
  events before handlers exist.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(_opts) do
    Core.child_spec(
      name: __MODULE__,
      metrics: metrics(),
      start_async: false
    )
  end

  @doc """
  Emits the BEAM memory and run queue measurements once.

  telemetry_poller's default poller refreshes them periodically, but emitting
  at startup keeps the gauges present even before its first tick.
  """
  @spec emit_beam_measurements() :: :ok
  def emit_beam_measurements do
    :telemetry.execute([:vm, :memory], Map.new(:erlang.memory()), %{})

    total = :erlang.statistics(:total_run_queue_lengths_all)
    cpu = :erlang.statistics(:total_run_queue_lengths)

    :telemetry.execute(
      [:vm, :total_run_queue_lengths],
      %{total: total, cpu: cpu, io: total - cpu},
      %{}
    )

    :ok
  end
end

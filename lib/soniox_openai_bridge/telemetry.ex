defmodule SonioxOpenaiBridge.Telemetry do
  @moduledoc """
  Public telemetry contract for the bridge.

  Emit bridge events through these helpers rather than calling
  `SonioxOpenaiBridge.Metrics` internals, so the event names, measurements and
  metadata stay stable:

    * `request_stop(endpoint, status, duration_native_time)` emits
      `[:soniox_openai_bridge, :request, :stop]` with measurements
      `%{count: 1, duration: duration_native_time}` and metadata
      `%{endpoint: endpoint, status: status}`.
    * `upstream_error(service, kind)` emits
      `[:soniox_openai_bridge, :upstream_error]` with measurements `%{count: 1}`
      and metadata `%{service: service, kind: kind}`.
    * `tts_stream_limit_retry()` emits
      `[:soniox_openai_bridge, :tts, :stream_limit_retry]` with measurements
      `%{count: 1}` and metadata `%{}`.
    * `call_started()` emits `[:soniox_openai_bridge, :call, :active]` with
      measurements `%{delta: 1}` and metadata `%{}`.
    * `call_rejected()` emits `[:soniox_openai_bridge, :call, :rejected]` with
      measurements `%{count: 1}` and metadata `%{}`.
    * `call_ended(reason, duration_native_time)` emits both
      `[:soniox_openai_bridge, :call, :ended]` with measurements
      `%{count: 1, duration: duration_native_time}` and metadata
      `%{reason: reason}`, and `[:soniox_openai_bridge, :call, :active]` with
      measurements `%{delta: -1}` and metadata `%{}`.
    * `tool_call_finished(duration_native_time)` emits
      `[:soniox_openai_bridge, :tool_call, :stop]` with measurements
      `%{count: 1, duration: duration_native_time}` and metadata `%{}`.
  """

  @doc """
  Records a finished request for the given endpoint label and HTTP status.
  """
  @spec request_stop(
          endpoint :: String.t(),
          status :: pos_integer(),
          duration_native_time :: integer()
        ) ::
          :ok
  def request_stop(endpoint, status, duration_native_time) do
    :telemetry.execute(
      [:soniox_openai_bridge, :request, :stop],
      %{count: 1, duration: duration_native_time},
      %{endpoint: endpoint, status: status}
    )
  end

  @doc """
  Records an error returned by a Soniox upstream service.
  """
  @spec upstream_error(service :: String.t(), kind :: String.t()) :: :ok
  def upstream_error(service, kind) do
    :telemetry.execute(
      [:soniox_openai_bridge, :upstream_error],
      %{count: 1},
      %{service: service, kind: kind}
    )
  end

  @doc """
  Records a TTS stream that was retried after hitting the stream limit.
  """
  @spec tts_stream_limit_retry() :: :ok
  def tts_stream_limit_retry do
    :telemetry.execute(
      [:soniox_openai_bridge, :tts, :stream_limit_retry],
      %{count: 1},
      %{}
    )
  end

  @doc """
  Records that a call became active.

  In GLOSSARY terms, a call maps to one Omnio Interaction.
  """
  @spec call_started() :: :ok
  def call_started do
    :telemetry.execute([:soniox_openai_bridge, :call, :active], %{delta: 1}, %{})
  end

  @doc """
  Records that a call was rejected before becoming active.
  """
  @spec call_rejected() :: :ok
  def call_rejected do
    :telemetry.execute([:soniox_openai_bridge, :call, :rejected], %{count: 1}, %{})
  end

  @doc """
  Records that an active call ended with the given reason and duration.
  """
  @spec call_ended(reason :: String.t(), duration_native_time :: integer()) :: :ok
  def call_ended(reason, duration_native_time) do
    :telemetry.execute(
      [:soniox_openai_bridge, :call, :ended],
      %{count: 1, duration: duration_native_time},
      %{reason: reason}
    )

    :telemetry.execute([:soniox_openai_bridge, :call, :active], %{delta: -1}, %{})
  end

  @doc """
  Records a finished tool call and its duration.

  In GLOSSARY terms, this records one Tool round trip and its duration.
  """
  @spec tool_call_finished(duration_native_time :: integer()) :: :ok
  def tool_call_finished(duration_native_time) do
    :telemetry.execute(
      [:soniox_openai_bridge, :tool_call, :stop],
      %{count: 1, duration: duration_native_time},
      %{}
    )
  end
end

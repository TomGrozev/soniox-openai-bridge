import Config

config :soniox_openai_bridge,
  omnio_base_url: "wss://interactions-rt.soniox.com/v1/interactions-websocket",
  position_interval_ms: 250,
  max_call_duration_ms: 7_200_000,
  tts_retry_delays_ms: [500, 1_000, 2_000, 4_000],
  tts_stream_timeout_ms: 180_000,
  tts_keepalive_interval_ms: 25_000

config :logger, :default_handler, formatter: {SonioxOpenaiBridge.LogFormatter, %{}}

config :logger, :default_formatter,
  metadata: [
    :delay_ms,
    :voice,
    :format,
    :characters,
    :bytes,
    :duration_ms,
    :status,
    :call_id,
    :model,
    :event,
    :reason,
    :requested_voice,
    :endpoint,
    :input_audio_seconds,
    :output_audio_seconds,
    :tool_count
  ]

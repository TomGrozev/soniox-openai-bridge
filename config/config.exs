import Config

config :soniox_openai_bridge,
  stt_base_url: "https://api.soniox.com",
  tts_base_url: "wss://tts-rt.soniox.com",
  omnio_base_url: "wss://interactions-rt.soniox.com/v1/interactions-websocket",
  position_interval_ms: 250,
  max_call_duration_ms: 7_200_000,
  tts_retry_delays_ms: [500, 1_000, 2_000, 4_000]

config :logger, :default_handler, formatter: {SonioxOpenaiBridge.LogFormatter, %{}}

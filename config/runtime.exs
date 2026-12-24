import Config

config = SonioxOpenaiBridge.Config.load!(System.get_env())

config :soniox_openai_bridge, SonioxOpenaiBridge.Config, config

config :soniox_openai_bridge,
  stt_base_url: config.stt_base_url,
  tts_base_url: config.tts_base_url,
  omnio_base_url: config.omnio_base_url

config :logger, level: config.log_level

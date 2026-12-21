import Config

config = SonioxOpenaiBridge.Config.load!(System.get_env())

config :soniox_openai_bridge, SonioxOpenaiBridge.Config, config

{stt_base_url, tts_base_url} = SonioxOpenaiBridge.Config.speech_base_urls(config)

config :soniox_openai_bridge,
  stt_base_url: stt_base_url,
  tts_base_url: tts_base_url

config :logger, level: config.log_level

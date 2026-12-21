import Config

config = SonioxOpenaiBridge.Config.load!(System.get_env())

config :soniox_openai_bridge, SonioxOpenaiBridge.Config, config
config :logger, level: config.log_level

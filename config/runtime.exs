import Config

case SonioxOpenaiBridge.Config.load(System.get_env()) do
  {:ok, config} ->
    config :soniox_openai_bridge, SonioxOpenaiBridge.Config, config
    config :logger, level: config.log_level

  {:error, message} ->
    raise message
end

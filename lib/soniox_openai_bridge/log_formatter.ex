defmodule SonioxOpenaiBridge.LogFormatter do
  @moduledoc "JSON-line formatter for the default `:logger` handler."

  @spec format(event :: :logger.log_event(), config :: term()) :: IO.chardata()
  def format(_event, _config) do
    raise "not implemented"
  end
end

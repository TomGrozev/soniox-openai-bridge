defmodule SonioxOpenaiBridge.Config do
  @moduledoc "Runtime configuration loaded from the environment."

  @type region :: :us | :eu | :jp

  @type t :: %__MODULE__{
          api_key: String.t(),
          region: region(),
          omnio_api_key: String.t() | nil,
          omnio_voice: String.t(),
          omnio_tool_timeout_s: pos_integer(),
          omnio_max_calls: pos_integer(),
          tts_max_streams: pos_integer(),
          stt_model: String.t(),
          tts_model: String.t(),
          tts_voice: String.t(),
          tts_language: String.t(),
          tts_audio_format: String.t(),
          log_level: Logger.level(),
          metrics_port: :inet.port_number(),
          listen_port: :inet.port_number()
        }

  defstruct [
    :api_key,
    :region,
    :omnio_api_key,
    :omnio_voice,
    :omnio_tool_timeout_s,
    :omnio_max_calls,
    :tts_max_streams,
    :stt_model,
    :tts_model,
    :tts_voice,
    :tts_language,
    :tts_audio_format,
    :log_level,
    :metrics_port,
    :listen_port
  ]

  @doc """
  Reads and checks the environment map, applying the documented defaults.

  Returns `{:error, message}` with a message naming the offending variable when a
  value is missing or invalid.
  """
  @spec load(env :: %{optional(String.t()) => String.t()}) :: {:ok, t()} | {:error, String.t()}
  def load(_env) do
    raise "not implemented"
  end
end

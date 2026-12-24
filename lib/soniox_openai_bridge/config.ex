defmodule SonioxOpenaiBridge.Config do
  @moduledoc "Runtime configuration loaded from the environment."

  @type region :: :us | :eu | :jp

  @type t :: %__MODULE__{
          api_key: String.t(),
          region: region(),
          stt_base_url: String.t(),
          tts_base_url: String.t(),
          omnio_base_url: String.t(),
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
    :stt_base_url,
    :tts_base_url,
    :omnio_base_url,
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

  @regions %{"us" => :us, "eu" => :eu, "jp" => :jp}

  @doc """
  Reads and checks the environment map, applying the documented defaults.

  String values are used as given; whitespace-only values count as empty.
  Returns `{:error, message}` with a message naming the offending variable when
  a value is missing or invalid.
  """
  @spec load(env :: %{optional(String.t()) => String.t()}) :: {:ok, t()} | {:error, String.t()}
  def load(env) do
    with {:ok, core} <- load_core(env),
         {:ok, omnio} <- load_omnio(env),
         {:ok, tts} <- load_tts(env),
         {:ok, server} <- load_server(env) do
      values =
        core
        |> Map.merge(omnio)
        |> Map.merge(tts)
        |> Map.merge(server)

      {:ok, struct!(__MODULE__, values)}
    end
  end

  @doc """
  Like `load/1`, but returns the config or raises with the error message.
  """
  @spec load!(env :: %{optional(String.t()) => String.t()}) :: t()
  def load!(env) do
    case load(env) do
      {:ok, config} -> config
      {:error, message} -> raise message
    end
  end

  @doc """
  Returns the STT and TTS base URLs from the config as `{stt_base_url, tts_base_url}`.
  """
  @spec speech_base_urls(t()) :: {String.t(), String.t()}
  def speech_base_urls(%__MODULE__{stt_base_url: stt, tts_base_url: tts}), do: {stt, tts}

  defp load_core(env) do
    with {:ok, api_key} <- required(env, "SONIOX_API_KEY"),
         {:ok, region} <- region(env) do
      {stt_base_url, tts_base_url} = base_urls(region)

      {:ok,
       %{
         api_key: api_key,
         region: region,
         stt_base_url: stt_base_url,
         tts_base_url: tts_base_url
       }}
    end
  end

  defp load_omnio(env) do
    with {:ok, base_url} <-
           websocket_url(
             env,
             "SONIOX_OMNIO_BASE_URL",
             "wss://interactions-rt.soniox.com/v1/interactions-websocket"
           ),
         {:ok, api_key} <- optional(env, "SONIOX_OMNIO_API_KEY"),
         {:ok, voice} <- non_empty(env, "SONIOX_OMNIO_VOICE", "Emma"),
         {:ok, tool_timeout_s} <- positive_int(env, "SONIOX_OMNIO_TOOL_TIMEOUT_S", 600),
         {:ok, max_calls} <- positive_int(env, "SONIOX_OMNIO_MAX_CALLS", 2) do
      {:ok,
       %{
         omnio_base_url: base_url,
         omnio_api_key: api_key,
         omnio_voice: voice,
         omnio_tool_timeout_s: tool_timeout_s,
         omnio_max_calls: max_calls
       }}
    end
  end

  defp load_tts(env) do
    with {:ok, max_streams} <- positive_int(env, "SONIOX_TTS_MAX_STREAMS", 3),
         {:ok, stt_model} <- non_empty(env, "SONIOX_STT_MODEL", "stt-rt-v6"),
         {:ok, tts_model} <- non_empty(env, "SONIOX_TTS_MODEL", "tts-rt-v2"),
         {:ok, voice} <- non_empty(env, "SONIOX_TTS_VOICE", "Emma"),
         {:ok, language} <- non_empty(env, "SONIOX_TTS_LANGUAGE", "en"),
         {:ok, audio_format} <- non_empty(env, "SONIOX_TTS_AUDIO_FORMAT", "mp3") do
      {:ok,
       %{
         tts_max_streams: max_streams,
         stt_model: stt_model,
         tts_model: tts_model,
         tts_voice: voice,
         tts_language: language,
         tts_audio_format: audio_format
       }}
    end
  end

  defp load_server(env) do
    with {:ok, log_level} <- log_level(env),
         {:ok, metrics_port} <- port(env, "SONIOX_METRICS_PORT", 9568),
         {:ok, listen_port} <- port(env, "LISTEN_PORT", 8099) do
      {:ok,
       %{
         log_level: log_level,
         metrics_port: metrics_port,
         listen_port: listen_port
       }}
    end
  end

  defp required(env, key) do
    case Map.fetch(env, key) do
      :error -> {:error, "#{key} is required"}
      {:ok, value} -> if blank?(value), do: {:error, "#{key} is required"}, else: {:ok, value}
    end
  end

  defp optional(env, key) do
    case Map.fetch(env, key) do
      :error ->
        {:ok, nil}

      {:ok, value} ->
        if blank?(value), do: {:error, "#{key} must not be empty"}, else: {:ok, value}
    end
  end

  defp non_empty(env, key, default) do
    case Map.fetch(env, key) do
      :error ->
        {:ok, default}

      {:ok, value} ->
        if blank?(value), do: {:error, "#{key} must not be empty"}, else: {:ok, value}
    end
  end

  defp websocket_url(env, key, default) do
    case non_empty(env, key, default) do
      {:ok, value} -> validate_websocket_url(key, value)
      error -> error
    end
  end

  defp validate_websocket_url(key, value) do
    uri = URI.parse(value)

    if uri.scheme in ["ws", "wss"] and uri.host not in [nil, ""] do
      {:ok, value}
    else
      {:error, "#{key} must be a ws:// or wss:// URL with a host"}
    end
  end

  defp region(env) do
    case non_empty(env, "SONIOX_REGION", "us") do
      {:ok, value} -> fetch_region(value)
      error -> error
    end
  end

  defp fetch_region(value) do
    case Map.fetch(@regions, value) do
      {:ok, region} -> {:ok, region}
      :error -> {:error, "SONIOX_REGION must be us, eu or jp"}
    end
  end

  defp base_urls(:us), do: {"https://api.soniox.com", "wss://tts-rt.soniox.com"}

  defp base_urls(region) when region in [:eu, :jp] do
    {"https://api.#{region}.soniox.com", "wss://tts-rt.#{region}.soniox.com"}
  end

  defp log_level(env) do
    case non_empty(env, "SONIOX_LOG_LEVEL", "info") do
      {:ok, value} -> find_log_level(value)
      error -> error
    end
  end

  defp find_log_level(value) do
    case Enum.find(Logger.levels(), &(Atom.to_string(&1) == value)) do
      nil -> {:error, "SONIOX_LOG_LEVEL must be a logger level"}
      level -> {:ok, level}
    end
  end

  defp positive_int(env, key, default) do
    integer(env, key, default, &(&1 > 0), "must be a positive integer")
  end

  defp port(env, key, default) do
    integer(env, key, default, &(&1 in 1..65_535), "must be an integer between 1 and 65535")
  end

  defp integer(env, key, default, in_range?, error) do
    case Map.fetch(env, key) do
      :error -> {:ok, default}
      {:ok, value} -> parse_integer(value, key, in_range?, error)
    end
  end

  defp parse_integer(value, key, in_range?, error) do
    case Integer.parse(value) do
      {n, ""} -> check_range(n, key, in_range?, error)
      _ -> {:error, "#{key} #{error}"}
    end
  end

  defp check_range(n, key, in_range?, error) do
    if in_range?.(n), do: {:ok, n}, else: {:error, "#{key} #{error}"}
  end

  defp blank?(value), do: value =~ ~r/\A\s*\z/
end

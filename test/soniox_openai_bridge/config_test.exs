defmodule SonioxOpenaiBridge.ConfigTest do
  use ExUnit.Case, async: true

  alias SonioxOpenaiBridge.Config

  @required %{"SONIOX_API_KEY" => "secret"}

  describe "defaults" do
    test "only the API key set matches the spec default table" do
      assert {:ok, config} = Config.load(@required)

      assert config.api_key == "secret"
      assert config.region == :us
      assert config.omnio_base_url == "wss://interactions-rt.soniox.com/v1/interactions-websocket"
      assert config.omnio_api_key == nil
      assert config.omnio_voice == "Emma"
      assert config.omnio_tool_timeout_s == 600
      assert config.omnio_max_calls == 2
      assert config.tts_max_streams == 3
      assert config.stt_model == "stt-rt-v6"
      assert config.tts_model == "tts-rt-v2"
      assert config.tts_voice == "Emma"
      assert config.tts_language == "en"
      assert config.tts_audio_format == "mp3"
      assert config.log_level == :info
      assert config.metrics_port == 9568
      assert config.listen_port == 8099
    end

    test "optional Omnio key unset is nil" do
      assert {:ok, config} = Config.load(@required)
      assert config.omnio_api_key == nil
    end

    test "derives speech base URLs from the region" do
      assert {:ok, us} = Config.load(@required)
      assert us.stt_base_url == "https://api.soniox.com"
      assert us.tts_base_url == "wss://tts-rt.soniox.com"

      for {region, stt, tts} <- [
            {"eu", "https://api.eu.soniox.com", "wss://tts-rt.eu.soniox.com"},
            {"jp", "https://api.jp.soniox.com", "wss://tts-rt.jp.soniox.com"}
          ] do
        assert {:ok, config} = Config.load(Map.put(@required, "SONIOX_REGION", region))
        assert config.stt_base_url == stt
        assert config.tts_base_url == tts
      end
    end
  end

  describe "invalid values" do
    @bad_values [
      {"SONIOX_API_KEY", :missing},
      {"SONIOX_API_KEY", ""},
      {"SONIOX_API_KEY", "   "},
      {"SONIOX_REGION", "fr"},
      {"SONIOX_REGION", ""},
      {"SONIOX_REGION", " eu "},
      {"SONIOX_LOG_LEVEL", " info "},
      {"LISTEN_PORT", " 8099 "},
      {"SONIOX_OMNIO_BASE_URL", ""},
      {"SONIOX_OMNIO_BASE_URL", "   "},
      {"SONIOX_OMNIO_BASE_URL", "http://omnio.test/v1/interactions-websocket"},
      {"SONIOX_OMNIO_BASE_URL", "https://omnio.test/v1/interactions-websocket"},
      {"SONIOX_OMNIO_BASE_URL", "omnio.test/v1/interactions-websocket"},
      {"SONIOX_OMNIO_BASE_URL", "wss://"},
      {"SONIOX_OMNIO_BASE_URL", "ws:///v1/interactions-websocket"},
      {"SONIOX_OMNIO_API_KEY", ""},
      {"SONIOX_OMNIO_VOICE", ""},
      {"SONIOX_OMNIO_TOOL_TIMEOUT_S", "0"},
      {"SONIOX_OMNIO_TOOL_TIMEOUT_S", "-5"},
      {"SONIOX_OMNIO_TOOL_TIMEOUT_S", "abc"},
      {"SONIOX_OMNIO_TOOL_TIMEOUT_S", "1.5"},
      {"SONIOX_OMNIO_MAX_CALLS", "0"},
      {"SONIOX_OMNIO_MAX_CALLS", "nope"},
      {"SONIOX_TTS_MAX_STREAMS", "0"},
      {"SONIOX_TTS_MAX_STREAMS", "nope"},
      {"SONIOX_STT_MODEL", ""},
      {"SONIOX_TTS_MODEL", ""},
      {"SONIOX_TTS_VOICE", ""},
      {"SONIOX_TTS_LANGUAGE", ""},
      {"SONIOX_TTS_AUDIO_FORMAT", ""},
      {"SONIOX_LOG_LEVEL", "warn"},
      {"SONIOX_LOG_LEVEL", "verbose"},
      {"SONIOX_METRICS_PORT", "0"},
      {"SONIOX_METRICS_PORT", "65536"},
      {"SONIOX_METRICS_PORT", "abc"},
      {"LISTEN_PORT", "0"},
      {"LISTEN_PORT", "65536"},
      {"LISTEN_PORT", "abc"}
    ]

    for {variable, value} <- @bad_values do
      test "#{variable} = #{inspect(value)} returns an error naming it" do
        env =
          case unquote(Macro.escape(value)) do
            :missing -> Map.delete(@required, unquote(variable))
            value -> Map.put(@required, unquote(variable), value)
          end

        assert {:error, message} = Config.load(env)
        assert message =~ unquote(variable)
      end
    end
  end

  describe "valid parsed values" do
    test "parses atoms, integers and strings" do
      env = %{
        "SONIOX_API_KEY" => "secret",
        "SONIOX_REGION" => "jp",
        "SONIOX_OMNIO_BASE_URL" => "wss://omnio.test/v1/interactions-websocket",
        "SONIOX_OMNIO_API_KEY" => "omnio-secret",
        "SONIOX_OMNIO_VOICE" => "Voice",
        "SONIOX_OMNIO_TOOL_TIMEOUT_S" => "120",
        "SONIOX_OMNIO_MAX_CALLS" => "4",
        "SONIOX_TTS_MAX_STREAMS" => "5",
        "SONIOX_STT_MODEL" => "stt-custom",
        "SONIOX_TTS_MODEL" => "tts-custom",
        "SONIOX_TTS_VOICE" => "TTS Voice",
        "SONIOX_TTS_LANGUAGE" => "de",
        "SONIOX_TTS_AUDIO_FORMAT" => "pcm",
        "SONIOX_LOG_LEVEL" => "debug",
        "SONIOX_METRICS_PORT" => "9600",
        "LISTEN_PORT" => "9000"
      }

      assert {:ok, config} = Config.load(env)

      assert config.api_key == "secret"
      assert config.region == :jp
      assert config.omnio_base_url == "wss://omnio.test/v1/interactions-websocket"
      assert config.omnio_api_key == "omnio-secret"
      assert config.omnio_voice == "Voice"
      assert config.omnio_tool_timeout_s == 120
      assert config.omnio_max_calls == 4
      assert config.tts_max_streams == 5
      assert config.stt_model == "stt-custom"
      assert config.tts_model == "tts-custom"
      assert config.tts_voice == "TTS Voice"
      assert config.tts_language == "de"
      assert config.tts_audio_format == "pcm"
      assert config.log_level == :debug
      assert config.metrics_port == 9600
      assert config.listen_port == 9000
    end

    test "accepts ws and wss Omnio base URLs with a host" do
      for url <- [
            "ws://omnio.test/v1/interactions-websocket",
            "wss://omnio.test/v1/interactions-websocket",
            "ws://127.0.0.1:8080/v1/interactions-websocket"
          ] do
        assert {:ok, config} = Config.load(Map.put(@required, "SONIOX_OMNIO_BASE_URL", url))
        assert config.omnio_base_url == url
      end
    end

    test "accepts every region and logger level in the spec" do
      for {region, atom} <- [{"us", :us}, {"eu", :eu}, {"jp", :jp}] do
        assert {:ok, config} = Config.load(Map.put(@required, "SONIOX_REGION", region))
        assert config.region == atom
      end

      for level <- ~w(emergency alert critical error warning info debug notice) do
        assert {:ok, config} = Config.load(Map.put(@required, "SONIOX_LOG_LEVEL", level))
        assert config.log_level == String.to_existing_atom(level)
      end
    end
  end

  describe "load!/1" do
    test "returns the config on valid values" do
      assert %Config{api_key: "secret", region: :us} = Config.load!(@required)
    end

    test "raises with the error message naming the variable" do
      assert_raise RuntimeError, ~r/SONIOX_API_KEY/, fn ->
        Config.load!(%{})
      end
    end
  end
end

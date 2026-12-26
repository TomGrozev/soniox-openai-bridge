defmodule SonioxOpenaiBridge.Speech do
  @moduledoc "Streams synthesized speech from the Soniox TTS pool over HTTP."

  import Plug.Conn

  require Logger

  alias SonioxOpenaiBridge.Config
  alias SonioxOpenaiBridge.Speech.Pool

  @app :soniox_openai_bridge

  @formats %{
    "mp3" => {"mp3", "audio/mpeg"},
    "wav" => {"wav", "audio/wav"},
    "pcm" => {"pcm_s16le", "audio/L16"},
    "opus" => {"opus", "audio/opus"},
    "aac" => {"aac", "audio/aac"},
    "flac" => {"flac", "audio/flac"}
  }

  @doc """
  Handles `POST /v1/audio/speech`, streaming synthesized audio chunks to the client.
  """
  @spec handle(Plug.Conn.t()) :: Plug.Conn.t()
  def handle(conn) do
    config = Application.fetch_env!(@app, Config)
    started = System.monotonic_time(:millisecond)
    {raw, conn} = read_full_body(conn, "")

    case JSON.decode(raw) do
      {:ok, decoded} ->
        body = if is_map(decoded), do: decoded, else: %{}
        handle_body(conn, config, body, started)

      {:error, _reason} ->
        respond_error(
          conn,
          request_meta(config, %{}),
          0,
          started,
          400,
          "speech request body must be JSON"
        )
    end
  end

  defp handle_body(conn, config, %{"input" => text} = body, started) when is_binary(text) do
    {options, content_type} = speech_options(config, body)

    meta = %{
      voice: options["voice"],
      format: options["audio_format"],
      characters: String.length(text)
    }

    if String.trim(text) == "" do
      respond_error(
        conn,
        meta,
        0,
        started,
        400,
        "speech request requires a non-empty input"
      )
    else
      synthesize(conn, options, content_type, text, meta, started)
    end
  end

  defp handle_body(conn, config, body, started) do
    respond_error(
      conn,
      request_meta(config, body),
      0,
      started,
      400,
      "speech request requires a non-empty input"
    )
  end

  defp speech_options(config, body) do
    {audio_format, content_type} = format(body, config)

    options = %{
      "model" => string_or(body["model"], config.tts_model),
      "language" => language(body["language"], config.tts_language),
      "voice" => string_or(body["voice"], config.tts_voice),
      "audio_format" => audio_format
    }

    options =
      case body["speed"] do
        speed when is_number(speed) ->
          Map.put(options, "speed", (speed * 1.0) |> max(0.7) |> min(1.3))

        _other ->
          options
      end

    {options, content_type}
  end

  defp format(body, config) do
    requested =
      case body["response_format"] do
        value when is_binary(value) and value != "" -> value |> String.trim() |> String.downcase()
        _other -> String.downcase(config.tts_audio_format)
      end

    Map.get(@formats, requested) ||
      Map.get(@formats, String.downcase(config.tts_audio_format)) ||
      Map.fetch!(@formats, "mp3")
  end

  defp string_or(value, _fallback) when is_binary(value) and value != "", do: value
  defp string_or(_value, fallback), do: fallback

  defp language(value, fallback) do
    value
    |> string_or(fallback)
    |> String.split("-", parts: 2)
    |> hd()
    |> String.downcase()
  end

  defp synthesize(conn, options, content_type, text, meta, started) do
    parent = self()
    tag = make_ref()

    task =
      Task.Supervisor.async_nolink(SonioxOpenaiBridge.TaskSupervisor, fn ->
        Pool.synthesize(options, text, fn chunk -> send(parent, {tag, :chunk, chunk}) end)
      end)

    await_first_chunk(conn, content_type, meta, started, tag, task)
  end

  defp await_first_chunk(conn, content_type, meta, started, tag, task) do
    ref = task.ref

    receive do
      {^tag, :chunk, data} ->
        conn =
          conn
          |> put_resp_content_type(content_type, nil)
          |> send_chunked(200)

        case chunk(conn, data) do
          {:ok, conn} ->
            stream_chunks(conn, meta, started, tag, task, byte_size(data))

          {:error, _reason} ->
            Task.shutdown(task, :brutal_kill)
            log_request(:info, "speech request", meta, 0, started, 200)
            conn
        end

      {^ref, :ok} ->
        Process.demonitor(ref, [:flush])
        respond_error(conn, meta, 0, started, 502, "Soniox returned no audio")

      {^ref, {:error, %{status: status, message: message}}} ->
        Process.demonitor(ref, [:flush])
        respond_error(conn, meta, 0, started, status, message)

      {:DOWN, ^ref, :process, _pid, _reason} ->
        respond_error(conn, meta, 0, started, 502, "Soniox speech synthesis failed")
    end
  end

  defp stream_chunks(conn, meta, started, tag, task, bytes) do
    ref = task.ref

    receive do
      {^tag, :chunk, data} ->
        case chunk(conn, data) do
          {:ok, conn} ->
            stream_chunks(conn, meta, started, tag, task, bytes + byte_size(data))

          {:error, _reason} ->
            Task.shutdown(task, :brutal_kill)
            log_request(:info, "speech request", meta, bytes, started, 200)
            conn
        end

      {^ref, :ok} ->
        Process.demonitor(ref, [:flush])
        log_request(:info, "speech request", meta, bytes, started, 200)
        conn

      {^ref, {:error, %{status: status, message: message}}} ->
        Process.demonitor(ref, [:flush])
        log_failure(meta, bytes, started, status, message)
        conn

      {:DOWN, ^ref, :process, _pid, _reason} ->
        log_failure(meta, bytes, started, 502, "Soniox speech synthesis failed")
        conn
    end
  end

  defp request_meta(config, body) do
    {options, _content_type} = speech_options(config, body)

    %{voice: options["voice"], format: options["audio_format"], characters: 0}
  end

  defp respond_error(conn, meta, bytes, started, status, message) do
    log_failure(meta, bytes, started, status, message)

    conn
    |> put_resp_content_type("application/json", nil)
    |> send_resp(
      status,
      JSON.encode!(%{error: %{message: message, type: "bridge_error"}})
    )
  end

  defp log_failure(meta, bytes, started, status, message) do
    log_request(:warning, "speech failed: " <> message, meta, bytes, started, status)
  end

  defp log_request(level, message, meta, bytes, started, status) do
    metadata = [
      endpoint: "/v1/audio/speech",
      voice: meta.voice,
      format: meta.format,
      characters: meta.characters,
      bytes: bytes,
      duration_ms: System.monotonic_time(:millisecond) - started,
      status: status
    ]

    case level do
      :info -> Logger.info(message, metadata)
      :warning -> Logger.warning(message, metadata)
    end
  end

  defp read_full_body(conn, acc) do
    case read_body(conn) do
      {:ok, body, conn} -> {acc <> body, conn}
      {:more, body, conn} -> read_full_body(conn, acc <> body)
      {:error, _reason} -> {acc, conn}
    end
  end
end

defmodule SonioxOpenaiBridge.Transcription do
  @moduledoc "Handles speech-to-text uploads on `POST /v1/audio/transcriptions`."

  import Plug.Conn

  require Logger

  alias SonioxOpenaiBridge.Config
  alias SonioxOpenaiBridge.Telemetry
  alias SonioxOpenaiBridge.Transcription.Multipart
  alias SonioxOpenaiBridge.Transcription.Soniox

  @max_upload_bytes 25 * 1024 * 1024
  @read_chunk_bytes 64 * 1024
  @context_key {__MODULE__, :log_context}
  @sent_key {__MODULE__, :response_sent}

  @spec handle(Plug.Conn.t()) :: Plug.Conn.t()
  def handle(conn) do
    started = System.monotonic_time(:millisecond)
    config = Application.fetch_env!(:soniox_openai_bridge, Config)

    try do
      Process.put(@context_key, %{model: config.stt_model, format: "unknown", bytes: 0})
      Process.put(@sent_key, false)

      case content_length(conn) do
        {:ok, length} when length > @max_upload_bytes ->
          {conn, _result} = consume_capped(conn)

          fail(
            conn,
            413,
            "transcription audio exceeds 25 MB limit",
            config.stt_model,
            "unknown",
            length,
            started
          )

        _other ->
          read_and_process(conn, config, started)
      end
    rescue
      exception ->
        handle_exception(conn, exception, config, started)
    after
      Process.delete(@context_key)
      Process.delete(@sent_key)
    end
  end

  defp handle_exception(conn, exception, config, started) do
    if Process.get(@sent_key) do
      conn
    else
      context =
        Process.get(@context_key) ||
          %{model: config.stt_model, format: "unknown", bytes: 0}

      message = "Soniox transcription failed: " <> inspect(exception.__struct__)

      log(
        :warning,
        "stt failed: " <> message,
        context.model,
        context.format,
        context.bytes,
        502,
        started
      )

      send_json_error(conn, 502, message)
    end
  end

  # Reads at most the cap so the HTTP layer does not have to drain a huge body later.
  defp consume_capped(conn) do
    case read_body_capped(conn, [], 0) do
      {:ok, _body, conn} -> {conn, :ok}
      {:error, reason, conn} -> {conn, reason}
    end
  end

  defp content_length(conn) do
    case get_req_header(conn, "content-length") do
      [value | _rest] ->
        case Integer.parse(String.trim(value)) do
          {length, ""} when length >= 0 -> {:ok, length}
          _other -> :unknown
        end

      _other ->
        :unknown
    end
  end

  defp read_and_process(conn, config, started) do
    case read_body_capped(conn, [], 0) do
      {:ok, body, conn} ->
        process(conn, body, config, started)

      {:error, :too_large, conn} ->
        fail(
          conn,
          413,
          "transcription audio exceeds 25 MB limit",
          config.stt_model,
          "unknown",
          0,
          started
        )

      {:error, :read_failed, conn} ->
        fail(
          conn,
          400,
          "could not read transcription request body",
          config.stt_model,
          "unknown",
          0,
          started
        )
    end
  end

  defp read_body_capped(conn, _chunks, size) when size >= @max_upload_bytes do
    {:error, :too_large, conn}
  end

  defp read_body_capped(conn, chunks, size) do
    remaining = @max_upload_bytes - size
    read_length = min(@read_chunk_bytes, remaining)

    case read_body(conn, length: remaining, read_length: read_length) do
      {:ok, chunk, conn} ->
        {:ok, chunks |> Enum.reverse([chunk]) |> IO.iodata_to_binary(), conn}

      {:more, chunk, conn} ->
        new_size = size + byte_size(chunk)

        if new_size >= @max_upload_bytes do
          {:error, :too_large, conn}
        else
          read_body_capped(conn, [chunk | chunks], new_size)
        end

      {:error, _reason} ->
        {:error, :read_failed, conn}
    end
  end

  defp process(conn, body, config, started) do
    content_type = conn |> get_req_header("content-type") |> List.first()

    case Multipart.parse(content_type, body) do
      {:error, _reason} ->
        fail(
          conn,
          400,
          "invalid multipart transcription request",
          config.stt_model,
          "unknown",
          0,
          started
        )

      {:ok, parts} ->
        model = model(parts, config)
        language = language(parts)

        case Enum.find(parts, &(&1.name == "file")) do
          %{body: audio} = file when is_binary(audio) and byte_size(audio) > 0 ->
            transcribe(conn, audio, model, language, audio_format(file), started)

          _other ->
            fail(
              conn,
              400,
              "transcription request contained no audio file",
              model,
              "unknown",
              0,
              started
            )
        end
    end
  end

  defp model(parts, config) do
    case field(parts, "model") do
      "" -> config.stt_model
      value -> value
    end
  end

  defp language(parts) do
    [field(parts, "language"), field(parts, "language_hints")]
    |> Enum.find(&(&1 != ""))
    |> case do
      nil -> nil
      value -> value
    end
  end

  defp field(parts, name) do
    case Enum.find(parts, &(&1.name == name)) do
      %{body: body} when is_binary(body) ->
        body |> String.replace_invalid() |> String.trim()

      _other ->
        ""
    end
  end

  defp audio_format(%{filename: filename, content_type: content_type}) do
    format_from_filename(filename) || format_from_content_type(content_type) || "auto"
  end

  defp format_from_filename(filename) when is_binary(filename) do
    filename
    |> Path.extname()
    |> String.trim_leading(".")
    |> String.downcase()
    |> safe_format()
  end

  defp format_from_filename(_filename), do: nil

  defp format_from_content_type(content_type) when is_binary(content_type) do
    content_type
    |> String.split(";", parts: 2)
    |> hd()
    |> String.trim()
    |> String.downcase()
    |> String.split("/", parts: 2)
    |> case do
      [_type, subtype] -> safe_format(subtype) || "auto"
      _other -> "auto"
    end
  end

  defp format_from_content_type(_content_type), do: nil

  defp safe_format(value) do
    if value =~ ~r/\A[a-z0-9][a-z0-9+._-]{0,15}\z/, do: value, else: nil
  end

  defp transcribe(conn, audio, model, language, format, started) do
    bytes = byte_size(audio)
    Process.put(@context_key, %{model: model, format: format, bytes: bytes})

    case Soniox.transcribe(audio, model, language) do
      {:ok, text} ->
        log(:info, "stt completed", model, format, bytes, 200, started)
        send_json(conn, 200, %{text: text})

      {:error, {status, message}} ->
        record_upstream_error(status)
        fail(conn, status, message, model, format, bytes, started)
    end
  end

  defp record_upstream_error(status) when status in [502, 504] do
    kind = if status == 504, do: "timeout", else: "error"
    Telemetry.upstream_error("soniox_stt", kind)
  end

  defp record_upstream_error(_status), do: :ok

  defp fail(conn, status, message, model, format, bytes, started) do
    log(:warning, "stt failed: " <> message, model, format, bytes, status, started)
    send_json_error(conn, status, message)
  end

  defp log(level, message, model, format, bytes, status, started) do
    metadata = [
      model: model,
      format: format,
      bytes: bytes,
      duration_ms: System.monotonic_time(:millisecond) - started,
      status: status
    ]

    case level do
      :info -> Logger.info(message, metadata)
      :warning -> Logger.warning(message, metadata)
    end
  end

  defp send_json(conn, status, payload) do
    conn =
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, JSON.encode!(payload))

    Process.put(@sent_key, true)
    conn
  end

  defp send_json_error(conn, status, message) do
    conn =
      if status == 413 do
        put_resp_header(conn, "connection", "close")
      else
        conn
      end

    send_json(conn, status, %{error: %{message: message, type: "bridge_error"}})
  end
end

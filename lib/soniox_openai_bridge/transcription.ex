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
  @format_pattern ~r/\A[a-z0-9][a-z0-9+._-]{0,15}\z/

  @too_large_message "transcription audio exceeds 25 MB limit"
  @read_failed_message "could not read transcription request body"
  @invalid_multipart_message "invalid multipart transcription request"
  @missing_audio_message "transcription request contained no audio file"

  @doc """
  Handles `POST /v1/audio/transcriptions`, decoding a multipart audio upload and
  returning the Soniox transcript as JSON.
  """
  @spec handle(Plug.Conn.t()) :: Plug.Conn.t()
  def handle(conn) do
    started = System.monotonic_time(:millisecond)
    config = Application.fetch_env!(:soniox_openai_bridge, Config)

    case content_length(conn) do
      {:ok, length} when length > @max_upload_bytes ->
        reject_too_large(drain_body(conn), config, length, started)

      _other ->
        read_and_process(conn, config, started)
    end
  end

  defp read_and_process(conn, config, started) do
    case read_body_capped(conn) do
      {:ok, body, conn} ->
        process_upload(conn, body, config, started)

      {:error, :too_large, conn} ->
        reject_too_large(drain_body(conn), config, 0, started)

      {:error, :read_failed, conn} ->
        fail(conn, 400, @read_failed_message, audio_meta(config.stt_model), started)
    end
  end

  # The adapter closes the socket on a 413 without consuming unread request data,
  # which sends a TCP RST and can hide the response from the client. Discard the
  # rest of the body in bounded chunks first so the 413 is delivered cleanly.
  defp drain_body(conn) do
    case read_body(conn, length: @read_chunk_bytes, read_length: @read_chunk_bytes) do
      {:ok, _chunk, conn} -> conn
      {:more, _chunk, conn} -> drain_body(conn)
      {:error, _reason} -> conn
    end
  end

  defp read_body_capped(conn), do: read_body_capped(conn, [], 0)

  defp read_body_capped(conn, chunks, size) do
    remaining = @max_upload_bytes - size
    read_length = min(@read_chunk_bytes, remaining)

    case read_body(conn, length: remaining, read_length: read_length) do
      {:ok, chunk, conn} ->
        {:ok, chunks |> Enum.reverse([chunk]) |> IO.iodata_to_binary(), conn}

      {:more, chunk, conn} when size + byte_size(chunk) >= @max_upload_bytes ->
        {:error, :too_large, conn}

      {:more, chunk, conn} ->
        read_body_capped(conn, [chunk | chunks], size + byte_size(chunk))

      {:error, _reason} ->
        {:error, :read_failed, conn}
    end
  end

  defp content_length(conn) do
    with [value | _rest] <- get_req_header(conn, "content-length"),
         {length, ""} when length >= 0 <- Integer.parse(String.trim(value)) do
      {:ok, length}
    else
      _other -> :unknown
    end
  end

  defp process_upload(conn, body, config, started) do
    content_type = conn |> get_req_header("content-type") |> List.first()

    case parse_upload(content_type, body, config) do
      {:ok, upload} ->
        transcribe(conn, upload, started)

      {:error, message, meta} ->
        fail(conn, 400, message, meta, started)
    end
  end

  defp parse_upload(content_type, body, config) do
    case Multipart.parse(content_type, body) do
      {:ok, parts} ->
        upload_from_parts(parts, config)

      {:error, _reason} ->
        {:error, @invalid_multipart_message, audio_meta(config.stt_model)}
    end
  end

  defp upload_from_parts(parts, config) do
    model = model(parts, config)

    case audio_part(parts) do
      {:ok, file} ->
        meta = audio_meta(model, audio_format(file), byte_size(file.body))
        {:ok, %{audio: file.body, language: language(parts), meta: meta}}

      :error ->
        {:error, @missing_audio_message, audio_meta(model)}
    end
  end

  defp audio_part(parts) do
    case Enum.find(parts, &(&1.name == "file")) do
      %{body: body} = part when is_binary(body) and byte_size(body) > 0 -> {:ok, part}
      _other -> :error
    end
  end

  defp model(parts, config) do
    case field(parts, "model") do
      "" -> config.stt_model
      value -> value
    end
  end

  defp language(parts) do
    Enum.find([field(parts, "language"), field(parts, "language_hints")], &(&1 != ""))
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
    [media_type | _params] = String.split(content_type, ";", parts: 2)

    case media_type |> String.trim() |> String.downcase() |> String.split("/", parts: 2) do
      [_type, subtype] -> safe_format(subtype) || "auto"
      _other -> "auto"
    end
  end

  defp format_from_content_type(_content_type), do: nil

  defp safe_format(value) do
    if value =~ @format_pattern, do: value, else: nil
  end

  defp transcribe(conn, %{audio: audio, language: language, meta: meta}, started) do
    case Soniox.transcribe(audio, meta.model, language) do
      {:ok, text} ->
        log(:info, "stt completed", meta, 200, started)
        send_json(conn, 200, %{text: text})

      {:error, {status, message}} ->
        record_upstream_error(status)
        fail(conn, status, message, meta, started)
    end
  end

  defp record_upstream_error(status) when status in [502, 504] do
    kind = if status == 504, do: "timeout", else: "error"
    Telemetry.upstream_error("soniox_stt", kind)
  end

  defp record_upstream_error(_status), do: :ok

  defp audio_meta(model, format \\ "unknown", bytes \\ 0) do
    %{model: model, format: format, bytes: bytes}
  end

  defp reject_too_large(conn, config, bytes, started) do
    meta = %{audio_meta(config.stt_model) | bytes: bytes}
    fail(conn, 413, @too_large_message, meta, started)
  end

  defp fail(conn, status, message, meta, started) do
    log(:warning, "stt failed: " <> message, meta, status, started)
    send_json_error(conn, status, message)
  end

  defp log(level, message, meta, status, started) do
    metadata = [
      endpoint: "/v1/audio/transcriptions",
      model: meta.model,
      format: meta.format,
      bytes: meta.bytes,
      duration_ms: System.monotonic_time(:millisecond) - started,
      status: status
    ]

    case level do
      :info -> Logger.info(message, metadata)
      :warning -> Logger.warning(message, metadata)
    end
  end

  defp send_json(conn, status, payload) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(payload))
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

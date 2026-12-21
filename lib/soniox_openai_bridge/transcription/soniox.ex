defmodule SonioxOpenaiBridge.Transcription.Soniox do
  @moduledoc "Transcribes audio clips with Soniox's realtime and async STT APIs."

  alias SonioxOpenaiBridge.Config

  @control_tokens ["<end>", "<fin>"]
  @default_stt_base_url "https://api.soniox.com"
  @audio_chunk 256 * 1024
  @timeout_ms 30_000
  @upload_timeout_ms 120_000
  @create_timeout_ms 60_000
  @poll_timeout_ms 30_000
  @transcript_timeout_ms 30_000
  @cleanup_timeout_ms 10_000
  @async_timeout_ms 120_000
  @poll_interval_ms 500

  @doc """
  Transcribes an audio clip, choosing the realtime WebSocket API for realtime
  models and the async file API for models whose name contains "async".
  """
  @spec transcribe(audio :: binary(), model :: String.t(), language :: String.t() | nil) ::
          {:ok, String.t()} | {:error, {pos_integer(), String.t()}}
  def transcribe(audio, model, language)
      when is_binary(audio) and is_binary(model) and (is_binary(language) or is_nil(language)) do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    base_url = stt_base_url(config)

    if String.contains?(model, "async") do
      transcribe_async(audio, model, language, config.api_key, base_url)
    else
      transcribe_realtime(audio, model, language, config.api_key, base_url)
    end
  end

  defp stt_base_url(config) do
    case Application.fetch_env!(:soniox_openai_bridge, :stt_base_url) do
      @default_stt_base_url -> region_stt_base_url(config.region)
      base_url -> base_url
    end
  end

  defp region_stt_base_url(:us), do: "https://api.soniox.com"
  defp region_stt_base_url(:eu), do: "https://api.eu.soniox.com"
  defp region_stt_base_url(:jp), do: "https://api.jp.soniox.com"

  defp transcribe_async(audio, model, language, api_key, base_url) do
    base_url = String.trim_trailing(base_url, "/")
    headers = [{"authorization", "Bearer " <> api_key}]

    case upload_file(base_url, headers, audio) do
      {:ok, file_id} ->
        case create_transcription(base_url, headers, model, language, file_id) do
          {:ok, transcription_id} ->
            try do
              poll_and_fetch(base_url, headers, transcription_id)
            after
              cleanup(base_url, headers, transcription_id, file_id)
            end

          {:error, _reason} = error ->
            cleanup(base_url, headers, nil, file_id)
            error
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp upload_file(base_url, headers, audio) do
    options = [
      method: :post,
      url: request_url(base_url, "/v1/files"),
      headers: headers,
      form_multipart: [
        file: {audio, filename: "clip", content_type: "application/octet-stream"}
      ],
      receive_timeout: @upload_timeout_ms
    ]

    case request(options, "file upload") do
      {:ok, %{"id" => id}} when is_binary(id) and id != "" ->
        {:ok, id}

      {:ok, _payload} ->
        {:error, {502, "Soniox file upload returned no id"}}

      {:error, _reason} = error ->
        error
    end
  end

  defp create_transcription(base_url, headers, model, language, file_id) do
    payload = %{"model" => model, "file_id" => file_id}

    payload =
      case language_hints(language) do
        [] -> payload
        hints -> Map.put(payload, "language_hints", hints)
      end

    options = [
      method: :post,
      url: request_url(base_url, "/v1/transcriptions"),
      headers: headers,
      json: payload,
      receive_timeout: @create_timeout_ms
    ]

    case request(options, "transcription create") do
      {:ok, %{"id" => id}} when is_binary(id) and id != "" ->
        {:ok, id}

      {:ok, _payload} ->
        {:error, {502, "Soniox transcription create returned no id"}}

      {:error, _reason} = error ->
        error
    end
  end

  defp poll_and_fetch(base_url, headers, transcription_id) do
    url = request_url(base_url, "/v1/transcriptions/" <> transcription_id)
    deadline = now() + @async_timeout_ms

    case poll_transcription(url, headers, deadline) do
      :ok -> fetch_transcript(url <> "/transcript", headers)
      {:error, _reason} = error -> error
    end
  end

  defp poll_transcription(url, headers, deadline) do
    options = [
      method: :get,
      url: url,
      headers: headers,
      receive_timeout: @poll_timeout_ms
    ]

    case request(options, "transcription poll") do
      {:ok, %{"status" => "completed"}} ->
        :ok

      {:ok, %{"status" => status} = payload} when status in ["error", "failed"] ->
        case error_detail(payload) do
          "" -> {:error, {502, "Soniox transcription failed"}}
          detail -> {:error, {502, "Soniox transcription failed: " <> detail}}
        end

      {:ok, _payload} ->
        if now() >= deadline do
          {:error, {504, "Soniox transcription timed out"}}
        else
          Process.sleep(@poll_interval_ms)
          poll_transcription(url, headers, deadline)
        end

      {:error, _reason} = error ->
        error
    end
  end

  defp fetch_transcript(url, headers) do
    options = [
      method: :get,
      url: url,
      headers: headers,
      receive_timeout: @transcript_timeout_ms
    ]

    case request(options, "transcript fetch") do
      {:ok, payload} -> {:ok, transcript_text(payload)}
      {:error, _reason} = error -> error
    end
  end

  defp transcript_text(%{"text" => text}) when is_binary(text) do
    text |> strip_control_markers() |> String.trim()
  end

  defp transcript_text(%{"tokens" => tokens}) when is_list(tokens) do
    tokens
    |> Enum.flat_map(fn
      %{"text" => text} when is_binary(text) ->
        if String.trim(text) in @control_tokens, do: [], else: [text]

      _other ->
        []
    end)
    |> Enum.join()
    |> String.trim()
  end

  defp transcript_text(_payload), do: ""

  defp strip_control_markers(text) do
    text = String.trim_trailing(text)

    case Enum.find(@control_tokens, &String.ends_with?(text, &1)) do
      nil -> text
      marker -> text |> String.replace_suffix(marker, "") |> strip_control_markers()
    end
  end

  defp cleanup(base_url, headers, transcription_id, file_id) do
    if transcription_id do
      delete(base_url, headers, "/v1/transcriptions/" <> transcription_id)
    end

    delete(base_url, headers, "/v1/files/" <> file_id)
    :ok
  end

  defp delete(base_url, headers, path) do
    Req.request(
      method: :delete,
      url: request_url(base_url, path),
      headers: headers,
      receive_timeout: @cleanup_timeout_ms,
      retry: false,
      finch: [name: SonioxOpenaiBridge.Finch]
    )

    :ok
  rescue
    Req.TransportError -> :ok
  end

  defp request(options, what) do
    options =
      Keyword.merge(
        [retry: false, finch: [name: SonioxOpenaiBridge.Finch]],
        options
      )

    case Req.request(options) do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 ->
        {:ok, decode_body(body)}

      {:ok, %Req.Response{status: status}} ->
        {:error, {502, "Soniox #{what} failed: HTTP #{status}"}}

      {:error, _reason} ->
        transport_error()
    end
  rescue
    Req.TransportError -> transport_error()
  end

  defp decode_body(body) when is_map(body), do: body

  defp decode_body(body) when is_binary(body) do
    case JSON.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> %{}
    end
  end

  defp decode_body(_body), do: %{}

  defp request_url(base_url, path), do: base_url <> path

  defp transcribe_realtime(audio, model, language, api_key, base_url) do
    {connect_scheme, ws_scheme, host, port} = realtime_endpoint(base_url)

    case Mint.HTTP.connect(connect_scheme, host, port,
           protocols: [:http1],
           transport_opts: [timeout: @timeout_ms]
         ) do
      {:ok, conn} ->
        try do
          upgrade_and_exchange(conn, ws_scheme, api_key, audio, model, language)
        after
          Mint.HTTP.close(conn)
        end

      {:error, _reason} ->
        {:error, {502, connection_error()}}
    end
  end

  defp realtime_endpoint(base_url) do
    uri = URI.parse(base_url)
    {connect_scheme, ws_scheme} = realtime_schemes(uri.scheme)
    host = realtime_host(uri.host)
    port = uri.port || default_port(connect_scheme)

    {connect_scheme, ws_scheme, host, port}
  end

  defp realtime_schemes("http"), do: {:http, :ws}
  defp realtime_schemes("https"), do: {:https, :wss}
  defp realtime_schemes("ws"), do: {:http, :ws}
  defp realtime_schemes("wss"), do: {:https, :wss}

  defp realtime_schemes(scheme) do
    raise ArgumentError, "unsupported Soniox STT base URL scheme: #{inspect(scheme)}"
  end

  defp realtime_host("api." <> _rest = host), do: String.replace_prefix(host, "api.", "stt-rt.")
  defp realtime_host(host), do: host

  defp default_port(:http), do: 80
  defp default_port(:https), do: 443

  defp upgrade_and_exchange(conn, ws_scheme, api_key, audio, model, language) do
    headers = [{"authorization", "Bearer " <> api_key}]

    case Mint.WebSocket.upgrade(ws_scheme, conn, "/transcribe-websocket", headers) do
      {:ok, conn, ref} ->
        deadline = now() + @timeout_ms
        transport = transport_tag(ws_scheme)
        socket = Mint.HTTP.get_socket(conn)

        state = %{
          conn: conn,
          ref: ref,
          transport: transport,
          socket: socket,
          deadline: deadline,
          status: nil,
          headers: nil
        }

        case await_upgrade(state) do
          {:ok, conn, websocket} ->
            {result, conn, websocket} =
              exchange(conn, ref, websocket, transport, socket, audio, model, language)

            close_frame(conn, ref, websocket)
            result

          {:error, _reason} = error ->
            error
        end

      {:error, _conn, _reason} ->
        {:error, {502, connection_error()}}
    end
  end

  defp await_upgrade(state) do
    case receive_transport(state.transport, state.socket, state.deadline) do
      :timeout ->
        {:error, {502, timeout_error()}}

      {:ok, message} ->
        handle_upgrade_message(state, message)
    end
  end

  defp handle_upgrade_message(state, message) do
    case Mint.WebSocket.stream(state.conn, message) do
      :unknown ->
        await_upgrade(state)

      {:ok, conn, responses} ->
        handle_upgrade_responses(responses, state, conn)

      {:error, _conn, _reason, _responses} ->
        {:error, {502, connection_error()}}
    end
  end

  defp handle_upgrade_responses(responses, state, conn) do
    case process_upgrade_responses(responses, conn, state.ref, state.status, state.headers) do
      {:continue, conn, status, headers} ->
        await_upgrade(%{state | conn: conn, status: status, headers: headers})

      {:ok, conn, websocket} ->
        {:ok, conn, websocket}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp process_upgrade_responses(responses, conn, ref, status, headers) do
    Enum.reduce_while(responses, {:continue, conn, status, headers}, fn
      {:status, ^ref, new_status}, {:continue, conn, _status, headers} ->
        {:cont, {:continue, conn, new_status, headers}}

      {:headers, ^ref, new_headers}, {:continue, conn, status, _headers} ->
        {:cont, {:continue, conn, status, new_headers}}

      {:done, ^ref}, {:continue, conn, status, headers} when status == 101 ->
        case Mint.WebSocket.new(conn, ref, status, headers) do
          {:ok, conn, websocket} -> {:halt, {:ok, conn, websocket}}
          {:error, _conn, _reason} -> {:halt, {:error, {502, connection_error()}}}
        end

      {:done, ^ref}, _acc ->
        {:halt, {:error, {502, connection_error()}}}

      {:error, ^ref, _reason}, _acc ->
        {:halt, {:error, {502, connection_error()}}}

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp exchange(conn, ref, websocket, transport, socket, audio, model, language) do
    with {:ok, conn, websocket} <-
           send_frame(conn, ref, websocket, {:text, JSON.encode!(start_payload(model, language))}),
         {:ok, conn, websocket} <- send_audio(conn, ref, websocket, audio),
         {:ok, conn, websocket} <- send_frame(conn, ref, websocket, {:text, ""}) do
      deadline = now() + @timeout_ms

      state = %{
        conn: conn,
        ref: ref,
        websocket: websocket,
        transport: transport,
        socket: socket,
        deadline: deadline,
        finals: []
      }

      read_loop(state)
    else
      {:error, result, conn, websocket} -> {result, conn, websocket}
    end
  end

  defp start_payload(model, language) do
    payload = %{
      "model" => model,
      "audio_format" => "auto",
      "client_reference_id" => "open-webui"
    }

    case language_hints(language) do
      [] -> payload
      hints -> Map.put(payload, "language_hints", hints)
    end
  end

  defp language_hints(language) when is_binary(language) do
    hint =
      language
      |> String.split("-", parts: 2)
      |> hd()
      |> String.trim()
      |> String.downcase()

    if hint in ["", "auto"], do: [], else: [hint]
  end

  defp language_hints(_language), do: []

  defp send_frame(conn, ref, websocket, frame) do
    case Mint.WebSocket.encode(websocket, frame) do
      {:ok, websocket, data} ->
        case Mint.WebSocket.stream_request_body(conn, ref, data) do
          {:ok, conn} -> {:ok, conn, websocket}
          {:error, conn, _reason} -> {:error, transport_error(), conn, websocket}
        end

      {:error, websocket, _reason} ->
        {:error, transport_error(), conn, websocket}
    end
  end

  defp send_audio(conn, _ref, websocket, <<>>), do: {:ok, conn, websocket}

  defp send_audio(conn, ref, websocket, audio) when byte_size(audio) <= @audio_chunk do
    send_frame(conn, ref, websocket, {:binary, audio})
  end

  defp send_audio(conn, ref, websocket, <<chunk::binary-size(@audio_chunk), rest::binary>>) do
    case send_frame(conn, ref, websocket, {:binary, chunk}) do
      {:ok, conn, websocket} -> send_audio(conn, ref, websocket, rest)
      error -> error
    end
  end

  defp read_loop(state) do
    case receive_transport(state.transport, state.socket, state.deadline) do
      :timeout ->
        {{:error, {502, timeout_error()}}, state.conn, state.websocket}

      {:ok, message} ->
        handle_read_message(state, message)
    end
  end

  defp handle_read_message(state, message) do
    case Mint.WebSocket.stream(state.conn, message) do
      :unknown ->
        read_loop(state)

      {:ok, conn, responses} ->
        handle_read_responses(state, conn, responses)

      {:error, conn, reason, responses} ->
        handle_read_stream_error(%{state | conn: conn}, reason, responses)
    end
  end

  defp handle_read_responses(state, conn, responses) do
    case process_responses(conn, state.ref, state.websocket, state.finals, responses) do
      {:continue, conn, websocket, finals} ->
        read_loop(%{state | conn: conn, websocket: websocket, finals: finals})

      {:result, result, conn, websocket} ->
        {result, conn, websocket}
    end
  end

  defp handle_read_stream_error(state, reason, responses) do
    case process_responses(state.conn, state.ref, state.websocket, state.finals, responses) do
      {:result, result, conn, websocket} ->
        {result, conn, websocket}

      {:continue, conn, websocket, _finals} ->
        stream_closed_result(%{state | conn: conn, websocket: websocket}, reason)
    end
  end

  defp stream_closed_result(state, %Mint.TransportError{reason: :closed}) do
    {{:error, {502, closed_error()}}, state.conn, state.websocket}
  end

  defp stream_closed_result(state, _reason) do
    {transport_error(), state.conn, state.websocket}
  end

  defp process_responses(conn, ref, websocket, finals, responses) do
    Enum.reduce_while(responses, {:continue, conn, websocket, finals}, fn
      {:data, ^ref, data}, {:continue, conn, websocket, finals} ->
        reduce_data(conn, ref, websocket, finals, data)

      {:done, ^ref}, {:continue, conn, websocket, _finals} ->
        {:halt, {:result, {:error, {502, closed_error()}}, conn, websocket}}

      {:error, ^ref, _reason}, {:continue, conn, websocket, _finals} ->
        {:halt, {:result, transport_error(), conn, websocket}}

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp reduce_data(conn, ref, websocket, finals, data) do
    case Mint.WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} ->
        case process_frames(conn, ref, websocket, finals, frames) do
          {:continue, conn, websocket, finals} ->
            {:cont, {:continue, conn, websocket, finals}}

          {:result, result, conn, websocket} ->
            {:halt, {:result, result, conn, websocket}}
        end

      {:error, websocket, _reason} ->
        {:halt, {:result, transport_error(), conn, websocket}}
    end
  end

  defp process_frames(conn, ref, websocket, finals, frames) do
    Enum.reduce_while(frames, {:continue, conn, websocket, finals}, fn frame, acc ->
      {:continue, conn, websocket, finals} = acc

      case process_frame(conn, ref, websocket, finals, frame) do
        {:continue, conn, websocket, finals} ->
          {:cont, {:continue, conn, websocket, finals}}

        {:result, result, conn, websocket} ->
          {:halt, {:result, result, conn, websocket}}
      end
    end)
  end

  defp process_frame(conn, _ref, websocket, finals, {:text, text}) do
    case JSON.decode(text) do
      {:ok, payload} when is_map(payload) ->
        cond do
          truthy?(payload["error_code"]) ->
            detail = error_detail(payload)
            {:result, {:error, {502, "Soniox STT error: " <> detail}}, conn, websocket}

          truthy?(payload["finished"]) ->
            finals = collect_tokens(payload["tokens"], finals)
            transcript = finals |> Enum.reverse() |> Enum.join() |> String.trim()
            {:result, {:ok, transcript}, conn, websocket}

          true ->
            finals = collect_tokens(payload["tokens"], finals)
            {:continue, conn, websocket, finals}
        end

      _other ->
        {:result, transport_error(), conn, websocket}
    end
  end

  defp process_frame(conn, ref, websocket, finals, {:ping, payload}) do
    case send_frame(conn, ref, websocket, {:pong, payload}) do
      {:ok, conn, websocket} -> {:continue, conn, websocket, finals}
      {:error, result, conn, websocket} -> {:result, result, conn, websocket}
    end
  end

  defp process_frame(conn, _ref, websocket, _finals, {:close, _code, _reason}) do
    {:result, {:error, {502, closed_error()}}, conn, websocket}
  end

  defp process_frame(conn, _ref, websocket, finals, _frame) do
    {:continue, conn, websocket, finals}
  end

  defp error_detail(payload) do
    cond do
      truthy?(payload["error_message"]) -> to_string(payload["error_message"])
      truthy?(payload["error_type"]) -> to_string(payload["error_type"])
      true -> ""
    end
  end

  defp truthy?(value), do: value not in [nil, false, "", 0]

  defp collect_tokens(tokens, finals) when is_list(tokens) do
    Enum.reduce(tokens, finals, fn
      %{} = token, acc ->
        text = token["text"]

        if final_token?(token, text) do
          [text | acc]
        else
          acc
        end

      _other, acc ->
        acc
    end)
  end

  defp collect_tokens(_tokens, finals), do: finals

  defp final_token?(token, text) do
    is_binary(text) and text != "" and truthy?(token["is_final"]) and
      String.trim(text) not in @control_tokens
  end

  defp close_frame(conn, ref, websocket) do
    case Mint.WebSocket.encode(websocket, :close) do
      {:ok, _websocket, data} -> Mint.WebSocket.stream_request_body(conn, ref, data)
      {:error, _websocket, _reason} -> :ok
    end
  end

  defp receive_transport(:tcp, socket, deadline) do
    timeout = remaining(deadline)

    receive do
      {:tcp, ^socket, _} = message -> {:ok, message}
      {:tcp_closed, ^socket} = message -> {:ok, message}
      {:tcp_error, ^socket, _} = message -> {:ok, message}
    after
      timeout -> :timeout
    end
  end

  defp receive_transport(:ssl, socket, deadline) do
    timeout = remaining(deadline)

    receive do
      {:ssl, ^socket, _} = message -> {:ok, message}
      {:ssl_closed, ^socket} = message -> {:ok, message}
      {:ssl_error, ^socket, _} = message -> {:ok, message}
    after
      timeout -> :timeout
    end
  end

  defp transport_tag(:ws), do: :tcp
  defp transport_tag(:wss), do: :ssl

  defp remaining(deadline), do: max(deadline - now(), 0)
  defp now, do: System.monotonic_time(:millisecond)

  defp connection_error, do: "Soniox transcription connection failed"
  defp transport_error, do: {:error, {502, "Soniox transcription transport failed"}}
  defp closed_error, do: "Soniox closed the transcription stream before finishing"
  defp timeout_error, do: "Soniox transcription timed out"
end

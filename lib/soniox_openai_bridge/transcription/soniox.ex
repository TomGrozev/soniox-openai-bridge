defmodule SonioxOpenaiBridge.Transcription.Soniox do
  @moduledoc "Transcribes audio clips with Soniox's realtime and async STT APIs."

  alias SonioxOpenaiBridge.Config

  @control_tokens ["<end>", "<fin>"]
  @audio_chunk 256 * 1024
  @timeout_ms 30_000
  @upload_timeout_ms 120_000
  @create_timeout_ms 60_000
  @poll_timeout_ms 30_000
  @transcript_timeout_ms 30_000
  @cleanup_timeout_ms 10_000
  @async_timeout_ms 120_000
  @poll_interval_ms 500

  defmodule Endpoint do
    @moduledoc false
    defstruct [:base_url, :headers]
  end

  defmodule Clip do
    @moduledoc false
    defstruct [:audio, :model, :language]
  end

  defmodule State do
    @moduledoc false
    defstruct [
      :conn,
      :ref,
      :transport,
      :socket,
      :deadline,
      websocket: nil,
      status: nil,
      headers: nil,
      finals: []
    ]
  end

  @doc """
  Transcribes an audio clip, choosing the realtime WebSocket API for realtime
  models and the async file API for models whose name contains "async".
  """
  @spec transcribe(audio :: binary(), model :: String.t(), language :: String.t() | nil) ::
          {:ok, String.t()} | {:error, {pos_integer(), String.t()}}
  def transcribe(audio, model, language)
      when is_binary(audio) and is_binary(model) and (is_binary(language) or is_nil(language)) do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    base_url = Application.fetch_env!(:soniox_openai_bridge, :stt_base_url)

    endpoint = %Endpoint{
      base_url: String.trim_trailing(base_url, "/"),
      headers: [{"authorization", "Bearer " <> config.api_key}]
    }

    clip = %Clip{audio: audio, model: model, language: language}

    if String.contains?(model, "async") do
      transcribe_async(clip, endpoint)
    else
      transcribe_realtime(clip, endpoint)
    end
  end

  defp transcribe_async(%Clip{audio: audio} = clip, endpoint) do
    with {:ok, file_id} <- upload_file(endpoint, audio) do
      transcribe_uploaded_file(clip, endpoint, file_id)
    end
  end

  defp transcribe_uploaded_file(%Clip{} = clip, endpoint, file_id) do
    case create_transcription(endpoint, clip, file_id) do
      {:ok, transcription_id} ->
        try do
          poll_and_fetch(endpoint, transcription_id)
        after
          cleanup(endpoint, transcription_id, file_id)
        end

      {:error, _reason} = error ->
        cleanup(endpoint, nil, file_id)
        error
    end
  end

  defp upload_file(endpoint, audio) do
    options = [
      method: :post,
      url: endpoint.base_url <> "/v1/files",
      headers: endpoint.headers,
      form_multipart: [
        file: {audio, filename: "clip", content_type: "application/octet-stream"}
      ],
      receive_timeout: @upload_timeout_ms
    ]

    request_id(options, "file upload", "Soniox file upload returned no id")
  end

  defp create_transcription(endpoint, %Clip{model: model, language: language}, file_id) do
    payload =
      %{"model" => model, "file_id" => file_id}
      |> put_language_hints(language)

    options = [
      method: :post,
      url: endpoint.base_url <> "/v1/transcriptions",
      headers: endpoint.headers,
      json: payload,
      receive_timeout: @create_timeout_ms
    ]

    request_id(options, "transcription create", "Soniox transcription create returned no id")
  end

  defp request_id(options, what, missing_id_message) do
    case request(options, what) do
      {:ok, %{"id" => id}} when is_binary(id) and id != "" ->
        {:ok, id}

      {:ok, _payload} ->
        {:error, {502, missing_id_message}}

      {:error, _reason} = error ->
        error
    end
  end

  defp poll_and_fetch(endpoint, transcription_id) do
    url = endpoint.base_url <> "/v1/transcriptions/" <> transcription_id
    deadline = now() + @async_timeout_ms

    case poll_transcription(endpoint, url, deadline) do
      :ok -> fetch_transcript(endpoint, url <> "/transcript")
      {:error, _reason} = error -> error
    end
  end

  defp poll_transcription(endpoint, url, deadline) do
    options = [
      method: :get,
      url: url,
      headers: endpoint.headers,
      receive_timeout: @poll_timeout_ms
    ]

    case request(options, "transcription poll") do
      {:ok, %{"status" => "completed"}} ->
        :ok

      {:ok, %{"status" => status} = payload} when status in ["error", "failed"] ->
        transcription_failure(payload)

      {:ok, _payload} ->
        poll_again(endpoint, url, deadline)

      {:error, _reason} = error ->
        error
    end
  end

  defp transcription_failure(payload) do
    case error_detail(payload) do
      "" -> {:error, {502, "Soniox transcription failed"}}
      detail -> {:error, {502, "Soniox transcription failed: " <> detail}}
    end
  end

  defp poll_again(endpoint, url, deadline) do
    if now() >= deadline do
      {:error, {504, "Soniox transcription timed out"}}
    else
      Process.sleep(@poll_interval_ms)
      poll_transcription(endpoint, url, deadline)
    end
  end

  defp fetch_transcript(endpoint, url) do
    options = [
      method: :get,
      url: url,
      headers: endpoint.headers,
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
    |> Enum.map(&token_text/1)
    |> Enum.reject(&is_nil/1)
    |> join_text()
  end

  defp transcript_text(_payload), do: ""

  defp token_text(%{"text" => text}) when is_binary(text) do
    if text != "" and String.trim(text) not in @control_tokens, do: text
  end

  defp token_text(_token), do: nil

  defp join_text(parts), do: parts |> Enum.join() |> String.trim()

  defp strip_control_markers(text) do
    text = String.trim_trailing(text)

    case Enum.find(@control_tokens, &String.ends_with?(text, &1)) do
      nil -> text
      marker -> text |> String.replace_suffix(marker, "") |> strip_control_markers()
    end
  end

  defp cleanup(endpoint, transcription_id, file_id) do
    if transcription_id do
      delete(endpoint, "/v1/transcriptions/" <> transcription_id)
    end

    delete(endpoint, "/v1/files/" <> file_id)
    :ok
  end

  defp delete(endpoint, path) do
    Req.request(
      method: :delete,
      url: endpoint.base_url <> path,
      headers: endpoint.headers,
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

  defp transcribe_realtime(%Clip{} = clip, endpoint) do
    {connect_scheme, ws_scheme, host, port} = realtime_endpoint(endpoint.base_url)
    connect_options = [protocols: [:http1], transport_opts: [timeout: @timeout_ms]]

    case Mint.HTTP.connect(connect_scheme, host, port, connect_options) do
      {:ok, conn} ->
        try do
          transcribe_over_websocket(conn, ws_scheme, endpoint, clip)
        after
          Mint.HTTP.close(conn)
        end

      {:error, _reason} ->
        {:error, {502, connection_error()}}
    end
  end

  defp transcribe_over_websocket(conn, ws_scheme, endpoint, clip) do
    case upgrade_websocket(conn, ws_scheme, endpoint.headers) do
      {:ok, state} ->
        {result, state} = exchange(state, clip)
        close_frame(state)
        result

      {:error, _reason} = error ->
        error
    end
  end

  defp upgrade_websocket(conn, ws_scheme, headers) do
    case Mint.WebSocket.upgrade(ws_scheme, conn, "/transcribe-websocket", headers) do
      {:ok, conn, ref} ->
        state = %State{
          conn: conn,
          ref: ref,
          transport: transport_tag(ws_scheme),
          socket: Mint.HTTP.get_socket(conn),
          deadline: now() + @timeout_ms
        }

        await_upgrade(state)

      {:error, _conn, _reason} ->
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

  defp await_upgrade(state) do
    case next_message(state) do
      :unknown ->
        await_upgrade(state)

      :timeout ->
        {:error, {502, timeout_error()}}

      {:error, _conn, _reason, _responses} ->
        {:error, {502, connection_error()}}

      {:ok, conn, responses} ->
        case upgrade_responses(responses, %{state | conn: conn}) do
          {:continue, state} -> await_upgrade(state)
          result -> result
        end
    end
  end

  defp upgrade_responses(responses, %State{ref: ref} = state) do
    Enum.reduce_while(responses, {:continue, state}, fn
      {:status, ^ref, status}, {:continue, state} ->
        {:cont, {:continue, %{state | status: status}}}

      {:headers, ^ref, headers}, {:continue, state} ->
        {:cont, {:continue, %{state | headers: headers}}}

      {:done, ^ref}, {:continue, state} ->
        {:halt, complete_upgrade(state, ref)}

      {:error, ^ref, _reason}, _acc ->
        {:halt, {:error, {502, connection_error()}}}

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp complete_upgrade(%State{status: 101} = state, ref) do
    case Mint.WebSocket.new(state.conn, ref, 101, state.headers) do
      {:ok, conn, websocket} -> {:ok, %{state | conn: conn, websocket: websocket}}
      {:error, _conn, _reason} -> {:error, {502, connection_error()}}
    end
  end

  defp complete_upgrade(_state, _ref), do: {:error, {502, connection_error()}}

  defp exchange(state, %Clip{audio: audio, model: model, language: language}) do
    start_frame = {:text, JSON.encode!(start_payload(model, language))}

    with {:ok, state} <- send_frame(state, start_frame),
         {:ok, state} <- send_audio(state, audio),
         {:ok, state} <- send_frame(state, {:text, ""}) do
      read_loop(%{state | deadline: now() + @timeout_ms, finals: []})
    else
      {:error, result, state} -> {result, state}
    end
  end

  defp start_payload(model, language) do
    %{
      "model" => model,
      "audio_format" => "auto",
      "client_reference_id" => "open-webui"
    }
    |> put_language_hints(language)
  end

  defp put_language_hints(payload, language) do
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

  defp send_frame(state, frame) do
    case Mint.WebSocket.encode(state.websocket, frame) do
      {:ok, websocket, data} ->
        send_encoded_frame(%{state | websocket: websocket}, data)

      {:error, websocket, _reason} ->
        {:error, transport_error(), %{state | websocket: websocket}}
    end
  end

  defp send_encoded_frame(state, data) do
    case Mint.WebSocket.stream_request_body(state.conn, state.ref, data) do
      {:ok, conn} -> {:ok, %{state | conn: conn}}
      {:error, conn, _reason} -> {:error, transport_error(), %{state | conn: conn}}
    end
  end

  defp send_audio(state, <<>>), do: {:ok, state}

  defp send_audio(state, audio) when byte_size(audio) <= @audio_chunk do
    send_frame(state, {:binary, audio})
  end

  defp send_audio(state, <<chunk::binary-size(@audio_chunk), rest::binary>>) do
    with {:ok, state} <- send_frame(state, {:binary, chunk}) do
      send_audio(state, rest)
    end
  end

  defp read_loop(state) do
    case next_message(state) do
      :unknown ->
        read_loop(state)

      :timeout ->
        {{:error, {502, timeout_error()}}, state}

      {:error, conn, reason, responses} ->
        handle_read_error(%{state | conn: conn}, reason, responses)

      {:ok, conn, responses} ->
        handle_read_responses(%{state | conn: conn}, responses)
    end
  end

  defp next_message(state) do
    case receive_transport(state.transport, state.socket, state.deadline) do
      :timeout -> :timeout
      {:ok, message} -> stream_transport(state.conn, message)
    end
  end

  defp stream_transport(conn, message) do
    case Mint.WebSocket.stream(conn, message) do
      :unknown -> :unknown
      {:ok, conn, responses} -> {:ok, conn, responses}
      {:error, conn, reason, responses} -> {:error, conn, reason, responses}
    end
  end

  defp handle_read_responses(state, responses) do
    case process_responses(responses, state) do
      {:continue, state} -> read_loop(state)
      {:result, result, state} -> {result, state}
    end
  end

  defp handle_read_error(state, reason, responses) do
    case process_responses(responses, state) do
      {:result, result, state} ->
        {result, state}

      {:continue, state} ->
        {closed_or_transport_error(reason), state}
    end
  end

  defp closed_or_transport_error(%Mint.TransportError{reason: :closed}) do
    {:error, {502, closed_error()}}
  end

  defp closed_or_transport_error(_reason), do: transport_error()

  defp process_responses(responses, %State{ref: ref} = state) do
    Enum.reduce_while(responses, {:continue, state}, fn
      {:data, ^ref, data}, {:continue, state} ->
        decode_data(data, state)

      {:done, ^ref}, {:continue, state} ->
        {:halt, {:result, {:error, {502, closed_error()}}, state}}

      {:error, ^ref, _reason}, {:continue, state} ->
        {:halt, {:result, transport_error(), state}}

      _other, acc ->
        {:cont, acc}
    end)
  end

  defp decode_data(data, state) do
    case Mint.WebSocket.decode(state.websocket, data) do
      {:ok, websocket, frames} ->
        process_frames(frames, %{state | websocket: websocket})

      {:error, websocket, _reason} ->
        {:halt, {:result, transport_error(), %{state | websocket: websocket}}}
    end
  end

  defp process_frames([], state), do: {:cont, {:continue, state}}

  defp process_frames([frame | frames], state) do
    case process_frame(frame, state) do
      {:continue, state} -> process_frames(frames, state)
      result -> {:halt, result}
    end
  end

  defp process_frame({:text, text}, state) do
    case JSON.decode(text) do
      {:ok, %{} = payload} -> handle_payload(payload, state)
      _other -> {:result, transport_error(), state}
    end
  end

  defp process_frame({:ping, payload}, state) do
    case send_frame(state, {:pong, payload}) do
      {:ok, state} -> {:continue, state}
      {:error, result, state} -> {:result, result, state}
    end
  end

  defp process_frame({:close, _code, _reason}, state) do
    {:result, {:error, {502, closed_error()}}, state}
  end

  defp process_frame(_frame, state), do: {:continue, state}

  defp handle_payload(payload, state) do
    cond do
      truthy?(payload["error_code"]) ->
        detail = error_detail(payload)
        {:result, {:error, {502, "Soniox STT error: " <> detail}}, state}

      truthy?(payload["finished"]) ->
        finished_result(payload, state)

      true ->
        finals = collect_tokens(payload["tokens"], state.finals)
        {:continue, %{state | finals: finals}}
    end
  end

  defp finished_result(payload, state) do
    transcript =
      payload["tokens"]
      |> collect_tokens(state.finals)
      |> Enum.reverse()
      |> join_text()

    {:result, {:ok, transcript}, state}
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
        case final_token_text(token) do
          nil -> acc
          text -> [text | acc]
        end

      _other, acc ->
        acc
    end)
  end

  defp collect_tokens(_tokens, finals), do: finals

  defp final_token_text(%{} = token) do
    if truthy?(token["is_final"]), do: token_text(token)
  end

  defp close_frame(state) do
    case Mint.WebSocket.encode(state.websocket, :close) do
      {:ok, _websocket, data} ->
        Mint.WebSocket.stream_request_body(state.conn, state.ref, data)

      {:error, _websocket, _reason} ->
        :ok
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

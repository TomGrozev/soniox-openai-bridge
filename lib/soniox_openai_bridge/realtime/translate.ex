defmodule SonioxOpenaiBridge.Realtime.Translate do
  @moduledoc """
  Pure mapping between OpenAI Realtime events and Omnio Interaction messages.

  The functions take protocol messages and the values the handler owns: generated IDs,
  timers and socket state stay in `SonioxOpenaiBridge.Realtime.Handler`. Each function
  returns the messages to send or an error event for the client.
  """

  @type event :: map()
  @type error_event :: event()
  @type omnio_frame :: map() | binary()

  @omnio_voices ["Emma", "Maya"]
  @max_instructions_and_tools 32_000
  @max_state_content_bytes 4_000
  @max_chat_context_names 32
  @owui_default_model_prefixes ["gpt-realtime", "gpt-4o-realtime", "gpt-4o-mini-realtime"]

  @doc """
  Builds the `session.created` event sent when the client socket opens.
  """
  @spec session_created(keyword()) :: event()
  def session_created(opts \\ []) do
    session = %{
      "type" => "realtime",
      "output_modalities" => ["audio"],
      "audio" => %{
        "input" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}},
        "output" => %{"format" => %{"type" => "audio/pcm", "rate" => 24_000}}
      }
    }

    session =
      case Keyword.get(opts, :model) do
        nil -> session
        model -> Map.put(session, "model", model)
      end

    %{"type" => "session.created", "session" => session}
  end

  @doc """
  Builds an empty response for a client `response.create` that Omnio does not act on.

  Open WebUI blocks further client commands until it sees `response.created` or
  `response.done` for the response it requested.
  """
  @spec response_ack(String.t()) :: [event()]
  def response_ack(resp_id) do
    [
      %{"type" => "response.created", "response" => base_response(resp_id)},
      %{
        "type" => "response.done",
        "response" => %{"id" => resp_id, "status" => "completed", "output" => []}
      }
    ]
  end

  @doc """
  Builds `session.updated` event that echoes the first `session.update` session.
  """
  @spec session_updated(map()) :: event()
  def session_updated(session) do
    %{"type" => "session.updated", "session" => session}
  end

  @doc """
  Checks a `session.update` event for a map session with a supported PCM16 audio format.
  """
  @spec validate_session_update(event()) :: :ok | {:error, error_event()}
  def validate_session_update(event) do
    case map_get(event, "session") do
      session when is_map(session) ->
        validate_session_format(session)

      _other ->
        {:error, error_event("invalid_session_update", "session must be an object")}
    end
  end

  @doc """
  Returns a `session.update` event using 24 kHz PCM16 audio formats.

  A rejected `session.update` is kept for a later deferred `create` and the
  `session.updated` echo; normalizing it keeps those on PCM16 instead of the
  rejected format.
  """
  @spec pcm16_session_update(event()) :: event()
  def pcm16_session_update(event) do
    session = map_or_empty(map_get(event, "session"))
    audio = map_or_empty(map_get(session, "audio"))
    format = %{"type" => "audio/pcm", "rate" => 24_000}

    audio =
      audio
      |> Map.put("input", Map.put(map_or_empty(audio["input"]), "format", format))
      |> Map.put("output", Map.put(map_or_empty(audio["output"]), "format", format))

    Map.put(event, "session", Map.put(session, "audio", audio))
  end

  @doc """
  Builds Omnio's `create` message from the first `session.update`.

  Instructions pass through unchanged. A `generate_chat_completion` function tool gets
  `timeout_seconds` from `:tool_timeout_s` (default 600); other tools pass through
  unchanged. The model from `:model` defaults to `omnio-v1`; Open WebUI's default
  OpenAI realtime model names also map to `omnio-v1`, while other models pass through.
  Opening is `user`, audio is 24 kHz `pcm_s16le` both ways, and the duration cap is
  applied. An unknown voice uses `:default_voice`. Instructions plus tools over
  32,000 characters give an error event.
  """
  @spec build_create(event(), keyword()) :: {:ok, map()} | {:error, error_event()}
  def build_create(session_update, opts \\ []) do
    session = map_get(session_update, "session") || %{}
    instructions = session_instructions(session)
    tools = session_tools(session)

    if too_large?(instructions, tools) do
      {:error, error_event("session_too_large", "instructions and tools exceed 32000 characters")}
    else
      {:ok, create_payload(instructions, tools, session_voice(session, opts), opts)}
    end
  end

  @doc """
  Decodes a client `input_audio_buffer.append` event into binary audio frames.

  Each frame has an even number of bytes and is under 65,536 bytes.
  """
  @spec append_audio(event()) :: {:ok, [binary()]} | {:error, error_event()}
  def append_audio(event) do
    case map_get(event, "audio") do
      nil -> {:ok, []}
      "" -> {:ok, []}
      audio when is_binary(audio) -> decode_audio(audio)
      _other -> {:error, error_event("invalid_audio", "audio must be a base64 string")}
    end
  end

  @doc """
  Maps `conversation.item.truncate` to Omnio's final `position` message.

  `audio_end_ms` becomes the final **Played position** in seconds.
  """
  @spec truncate(event(), non_neg_integer()) :: {:ok, map()} | {:error, error_event()}
  def truncate(event, output_index) do
    case map_get(event, "audio_end_ms") do
      ms when is_number(ms) and ms >= 0 ->
        {:ok, played_position(output_index, ms / 1000, true)}

      nil ->
        truncate_error("audio_end_ms is required")

      ms when is_number(ms) ->
        truncate_error("audio_end_ms must be non-negative")

      _other ->
        truncate_error("audio_end_ms must be a number")
    end
  end

  @doc """
  Maps `response.cancel` to Omnio's `stop_agent_output` message.
  """
  @spec cancel_response() :: map()
  def cancel_response do
    %{"type" => "stop_agent_output"}
  end

  @doc """
  Maps a client `function_call_output` item to Omnio's `tool_result` message.

  `generate_chat_completion` completed, failed, deferred and cancelled outputs map
  to result or error text. `play_animation` outputs and statuses outside that
  contract forward the raw output as the result. Answers over 65,536 bytes are cut
  at a UTF-8 boundary with a note.
  """
  @spec function_call_output(event(), String.t() | nil) :: {:ok, map()} | {:error, error_event()}
  def function_call_output(event, tool_name \\ nil)

  def function_call_output(%{"item" => item}, tool_name) when is_map(item) do
    function_call_output(item, tool_name)
  end

  def function_call_output(%{"call_id" => call_id, "output" => output}, tool_name)
      when is_binary(call_id) and is_binary(output) do
    with {:ok, decoded} <- decode_tool_output(output),
         {:ok, tool_result} <- map_tool_result(tool_name, decoded, call_id, output) do
      {:ok, tool_result}
    else
      _other -> invalid_tool_output("tool output is malformed")
    end
  end

  def function_call_output(_event, _tool_name) do
    invalid_tool_output("tool output is malformed")
  end

  @doc """
  Maps Omnio's `user_hearing` message to client voice-activity events.

  `:item_id` is the user item ID allocated by the handler.
  """
  @spec user_hearing(event(), keyword()) :: [event()]
  def user_hearing(message, opts \\ []) do
    item_id = Keyword.fetch!(opts, :item_id)
    started? = Keyword.get(opts, :started?, false)
    hearing_events(hearing_text(message), item_id, started?)
  end

  @doc """
  Maps Omnio's `user_input` message to the committed and transcription events.
  """
  @spec user_input(event(), String.t(), boolean()) :: [event()]
  def user_input(message, item_id, started? \\ false) do
    speech_stopped_events(started?, item_id) ++
      [
        %{
          "type" => "input_audio_buffer.committed",
          "item_id" => item_id,
          "previous_item_id" => nil
        },
        %{
          "type" => "conversation.item.input_audio_transcription.completed",
          "item_id" => item_id,
          "content_index" => 0,
          "transcript" => text_value(message, "text")
        }
      ]
  end

  @doc """
  Extracts the text from an Open WebUI chat snapshot system message item.
  """
  @spec chat_context_text(map()) :: {:ok, String.t()} | :error
  def chat_context_text(%{"role" => "system", "content" => content}) do
    text = item_content_text(content)

    if String.trim(text) == "", do: :error, else: {:ok, text}
  end

  def chat_context_text(_item), do: :error

  @doc """
  Maps a chat snapshot to Omnio `state` updates.

  Text is split into at most 32 entries of at most 4,000 UTF-8 bytes each, named
  `chat_context_1` and up. Only chunks that changed from `previous_chunks` are sent,
  and entries that no longer exist are cleared with `nil`. Returns the updates and
  the new chunk list.
  """
  @spec chat_context_state_updates(String.t(), [String.t()]) :: {[map()], [String.t()]}
  def chat_context_state_updates(text, previous_chunks \\ [])
      when is_binary(text) and is_list(previous_chunks) do
    chunks =
      text
      |> utf8_chunks(@max_state_content_bytes)
      |> Enum.take(@max_chat_context_names)

    updates =
      chunks
      |> Enum.with_index(1)
      |> Enum.flat_map(fn {chunk, index} ->
        if Enum.at(previous_chunks, index - 1) == chunk do
          []
        else
          [chat_context_state(index, chunk)]
        end
      end)

    clears = chat_context_clears(length(chunks), length(previous_chunks))
    {updates ++ clears, chunks}
  end

  @doc """
  Maps Omnio's `agent_output_start` message to response and assistant item events.
  """
  @spec output_started(event(), String.t(), String.t(), map()) :: [event()]
  def output_started(_message, resp_id, item_id, metadata \\ %{}) do
    [
      %{
        "type" => "response.created",
        "response" => response_started(resp_id, metadata)
      },
      %{
        "type" => "response.output_item.added",
        "response_id" => resp_id,
        "output_index" => 0,
        "item" => %{
          "id" => item_id,
          "object" => "realtime.item",
          "type" => "message",
          "status" => "in_progress",
          "role" => "assistant",
          "content" => []
        }
      }
    ]
  end

  @doc """
  Maps Omnio's `agent_output_text` message to assistant transcript deltas.
  """
  @spec output_text(event(), String.t(), String.t()) :: [event()]
  def output_text(message, resp_id, item_id) do
    [
      output_event(
        "response.output_audio_transcript.delta",
        resp_id,
        item_id,
        %{"delta" => text_value(message, "text")}
      )
    ]
  end

  @doc """
  Maps Omnio's `agent_output_text_end` message to the transcript done event.
  """
  @spec output_text_end(event(), String.t(), String.t()) :: [event()]
  def output_text_end(message, resp_id, item_id) do
    [
      output_event(
        "response.output_audio_transcript.done",
        resp_id,
        item_id,
        %{"transcript" => text_value(message, "text")}
      )
    ]
  end

  @doc """
  Maps Omnio's `agent_output_audio` message to one `response.output_audio.delta`.
  """
  @spec output_audio(event(), String.t(), String.t()) :: [event()]
  def output_audio(message, resp_id, item_id) do
    [
      output_event(
        "response.output_audio.delta",
        resp_id,
        item_id,
        %{"delta" => text_value(message, "audio")}
      )
    ]
  end

  @doc """
  Maps Omnio's `agent_output_end` message to audio done, assistant item done and
  response done events.
  """
  @spec output_ended(event(), String.t(), String.t()) :: [event()]
  def output_ended(_message, resp_id, item_id) do
    [
      output_event("response.output_audio.done", resp_id, item_id),
      %{
        "type" => "response.output_item.done",
        "response_id" => resp_id,
        "output_index" => 0,
        "item" => %{
          "id" => item_id,
          "object" => "realtime.item",
          "type" => "message",
          "status" => "completed",
          "role" => "assistant",
          "content" => []
        }
      },
      %{
        "type" => "response.done",
        "response" => %{"id" => resp_id, "status" => "completed", "output" => []}
      }
    ]
  end

  @doc """
  Maps Omnio's `agent_output_cancel` message to `response.done` with status `cancelled`.
  """
  @spec output_cancelled(event(), String.t(), String.t()) :: [event()]
  def output_cancelled(_message, resp_id, _item_id) do
    [
      %{
        "type" => "response.done",
        "response" => %{"id" => resp_id, "status" => "cancelled", "output" => []}
      }
    ]
  end

  @doc """
  Maps Omnio's `agent_output_heard` message to the truncated item event.
  """
  @spec output_heard(event(), String.t(), String.t()) :: [event()]
  def output_heard(message, _resp_id, item_id) do
    [
      %{
        "type" => "conversation.item.truncated",
        "item_id" => item_id,
        "content_index" => 0,
        "audio_end_ms" => heard_audio_end_ms(message)
      }
    ]
  end

  @doc """
  Maps Omnio's `tool_call` message to a function call item for the client.
  """
  @spec tool_call(event(), String.t(), String.t(), map()) :: [event()]
  def tool_call(message, resp_id, item_id, metadata \\ %{}) do
    call_id = map_get(message, "call_id")
    name = text_value(message, "name")
    arguments = text_value(message, "arguments")

    [
      %{
        "type" => "response.created",
        "response" => response_started(resp_id, metadata)
      },
      %{
        "type" => "response.output_item.added",
        "response_id" => resp_id,
        "output_index" => 0,
        "item" => function_call_item(item_id, "in_progress", call_id, name, "")
      },
      %{
        "type" => "response.function_call_arguments.delta",
        "response_id" => resp_id,
        "item_id" => item_id,
        "output_index" => 0,
        "call_id" => call_id,
        "delta" => arguments
      },
      %{
        "type" => "response.function_call_arguments.done",
        "response_id" => resp_id,
        "item_id" => item_id,
        "output_index" => 0,
        "call_id" => call_id,
        "name" => name,
        "arguments" => arguments
      },
      %{
        "type" => "response.output_item.done",
        "response_id" => resp_id,
        "output_index" => 0,
        "item" => function_call_item(item_id, "completed", call_id, name, arguments)
      }
    ]
  end

  @doc """
  Emits the terminal `response.done` after the client answers a tool call.
  """
  @spec tool_call_done(String.t()) :: [event()]
  def tool_call_done(resp_id) do
    [
      %{
        "type" => "response.done",
        "response" => %{"id" => resp_id, "status" => "completed", "output" => []}
      }
    ]
  end

  @doc """
  Maps Omnio's `tool_cancel` message to `response.done` with status `cancelled`.
  """
  @spec tool_cancel(event(), String.t(), String.t()) :: [event()]
  def tool_cancel(_message, resp_id, _item_id) do
    [
      %{
        "type" => "response.done",
        "response" => %{"id" => resp_id, "status" => "cancelled", "output" => []}
      }
    ]
  end

  @doc """
  Builds Omnio's `position` message for a **Played position** report.
  """
  @spec played_position(non_neg_integer(), number(), boolean()) :: map()
  def played_position(output_index, played_s, done) do
    %{
      "type" => "position",
      "output_index" => output_index,
      "played_s" => played_s,
      "done" => done
    }
  end

  @doc """
  Builds an OpenAI Realtime `error` event with the given code and message.
  """
  @spec error_event(String.t(), String.t()) :: event()
  def error_event(code, message) do
    %{
      "type" => "error",
      "error" => %{
        "type" => "invalid_request_error",
        "code" => code,
        "message" => message,
        "param" => nil
      }
    }
  end

  @max_audio_frame 65_534
  @max_answer_bytes 65_536
  @answer_cut_note "\n\n[answer cut: exceeded 65,536 bytes]"

  defp response_started(resp_id, metadata) when map_size(metadata) > 0 do
    Map.put(base_response(resp_id), "metadata", metadata)
  end

  defp response_started(resp_id, _metadata), do: base_response(resp_id)

  defp base_response(resp_id) do
    %{
      "id" => resp_id,
      "object" => "realtime.response",
      "status" => "in_progress",
      "output" => []
    }
  end

  defp function_call_item(item_id, status, call_id, name, arguments) do
    %{
      "id" => item_id,
      "object" => "realtime.item",
      "type" => "function_call",
      "status" => status,
      "call_id" => call_id,
      "name" => name,
      "arguments" => arguments
    }
  end

  defp invalid_tool_output(message) do
    {:error, error_event("invalid_tool_output", message)}
  end

  defp decode_tool_output(output) do
    case JSON.decode(output) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      _other -> :error
    end
  end

  defp map_tool_result("play_animation", _decoded, call_id, raw_output) do
    {:ok, tool_result(call_id, "result", cut_answer(raw_output))}
  end

  defp map_tool_result(_tool_name, decoded, call_id, raw_output) do
    answer = map_get(decoded, "answer")

    case map_get(decoded, "status") do
      "completed" ->
        {:ok, tool_result(call_id, "result", cut_answer(text_or_empty(answer)))}

      "failed" ->
        {:ok, tool_result(call_id, "error", cut_answer(text_or_empty(answer)))}

      "deferred" ->
        {:ok, tool_result(call_id, "result", "The answer is not ready yet; it will come later.")}

      "cancelled" ->
        {:ok, tool_result(call_id, "error", "The tool call was cancelled.")}

      _other ->
        {:ok, tool_result(call_id, "result", cut_answer(raw_output))}
    end
  end

  defp tool_result(call_id, field, value) do
    %{"type" => "tool_result", "call_id" => call_id, field => value}
  end

  defp cut_answer(answer) when byte_size(answer) <= @max_answer_bytes, do: answer

  defp cut_answer(answer) do
    limit = @max_answer_bytes - byte_size(@answer_cut_note)
    utf8_prefix(answer, limit) <> @answer_cut_note
  end

  defp utf8_prefix(binary, limit) do
    prefix = binary_part(binary, 0, limit)
    trim_incomplete_utf8(prefix)
  end

  defp trim_incomplete_utf8(prefix) do
    if String.valid?(prefix) do
      prefix
    else
      trim_incomplete_utf8(binary_part(prefix, 0, byte_size(prefix) - 1))
    end
  end

  defp inject_tool_timeout(tools, opts) do
    timeout_s = Keyword.get(opts, :tool_timeout_s, 600)
    Enum.map(tools, &tool_with_timeout(&1, timeout_s))
  end

  defp tool_with_timeout(
         %{"type" => "function", "name" => "generate_chat_completion"} = tool,
         timeout_s
       ) do
    Map.put(tool, "timeout_seconds", timeout_s)
  end

  defp tool_with_timeout(tool, _timeout_s), do: tool

  defp decode_audio(audio) do
    case Base.decode64(audio) do
      {:ok, pcm} ->
        {:ok, chunk_audio(pcm)}

      :error ->
        {:error, error_event("invalid_audio", "audio must be valid base64")}
    end
  end

  defp chunk_audio(pcm) do
    even_size = div(byte_size(pcm), 2) * 2
    pcm = binary_part(pcm, 0, even_size)
    split_audio(pcm)
  end

  defp split_audio(<<>>), do: []

  defp split_audio(pcm) when byte_size(pcm) <= @max_audio_frame do
    [pcm]
  end

  defp split_audio(<<chunk::binary-size(@max_audio_frame), rest::binary>>) do
    [chunk | split_audio(rest)]
  end

  defp hearing_text(message) do
    text_or_empty(map_get(message, "final")) <> text_or_empty(map_get(message, "nonfinal"))
  end

  defp text_or_empty(text) when is_binary(text), do: text
  defp text_or_empty(_text), do: ""

  defp hearing_events("", _item_id, false), do: []
  defp hearing_events("", item_id, true), do: user_input(%{}, item_id, true)
  defp hearing_events(_text, _item_id, true), do: []
  defp hearing_events(_text, item_id, false), do: [speech_started(item_id)]

  defp speech_stopped_events(true, item_id), do: [speech_stopped(item_id)]
  defp speech_stopped_events(false, _item_id), do: []

  defp text_value(message, key) do
    case map_get(message, key) do
      text when is_binary(text) -> text
      _other -> ""
    end
  end

  defp output_event(type, resp_id, item_id, fields \\ %{}) do
    Map.merge(
      %{
        "type" => type,
        "response_id" => resp_id,
        "item_id" => item_id,
        "output_index" => 0,
        "content_index" => 0
      },
      fields
    )
  end

  defp heard_audio_end_ms(message) do
    case map_get(message, "audio_end_ms") do
      ms when is_number(ms) and ms >= 0 -> ms
      _other -> 0
    end
  end

  defp truncate_error(message) do
    {:error, error_event("invalid_truncate", message)}
  end

  defp speech_started(item_id) do
    %{
      "type" => "input_audio_buffer.speech_started",
      "item_id" => item_id,
      "audio_start_ms" => 0
    }
  end

  defp speech_stopped(item_id) do
    %{
      "type" => "input_audio_buffer.speech_stopped",
      "item_id" => item_id,
      "audio_end_ms" => 0
    }
  end

  defp validate_session_format(session) do
    audio = map_get(session, "audio")

    formats = [
      map_get(map_get(audio, "input"), "format"),
      map_get(map_get(audio, "output"), "format")
    ]

    if Enum.all?(formats, &supported_format?/1) do
      :ok
    else
      {:error, error_event("unsupported_audio_format", "only 24 kHz PCM16 audio is supported")}
    end
  end

  defp supported_format?(nil), do: true
  defp supported_format?(%{"type" => "audio/pcm", "rate" => 24_000}), do: true
  defp supported_format?(_format), do: false

  defp map_or_empty(value) when is_map(value), do: value
  defp map_or_empty(_value), do: %{}

  defp session_instructions(session) do
    case map_get(session, "instructions") do
      text when is_binary(text) -> text
      _ -> ""
    end
  end

  defp session_tools(session) do
    case map_get(session, "tools") do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp too_large?(instructions, tools) do
    String.length(instructions) + String.length(JSON.encode!(tools)) >
      @max_instructions_and_tools
  end

  defp session_voice(session, opts) do
    case session |> map_get("audio") |> map_get("output") |> map_get("voice") do
      name when name in @omnio_voices -> name
      _ -> Keyword.get(opts, :default_voice, "Emma")
    end
  end

  defp item_content_text(text) when is_binary(text), do: text

  defp item_content_text(parts) when is_list(parts) do
    parts
    |> Enum.map(&map_get(&1, "text"))
    |> Enum.filter(&is_binary/1)
    |> Enum.join()
  end

  defp item_content_text(_content), do: ""

  defp chat_context_state(index, content) do
    %{"type" => "state", "name" => "chat_context_#{index}", "content" => content}
  end

  defp chat_context_clears(last_chunk, previous_count) when last_chunk < previous_count do
    Enum.map((last_chunk + 1)..previous_count, &chat_context_state(&1, nil))
  end

  defp chat_context_clears(_last_chunk, _previous_count), do: []

  defp utf8_chunks("", _limit), do: []
  defp utf8_chunks(text, limit), do: do_utf8_chunks(text, limit, 0, [], [])

  defp do_utf8_chunks("", _limit, _size, current, chunks) do
    Enum.reverse([current |> Enum.reverse() |> IO.iodata_to_binary() | chunks])
  end

  defp do_utf8_chunks(text, limit, size, current, chunks) do
    {codepoint, rest} = String.next_codepoint(text)

    if size > 0 and size + byte_size(codepoint) > limit do
      chunk = current |> Enum.reverse() |> IO.iodata_to_binary()
      do_utf8_chunks(text, limit, 0, [], [chunk | chunks])
    else
      do_utf8_chunks(rest, limit, size + byte_size(codepoint), [codepoint | current], chunks)
    end
  end

  defp omnio_model(model) when is_binary(model) do
    if model != "" and not String.starts_with?(model, @owui_default_model_prefixes) do
      model
    else
      "omnio-v1"
    end
  end

  defp omnio_model(_model), do: "omnio-v1"

  defp create_payload(instructions, tools, voice, opts) do
    %{
      "type" => "create",
      "model" => omnio_model(opts[:model]),
      "instructions" => instructions,
      "voice" => voice,
      "opening" => %{"mode" => "user"},
      "input_audio_format" => "pcm_s16le",
      "input_sample_rate" => 24_000,
      "input_num_channels" => 1,
      "output_audio_format" => "pcm_s16le",
      "output_sample_rate" => 24_000,
      "max_duration_ms" => opts[:max_duration_ms] || 7_200_000,
      "tools" => inject_tool_timeout(tools, opts)
    }
  end

  defp map_get(value, key) when is_map(value), do: Map.get(value, key)
  defp map_get(_value, _key), do: nil
end

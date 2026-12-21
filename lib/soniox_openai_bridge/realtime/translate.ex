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
  Builds the `session.updated` event that echoes the first `session.update` session.
  """
  @spec session_updated(map()) :: event()
  def session_updated(session) do
    %{"type" => "session.updated", "session" => session}
  end

  @doc """
  Checks a `session.update` event for a supported PCM16 audio format.
  """
  @spec validate_session_update(event()) :: :ok | {:error, error_event()}
  def validate_session_update(event) do
    session = map_get(event, "session")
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

  @doc """
  Builds Omnio's `create` message from the first `session.update`.

  Tools and instructions pass through unchanged, tool choice is `auto`, opening is
  `user`, audio is 24 kHz `pcm_s16le` both ways, and the duration cap is applied.
  An unknown voice uses `:default_voice`. Instructions plus tools over 32,000
  characters give an error event.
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
  def append_audio(_event) do
    raise "not implemented"
  end

  @doc """
  Maps `conversation.item.truncate` to Omnio's final `position` message.
  """
  @spec truncate(event()) :: {:ok, map()} | {:error, error_event()}
  def truncate(_event) do
    raise "not implemented"
  end

  @doc """
  Maps `response.cancel` to Omnio's `stop_agent_output` message.
  """
  @spec cancel_response() :: map()
  def cancel_response do
    raise "not implemented"
  end

  @doc """
  Maps a client `function_call_output` item to Omnio's `tool_result` message.

  Completed, failed and deferred outputs map to result or error text. Answers over
  65,536 bytes are cut at a UTF-8 boundary with a note.
  """
  @spec function_call_output(event()) :: {:ok, map()} | {:error, error_event()}
  def function_call_output(_event) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `user_hearing` message to client voice-activity events.

  `:item_id` is the user item ID allocated by the handler.
  """
  @spec user_hearing(event(), keyword()) :: [event()]
  def user_hearing(_message, _opts \\ []) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `user_input` message to the committed and transcription events.
  """
  @spec user_input(event(), String.t()) :: [event()]
  def user_input(_message, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_start` message to response and assistant item events.
  """
  @spec output_started(event(), String.t(), String.t()) :: [event()]
  def output_started(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_text` message to assistant transcript deltas.
  """
  @spec output_text(event(), String.t(), String.t()) :: [event()]
  def output_text(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_text_end` message to transcript and item done events.
  """
  @spec output_text_end(event(), String.t(), String.t()) :: [event()]
  def output_text_end(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_audio` message to one `response.output_audio.delta`.
  """
  @spec output_audio(event(), String.t(), String.t()) :: [event()]
  def output_audio(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_end` message to audio done and response done events.
  """
  @spec output_ended(event(), String.t(), String.t()) :: [event()]
  def output_ended(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_cancel` message to `response.done` with status `cancelled`.
  """
  @spec output_cancelled(event(), String.t(), String.t()) :: [event()]
  def output_cancelled(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `agent_output_heard` message to the truncated item event.
  """
  @spec output_heard(event(), String.t(), String.t()) :: [event()]
  def output_heard(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `tool_call` message to a function call item for the client.
  """
  @spec tool_call(event(), String.t(), String.t()) :: [event()]
  def tool_call(_message, _call_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Maps Omnio's `tool_cancel` message to `response.done` with status `cancelled`.
  """
  @spec tool_cancel(event(), String.t(), String.t()) :: [event()]
  def tool_cancel(_message, _resp_id, _item_id) do
    raise "not implemented"
  end

  @doc """
  Builds Omnio's `position` message for a **Played position** report.
  """
  @spec played_position(non_neg_integer(), number(), boolean()) :: map()
  def played_position(_output_index, _played_s, _done) do
    raise "not implemented"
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

  defp supported_format?(nil), do: true
  defp supported_format?(%{"type" => "audio/pcm", "rate" => 24_000}), do: true
  defp supported_format?(_format), do: false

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

  defp create_payload(instructions, tools, voice, opts) do
    %{
      "type" => "create",
      "model" => opts[:model] || "omnio-v1",
      "instructions" => instructions,
      "voice" => voice,
      "opening" => %{"mode" => "user"},
      "input_audio_format" => "pcm_s16le",
      "input_sample_rate" => 24_000,
      "input_num_channels" => 1,
      "output_audio_format" => "pcm_s16le",
      "output_sample_rate" => 24_000,
      "max_duration_ms" => opts[:max_duration_ms] || 7_200_000,
      "tools" => tools,
      "tool_choice" => "auto"
    }
  end

  defp map_get(value, key) when is_map(value), do: Map.get(value, key)
  defp map_get(_value, _key), do: nil
end

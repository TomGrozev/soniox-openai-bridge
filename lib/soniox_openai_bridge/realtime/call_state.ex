defmodule SonioxOpenaiBridge.Realtime.CallState do
  @moduledoc false

  @app :soniox_openai_bridge
  @default_max_call_duration_ms 7_200_000
  @position_interval_ms 250
  @audio_bytes_per_second 48_000
  @audio_bytes_per_millisecond 48

  defmodule Utterance do
    @moduledoc false

    @type t :: %__MODULE__{item_id: String.t(), started?: boolean()}

    defstruct [:item_id, started?: false]
  end

  defmodule ToolCall do
    @moduledoc false

    @type t :: %__MODULE__{
            call_id: String.t(),
            resp_id: String.t(),
            item_id: String.t(),
            name: String.t(),
            timer: reference() | nil,
            token: reference(),
            started_at: integer()
          }

    defstruct [:call_id, :resp_id, :item_id, :name, :timer, :token, :started_at]
  end

  @type output_status :: :generating | :ended | :closed

  @type output :: %{
          resp_id: String.t(),
          item_id: String.t(),
          bytes_sent: non_neg_integer(),
          started_at_ms: integer(),
          status: output_status(),
          final_position_sent?: boolean(),
          final_position_ms: number() | nil
        }

  @type t :: %__MODULE__{
          call_id: String.t(),
          model: String.t() | nil,
          config: SonioxOpenaiBridge.Config.t(),
          omnio: term(),
          omnio_ref: term() | nil,
          session_update: map() | nil,
          last_session_event: map() | nil,
          session_updated?: boolean(),
          outputs: %{optional(non_neg_integer()) => output()},
          active_output: non_neg_integer() | nil,
          user_utterance: Utterance.t() | nil,
          chat_context_chunks: [String.t()],
          last_input_item_id: String.t() | nil,
          response_metadata: map() | nil,
          tool_calls: %{optional(String.t()) => ToolCall.t()},
          input_audio_bytes: non_neg_integer(),
          output_audio_bytes: non_neg_integer(),
          tool_count: non_neg_integer(),
          next_id: pos_integer(),
          client_queue: [{:text | :binary, binary()}],
          queued_client_bytes: non_neg_integer(),
          flush_timer: reference() | nil,
          flush_token: reference() | nil,
          started_at_ms: integer(),
          max_call_timer: reference() | nil,
          position_timer: reference() | nil,
          position_token: reference() | nil,
          end_reason: atom() | nil
        }

  defstruct [
    :call_id,
    :model,
    :config,
    :omnio,
    :omnio_ref,
    :session_update,
    :last_session_event,
    :active_output,
    :user_utterance,
    :last_input_item_id,
    :response_metadata,
    :started_at_ms,
    :max_call_timer,
    :position_timer,
    :position_token,
    :end_reason,
    session_updated?: false,
    chat_context_chunks: [],
    outputs: %{},
    tool_calls: %{},
    input_audio_bytes: 0,
    output_audio_bytes: 0,
    tool_count: 0,
    next_id: 1,
    client_queue: [],
    queued_client_bytes: 0,
    flush_timer: nil,
    flush_token: nil
  ]

  @spec allocate_id(t(), String.t()) :: {String.t(), t()}
  def allocate_id(state, prefix) do
    id = "#{prefix}_#{state.next_id}"
    {id, %{state | next_id: state.next_id + 1}}
  end

  @spec update_output(t(), non_neg_integer(), (output() -> output())) :: t()
  def update_output(state, output_index, fun) do
    %{state | outputs: Map.update!(state.outputs, output_index, fun)}
  end

  @spec clear_active_output_state(t(), non_neg_integer()) :: t()
  def clear_active_output_state(state, output_index) do
    case state.active_output do
      ^output_index -> %{state | active_output: nil}
      _other -> state
    end
  end

  @spec find_output_by_item_id(t(), term()) ::
          {:ok, non_neg_integer(), output()} | :error
  def find_output_by_item_id(state, item_id) do
    case Enum.find(state.outputs, fn {_index, output} -> output.item_id == item_id end) do
      {output_index, output} -> {:ok, output_index, output}
      nil -> :error
    end
  end

  @spec response_metadata(t()) :: map()
  def response_metadata(%__MODULE__{response_metadata: metadata})
      when is_map(metadata) and map_size(metadata) > 0 do
    metadata
  end

  def response_metadata(%__MODULE__{last_input_item_id: item_id}) when is_binary(item_id) do
    %{"input_item_id" => item_id}
  end

  def response_metadata(_state), do: %{}

  @spec tool_metadata(t()) :: map()
  def tool_metadata(%__MODULE__{} = state) do
    metadata =
      case state.response_metadata do
        metadata when is_map(metadata) -> metadata
        _other -> %{}
      end

    case state.last_input_item_id do
      item_id when is_binary(item_id) -> Map.put(metadata, "input_item_id", item_id)
      _other -> metadata
    end
  end

  @spec max_call_duration_ms() :: pos_integer()
  def max_call_duration_ms do
    Application.get_env(@app, :max_call_duration_ms, @default_max_call_duration_ms)
  end

  @spec position_interval_ms() :: pos_integer()
  def position_interval_ms do
    Application.get_env(@app, :position_interval_ms, @position_interval_ms)
  end

  @spec cancel_timer(reference() | nil) :: term()
  def cancel_timer(nil), do: :ok
  def cancel_timer(timer), do: Process.cancel_timer(timer)

  @spec audio_seconds(non_neg_integer()) :: float()
  def audio_seconds(bytes), do: bytes / @audio_bytes_per_second

  @spec playback_finished?(output(), integer()) :: boolean()
  def playback_finished?(output, now_ms) do
    elapsed_ms = max(now_ms - output.started_at_ms, 0)
    elapsed_ms * @audio_bytes_per_millisecond >= output.bytes_sent
  end
end

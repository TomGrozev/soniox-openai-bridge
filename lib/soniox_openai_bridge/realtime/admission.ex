defmodule SonioxOpenaiBridge.Realtime.Admission do
  @moduledoc false

  @call_registry SonioxOpenaiBridge.Realtime.CallRegistry

  @type admission :: {:ok, String.t()} | :at_capacity

  @spec admit(pos_integer()) :: admission()
  def admit(max_calls) do
    :global.trans({{__MODULE__, @call_registry}, self()}, fn ->
      if Registry.count(@call_registry) >= max_calls do
        :at_capacity
      else
        call_id = generate_call_id()
        {:ok, _pid} = Registry.register(@call_registry, call_id, nil)
        {:ok, call_id}
      end
    end)
  end

  @spec generate_call_id() :: String.t()
  def generate_call_id do
    "call_" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)
  end
end

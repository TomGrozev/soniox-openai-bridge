defmodule SonioxOpenaiBridge.FakeSoniox do
  @moduledoc """
  In-process fake Soniox server for tests: Plug and WebSock on Bandit, bound to port 0.
  """

  @type t :: %{url: String.t(), pid: pid()}

  @spec start(keyword()) :: t()
  def start(_opts \\ []) do
    raise "not implemented"
  end

  @spec stop(t()) :: :ok
  def stop(_fake) do
    raise "not implemented"
  end
end

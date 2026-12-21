defmodule SonioxOpenaiBridge.Telemetry.RequestPlug do
  @moduledoc """
  Plug wrapper that emits a request stop event for every request on the speech
  listener.

  It wraps an inner router plug so the measured duration covers the whole
  request, including streamed responses and crashed handlers. Only allowlisted
  endpoint paths are reported; everything else is labelled `"other"`.
  """

  @behaviour Plug

  alias SonioxOpenaiBridge.Telemetry

  @endpoints [
    "/healthz",
    "/v1/audio/transcriptions",
    "/v1/audio/speech",
    "/v1/audio/models",
    "/v1/audio/voices",
    "/v1/realtime"
  ]

  @impl true
  def init(router), do: router

  @impl true
  def call(conn, router) do
    started = System.monotonic_time()
    endpoint = endpoint_label(conn.request_path)

    try do
      conn = router.call(conn, [])
      emit(endpoint, conn.status, started)
      conn
    rescue
      exception ->
        emit(endpoint, 500, started)
        reraise exception, __STACKTRACE__
    catch
      kind, value ->
        emit(endpoint, 500, started)
        :erlang.raise(kind, value, __STACKTRACE__)
    end
  end

  defp emit(endpoint, status, started) do
    Telemetry.request_stop(endpoint, status, System.monotonic_time() - started)
  end

  # The allowlist keeps endpoint label cardinality bounded and never includes
  # query strings, call IDs, users or voice text; any other path is "other".
  defp endpoint_label(path) when path in @endpoints, do: path
  defp endpoint_label(_path), do: "other"
end

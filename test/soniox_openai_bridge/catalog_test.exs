defmodule SonioxOpenaiBridge.CatalogTest do
  use ExUnit.Case, async: false

  import Plug.Conn

  alias SonioxOpenaiBridge.{Config, FakeSoniox}

  setup do
    config = Application.fetch_env!(:soniox_openai_bridge, Config)
    %{bridge_url: "http://127.0.0.1:#{config.listen_port}"}
  end

  test "catalog lists models and ready voices", %{bridge_url: bridge_url} do
    FakeSoniox.start(http: &catalog_http/1)

    assert %Req.Response{status: 200, body: models_body} =
             Req.get!(bridge_url <> "/v1/audio/models", retry: false, decode_body: false)

    models = JSON.decode!(models_body)["models"]
    assert Enum.map(models, & &1["id"]) == ["tts-rt-v2", "tts-rt-v1"]
    assert Enum.map(models, & &1["name"]) == ["Realtime v2", "tts-rt-v1"]

    assert %Req.Response{status: 200, body: voices_body} =
             Req.get!(bridge_url <> "/v1/audio/voices", retry: false, decode_body: false)

    assert JSON.decode!(voices_body) == %{
             "voices" => [%{"id" => "custom-1", "name" => "My Clone"}]
           }
  end

  test "second catalog request within the hour makes no Soniox call", %{bridge_url: bridge_url} do
    FakeSoniox.start(http: &catalog_http/1)

    assert %Req.Response{status: 200} =
             Req.get!(bridge_url <> "/v1/audio/models", retry: false, decode_body: false)

    assert_receive {:fake_soniox_request, %{method: "GET", path: "/v1/tts-models"}}
    assert_receive {:fake_soniox_request, %{method: "GET", path: "/v1/voices"}}

    assert %Req.Response{status: 200} =
             Req.get!(bridge_url <> "/v1/audio/voices", retry: false, decode_body: false)

    refute_receive {:fake_soniox_request, _}
  end

  test "catalog fetch failure returns 502 bridge error", %{bridge_url: bridge_url} do
    attach_upstream_errors()

    FakeSoniox.start(
      http: fn conn ->
        conn
        |> put_resp_content_type("application/json")
        |> send_resp(500, JSON.encode!(%{"error" => "boom"}))
      end
    )

    assert %Req.Response{status: 502, body: body} =
             Req.get!(bridge_url <> "/v1/audio/models", retry: false, decode_body: false)

    assert JSON.decode!(body) == %{
             "error" => %{
               "message" => "Soniox tts-models failed: HTTP 500",
               "type" => "bridge_error"
             }
           }

    assert_receive {:telemetry_event, [:soniox_openai_bridge, :upstream_error], %{count: 1},
                    %{service: "soniox_catalog", kind: "http_error"}}
  end

  test "non-US region catalog request uses the region-derived Soniox base URL", %{
    bridge_url: bridge_url
  } do
    original_config = Application.fetch_env!(:soniox_openai_bridge, Config)
    original_stt = Application.get_env(:soniox_openai_bridge, :stt_base_url)
    original_tts = Application.get_env(:soniox_openai_bridge, :tts_base_url)

    on_exit(fn ->
      Application.put_env(:soniox_openai_bridge, Config, original_config)
      restore_env(:stt_base_url, original_stt)
      restore_env(:tts_base_url, original_tts)
    end)

    eu_config = Config.load!(%{"SONIOX_API_KEY" => "test", "SONIOX_REGION" => "eu"})
    Application.put_env(:soniox_openai_bridge, Config, eu_config)
    Application.delete_env(:soniox_openai_bridge, :stt_base_url)
    Application.delete_env(:soniox_openai_bridge, :tts_base_url)

    {eu_stt, eu_tts} = Config.speech_base_urls(eu_config)
    assert eu_stt == "https://api.eu.soniox.com"
    assert eu_tts == "wss://tts-rt.eu.soniox.com"

    Application.put_env(:soniox_openai_bridge, :stt_base_url, eu_stt)
    Application.put_env(:soniox_openai_bridge, :tts_base_url, eu_tts)

    fake = FakeSoniox.start(http: &catalog_http/1)

    assert fake.previous.stt_base_url == eu_stt
    assert fake.previous.tts_base_url == eu_tts
    assert Application.fetch_env!(:soniox_openai_bridge, :stt_base_url) == fake.url

    assert %Req.Response{status: 200} =
             Req.get!(bridge_url <> "/v1/audio/models", retry: false, decode_body: false)

    assert_receive {:fake_soniox_request, %{method: "GET", path: "/v1/tts-models"}}
    assert_receive {:fake_soniox_request, %{method: "GET", path: "/v1/voices"}}

    assert :ok = FakeSoniox.stop(fake)
    assert Application.fetch_env!(:soniox_openai_bridge, :stt_base_url) == eu_stt
  end

  @spec handle_event([atom()], map(), map(), pid()) :: term()
  def handle_event(event, measurements, metadata, pid) do
    send(pid, {:telemetry_event, event, measurements, metadata})
  end

  defp attach_upstream_errors do
    id = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(
        id,
        [:soniox_openai_bridge, :upstream_error],
        &__MODULE__.handle_event/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  defp restore_env(key, nil), do: Application.delete_env(:soniox_openai_bridge, key)
  defp restore_env(key, value), do: Application.put_env(:soniox_openai_bridge, key, value)

  defp catalog_http(conn) do
    {status, payload} =
      case conn.request_path do
        "/v1/tts-models" ->
          {200,
           %{
             "models" => [
               %{"id" => "tts-rt-v2", "name" => "Realtime v2"},
               %{
                 "id" => "tts-rt-v1",
                 "voices" => [%{"voice_id" => "Adrian", "name" => "Adrian"}]
               }
             ]
           }}

        "/v1/voices" ->
          {200,
           %{
             "voices" => [
               %{
                 "id" => "custom-1",
                 "name" => "My Clone",
                 "models" => [%{"model" => "tts-rt-v2", "status" => "ready"}]
               },
               %{
                 "id" => "custom-2",
                 "name" => "Not Ready",
                 "models" => [%{"model" => "tts-rt-v2", "status" => "pending"}]
               }
             ]
           }}

        _ ->
          {404, %{"error" => "not found"}}
      end

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, JSON.encode!(payload))
  end
end

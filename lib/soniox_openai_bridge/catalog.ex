defmodule SonioxOpenaiBridge.Catalog do
  @moduledoc "Cached Soniox TTS model and voice catalog."

  alias SonioxOpenaiBridge.{Config, Telemetry}

  @app :soniox_openai_bridge
  @ttl_ms 3_600_000

  defguardp is_present(value) when value not in [nil, false, ""]

  @type entry :: %{String.t() => String.t()}
  @type t :: %{models: [entry()], voices: [entry()]}

  @doc """
  Returns the TTS models and ready voices, reusing the cached catalog for an hour.
  """
  @spec fetch() :: {:ok, t()} | {:error, String.t()}
  def fetch do
    base_url = Application.fetch_env!(@app, :stt_base_url)
    key = {__MODULE__, base_url}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      %{fetched_at: fetched_at, models: [_ | _] = models, voices: voices}
      when now - fetched_at < @ttl_ms ->
        {:ok, %{models: models, voices: voices}}

      _ ->
        fetch_and_cache(key, base_url)
    end
  end

  defp fetch_and_cache(key, base_url) do
    :global.trans({{__MODULE__, base_url}, self()}, fn ->
      now = System.monotonic_time(:millisecond)

      case :persistent_term.get(key, nil) do
        %{fetched_at: fetched_at, models: [_ | _] = models, voices: voices}
        when now - fetched_at < @ttl_ms ->
          {:ok, %{models: models, voices: voices}}

        _ ->
          fetch_and_store(key, base_url)
      end
    end)
  end

  defp fetch_and_store(key, base_url) do
    config = Application.fetch_env!(@app, Config)

    with {:ok, models_payload} <-
           get_json(base_url, "/v1/tts-models", "tts-models", config.api_key),
         {:ok, voices_payload} <- get_json(base_url, "/v1/voices", "voices", config.api_key) do
      {models, selected} = parse_models(models_payload, config.tts_model)
      voices = parse_voices(selected, voices_payload, config.tts_model)
      catalog = %{models: models, voices: voices}

      # Errors are deliberately not cached; a later request retries the fetch.
      :persistent_term.put(
        key,
        Map.put(catalog, :fetched_at, System.monotonic_time(:millisecond))
      )

      {:ok, catalog}
    end
  end

  defp get_json(base_url, path, label, api_key) do
    case Req.get(base_url <> path,
           finch: [name: SonioxOpenaiBridge.Finch],
           headers: [{"authorization", "Bearer " <> api_key}],
           retry: false,
           decode_body: false
         ) do
      {:ok, %Req.Response{status: status}} when status >= 400 ->
        Telemetry.upstream_error("soniox_catalog", "http_error")
        {:error, "Soniox #{label} failed: HTTP #{status}"}

      {:ok, %Req.Response{status: status, body: body}} when status < 400 ->
        case JSON.decode(body) do
          {:ok, payload} ->
            {:ok, payload}

          {:error, _reason} ->
            Telemetry.upstream_error("soniox_catalog", "invalid_json")
            {:error, "Soniox #{label} failed: invalid JSON"}
        end

      {:error, reason} ->
        Telemetry.upstream_error("soniox_catalog", "network_error")
        {:error, "Soniox #{label} failed: #{Exception.message(reason)}"}
    end
  end

  defp parse_models(payload, tts_model) do
    entries =
      payload
      |> list("models")
      |> Enum.filter(&model_entry?/1)

    models = Enum.map(entries, &model/1)

    selected =
      entries
      |> Enum.filter(fn
        %{"id" => ^tts_model} -> true
        _ -> false
      end)
      |> List.last() || %{}

    {models, selected}
  end

  defp model_entry?(%{"id" => id}) when is_present(id), do: true
  defp model_entry?(_entry), do: false

  defp model(%{"id" => id} = entry) do
    %{"id" => id, "name" => to_string(or_default(entry["name"], id))}
  end

  defp parse_voices(selected, payload, tts_model) do
    {voices, seen} =
      selected
      |> list("voices")
      |> Enum.reduce({[], MapSet.new()}, &add_model_voice/2)

    {voices, _seen} =
      payload
      |> list("voices")
      |> Enum.reduce({voices, seen}, fn entry, {acc, seen} ->
        add_custom_voice(acc, seen, entry, tts_model)
      end)

    Enum.reverse(voices)
  end

  defp add_model_voice(voice, {voices, seen}) when is_map(voice) do
    voice_id = or_default(voice["voice_id"], voice["id"])
    put_model_voice(voice_id, voice, voices, seen)
  end

  defp add_model_voice(_voice, acc), do: acc

  defp put_model_voice(voice_id, voice, voices, seen) when is_present(voice_id) do
    if MapSet.member?(seen, voice_id) do
      {voices, seen}
    else
      name = to_string(or_default(or_default(voice["name"], voice["label"]), voice_id))
      {[%{"id" => voice_id, "name" => name} | voices], MapSet.put(seen, voice_id)}
    end
  end

  defp put_model_voice(_voice_id, _voice, voices, seen), do: {voices, seen}

  # Cloned voices can speak only for a model they are ready for.
  defp add_custom_voice(voices, seen, %{"id" => id} = entry, tts_model) when is_present(id) do
    if MapSet.member?(seen, id) or not ready?(entry, tts_model) do
      {voices, seen}
    else
      name = to_string(or_default(entry["name"], id))
      {[%{"id" => id, "name" => name} | voices], MapSet.put(seen, id)}
    end
  end

  defp add_custom_voice(voices, seen, _entry, _tts_model), do: {voices, seen}

  defp ready?(entry, tts_model) do
    entry
    |> list("models")
    |> Enum.any?(fn
      %{"model" => ^tts_model, "status" => "ready"} -> true
      _ -> false
    end)
  end

  defp list(payload, key) when is_map(payload) do
    case payload[key] do
      items when is_list(items) -> items
      _ -> []
    end
  end

  defp list(_payload, _key), do: []

  defp or_default(value, _default) when is_present(value), do: value
  defp or_default(_value, default), do: default
end

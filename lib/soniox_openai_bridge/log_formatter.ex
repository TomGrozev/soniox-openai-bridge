defmodule SonioxOpenaiBridge.LogFormatter do
  @moduledoc """
  JSON-line formatter for the default `:logger` handler.

  Emits one JSON object per line with `time`, `level`, `message` and `metadata`.
  Caller metadata (for example `call_id`, `endpoint`, `duration_ms`) is nested
  under `metadata`; OTP's own bookkeeping keys and request credentials (conn,
  plug, websock, crash_reason) are dropped. Struct values render as their module
  name only, never their fields.
  """

  @internal_meta_keys [
    :erl_level,
    :gl,
    :domain,
    :mfa,
    :file,
    :line,
    :pid,
    :time,
    :report_cb,
    :conn,
    :plug,
    :websock,
    :crash_reason
  ]

  @doc """
  Formats a `:logger` event as one JSON object line.
  """
  @spec format(event :: :logger.log_event(), config :: term()) :: IO.chardata()
  def format(%{level: level, meta: %{time: time} = meta} = event, _config) do
    line = %{
      time: iso8601(time),
      level: Atom.to_string(level),
      message: format_message(event),
      metadata: meta |> Map.drop(@internal_meta_keys) |> json_safe()
    }

    [JSON.encode!(line), "\n"]
  end

  defp format_message(event) do
    event
    |> Logger.Formatter.format_event(:infinity)
    |> IO.chardata_to_string()
    |> String.replace_invalid()
  end

  defp iso8601(microseconds) do
    microseconds
    |> DateTime.from_unix!(:microsecond)
    |> DateTime.to_iso8601()
  end

  defp json_safe(value) when is_binary(value), do: String.replace_invalid(value)
  defp json_safe(value) when is_number(value) or is_boolean(value) or is_nil(value), do: value
  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)
  defp json_safe(%_{} = value), do: inspect(value.__struct__)
  defp json_safe([]), do: []

  defp json_safe(%{} = value) do
    Map.new(value, fn {key, nested} -> {json_key(key), json_safe(nested)} end)
  end

  defp json_safe(list) when is_list(list) do
    if proper_list?(list) and List.ascii_printable?(list) do
      list |> List.to_string() |> String.replace_invalid()
    else
      json_safe_list(list, [])
    end
  end

  defp json_safe(value), do: inspect(value) |> String.replace_invalid()

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_), do: false

  defp json_safe_list([], acc), do: Enum.reverse(acc)
  defp json_safe_list([head | tail], acc), do: json_safe_list(tail, [json_safe(head) | acc])
  defp json_safe_list(tail, acc), do: Enum.reverse([json_safe(tail) | acc])

  defp json_key(key) when is_atom(key) or is_number(key), do: to_string(key)
  defp json_key(key) when is_binary(key), do: String.replace_invalid(key)
  defp json_key(key), do: inspect(key) |> String.replace_invalid()
end

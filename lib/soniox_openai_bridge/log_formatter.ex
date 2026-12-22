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
    :error_logger,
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
    case crash_report_summary(event) do
      {:ok, summary} ->
        summary

      :error ->
        event
        |> Logger.Formatter.format_event(:infinity)
        |> IO.chardata_to_string()
        |> String.replace_invalid()
    end
  end

  # OTP crash reports carry the exception message, last message, args and process
  # state. Log only the label, exception module and stack locations.
  defp crash_report_summary(%{msg: {:report, %{label: label} = report}}) do
    {:ok, crash_summary(label, report_reason(report))}
  end

  defp crash_report_summary(_event), do: :error

  defp report_reason(%{reason: reason}), do: reason

  defp report_reason(%{report: report}) when is_list(report) do
    case Keyword.fetch(report, :reason) do
      {:ok, reason} -> reason
      :error -> nil
    end
  end

  defp report_reason(%{report: report}) when is_map(report), do: Map.get(report, :reason)
  defp report_reason(_report), do: nil

  defp crash_summary(label, reason) do
    summary = [safe_label(label), reason_part(reason), stacktrace_part(reason)]
    "crash report: " <> Enum.join(Enum.reject(summary, &is_nil/1), " | ")
  end

  defp safe_label(label) when is_atom(label), do: Atom.to_string(label)

  defp safe_label(label) when is_tuple(label) do
    label |> Tuple.to_list() |> Enum.map_join(".", &safe_label/1)
  end

  defp safe_label(_label), do: "unknown"

  defp reason_part({exception, stacktrace}) when is_list(stacktrace) do
    _ = stacktrace
    exception_part(exception)
  end

  defp reason_part(reason), do: exception_part(reason)

  defp exception_part(exception) when is_exception(exception) do
    "exception: " <> inspect(exception.__struct__)
  end

  defp exception_part(reason) when is_atom(reason), do: "reason: " <> Atom.to_string(reason)
  defp exception_part(_reason), do: nil

  defp stacktrace_part({_exception, stacktrace}) when is_list(stacktrace) do
    frames = Enum.map(stacktrace, &stack_frame/1)
    if frames == [], do: nil, else: "stacktrace: " <> Enum.join(frames, "; ")
  end

  defp stacktrace_part(_reason), do: nil

  defp stack_frame({module, function, arity_or_args, location})
       when is_atom(module) and is_atom(function) do
    arity = if is_list(arity_or_args), do: length(arity_or_args), else: arity_or_args
    mfa = "#{inspect(module)}.#{Atom.to_string(function)}/#{arity}"
    location_text = stack_location(location)

    if location_text, do: mfa <> " " <> location_text, else: mfa
  end

  defp stack_frame(_frame), do: "unknown"

  defp stack_location(location) when is_list(location) or is_map(location) do
    file = location_value(location, :file)
    line = location_value(location, :line)

    case {file_name(file), line} do
      {nil, nil} -> nil
      {nil, line} -> "line #{line}"
      {file, nil} -> file
      {file, line} -> "#{file}:#{line}"
    end
  end

  defp stack_location(_location), do: nil

  defp location_value(location, key) when is_list(location), do: Keyword.get(location, key)
  defp location_value(location, key) when is_map(location), do: Map.get(location, key)

  defp file_name(file) when is_binary(file), do: String.replace_invalid(file)

  defp file_name(file) when is_list(file) do
    file |> List.to_string() |> String.replace_invalid()
  rescue
    _error -> nil
  end

  defp file_name(_file), do: nil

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

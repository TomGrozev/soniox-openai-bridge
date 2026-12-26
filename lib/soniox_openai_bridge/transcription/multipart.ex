defmodule SonioxOpenaiBridge.Transcription.Multipart do
  @moduledoc false

  @type part :: %{
          name: String.t() | nil,
          filename: String.t() | nil,
          content_type: String.t() | nil,
          body: binary()
        }

  @doc """
  Parses an in-memory `multipart/form-data` body using the boundary from the
  request's Content-Type header.

  Part bodies are returned as exact binaries. A preamble before the first
  boundary and an epilogue after the closing boundary are ignored.
  """
  @spec parse(content_type :: String.t() | nil, body :: binary()) ::
          {:ok, [part()]} | {:error, :invalid_content_type | :malformed}
  def parse(content_type, body) when is_binary(body) do
    case extract_boundary(content_type) do
      {:ok, boundary} ->
        body
        |> :binary.split("--" <> boundary, [:global])
        |> parse_parts()

      {:error, _} = error ->
        error
    end
  end

  defp extract_boundary(nil), do: {:error, :invalid_content_type}

  defp extract_boundary(content_type) when is_binary(content_type) do
    [media_type | params] = split_params(content_type)

    if String.downcase(media_type) == "multipart/form-data" do
      case params |> params_to_map() |> Map.get("boundary") do
        nil -> {:error, :invalid_content_type}
        "" -> {:error, :invalid_content_type}
        boundary -> {:ok, boundary}
      end
    else
      {:error, :invalid_content_type}
    end
  end

  defp extract_boundary(_), do: {:error, :invalid_content_type}

  defp parse_parts([_preamble | rest]), do: parse_segments(rest, [])

  defp parse_segments([], _acc), do: {:error, :malformed}

  defp parse_segments([<<"--", _epilogue::binary>> | _rest], acc) do
    {:ok, Enum.reverse(acc)}
  end

  defp parse_segments([segment | rest], acc) do
    case parse_part(segment) do
      {:ok, part} -> parse_segments(rest, [part | acc])
      :error -> {:error, :malformed}
    end
  end

  defp parse_part(segment) do
    with {:ok, stripped} <- strip_leading_crlf(segment),
         {:ok, content} <- strip_trailing_crlf(stripped),
         [header_block, body] <- :binary.split(content, "\r\n\r\n") do
      {:ok, build_part(header_block, body)}
    else
      _ -> :error
    end
  end

  defp strip_leading_crlf(<<char, rest::binary>>) when char in [?\s, ?\t],
    do: strip_leading_crlf(rest)

  defp strip_leading_crlf(<<"\r\n", rest::binary>>), do: {:ok, rest}
  defp strip_leading_crlf(_), do: :error

  defp strip_trailing_crlf(segment) do
    size = byte_size(segment)

    if size >= 2 and :binary.part(segment, size - 2, 2) == "\r\n" do
      {:ok, :binary.part(segment, 0, size - 2)}
    else
      :error
    end
  end

  defp build_part(header_block, body) do
    headers = parse_headers(header_block)
    %{name: name, filename: filename} = parse_disposition(headers["content-disposition"])

    content_type =
      case headers["content-type"] do
        nil -> nil
        value -> String.trim(value)
      end

    %{name: name, filename: filename, content_type: content_type, body: body}
  end

  defp parse_headers(header_block) do
    header_block
    |> :binary.split("\r\n", [:global])
    |> Enum.reduce(%{}, fn line, acc ->
      case :binary.split(line, ":") do
        [name, value] ->
          Map.put(acc, String.downcase(String.trim(name)), String.trim(value))

        _ ->
          acc
      end
    end)
  end

  defp parse_disposition(nil), do: %{name: nil, filename: nil}

  defp parse_disposition(disposition) do
    [_type | params] = split_params(disposition)
    params = params_to_map(params)
    %{name: params["name"], filename: params["filename"]}
  end

  defp params_to_map(params) do
    Enum.reduce(params, %{}, fn param, acc ->
      case String.split(param, "=", parts: 2) do
        [key, value] ->
          Map.put(acc, String.downcase(String.trim(key)), unquote_value(String.trim(value)))

        _ ->
          acc
      end
    end)
  end

  # Splits on unquoted semicolons so quoted values may contain them.
  defp split_params(value), do: split_params(value, false, "", [])

  defp split_params(<<>>, _quoted, current, acc) do
    [String.trim(current) | acc]
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
  end

  defp split_params(<<?\\, char, rest::binary>>, quoted, current, acc) do
    split_params(rest, quoted, current <> <<?\\, char>>, acc)
  end

  defp split_params(<<?", rest::binary>>, quoted, current, acc) do
    split_params(rest, not quoted, current <> "\"", acc)
  end

  defp split_params(<<?;, rest::binary>>, false, current, acc) do
    split_params(rest, false, "", [String.trim(current) | acc])
  end

  defp split_params(<<char, rest::binary>>, quoted, current, acc) do
    split_params(rest, quoted, current <> <<char>>, acc)
  end

  defp unquote_value(<<?", rest::binary>>) do
    if String.ends_with?(rest, "\"") do
      rest
      |> :binary.part(0, byte_size(rest) - 1)
      |> unescape()
    else
      rest
    end
  end

  defp unquote_value(value), do: value

  defp unescape(<<"\\", char, rest::binary>>), do: <<char>> <> unescape(rest)
  defp unescape(<<char, rest::binary>>), do: <<char>> <> unescape(rest)
  defp unescape(<<>>), do: <<>>
end

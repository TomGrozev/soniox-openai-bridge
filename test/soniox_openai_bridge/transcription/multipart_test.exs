defmodule SonioxOpenaiBridge.Transcription.MultipartTest do
  use ExUnit.Case, async: true

  alias SonioxOpenaiBridge.Transcription.Multipart

  test "parses multipart upload with file audio and model and language fields" do
    boundary = "testboundary123"

    body =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="model"\r\n) <>
        "\r\n" <>
        "stt-rt-v6\r\n" <>
        "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="language"\r\n) <>
        "\r\n" <>
        "en\r\n" <>
        "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="file"; filename="audio.wav"\r\n) <>
        "Content-Type: audio/wav\r\n" <>
        "\r\n" <>
        <<1, 2, 3>> <>
        "\r\n" <>
        "--#{boundary}--\r\n"

    assert {:ok, parts} =
             Multipart.parse("multipart/form-data; boundary=#{boundary}", body)

    assert parts == [
             %{name: "model", filename: nil, content_type: nil, body: "stt-rt-v6"},
             %{name: "language", filename: nil, content_type: nil, body: "en"},
             %{
               name: "file",
               filename: "audio.wav",
               content_type: "audio/wav",
               body: <<1, 2, 3>>
             }
           ]
  end

  test "accepts a quoted boundary and case-insensitive media type" do
    boundary = "quoted-boundary"

    body =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="model"\r\n) <>
        "\r\n" <>
        "stt\r\n" <>
        "--#{boundary}--\r\n"

    assert {:ok, parts} =
             Multipart.parse(~s(Multipart/Form-Data; BOUNDARY="#{boundary}"), body)

    assert parts == [%{name: "model", filename: nil, content_type: nil, body: "stt"}]
  end

  test "preserves arbitrary binary bodies including NUL, CRLF and UTF-8" do
    boundary = "binary-boundary"
    audio = <<0, 255, 13, 10, 1, 0>> <> "héllo\r\nwörld"

    body =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="file"; filename="audio.raw"\r\n) <>
        "Content-Type:   audio/wav; codecs=1  \r\n" <>
        "\r\n" <>
        audio <>
        "\r\n" <>
        "--#{boundary}--\r\n"

    assert {:ok, [part]} =
             Multipart.parse("multipart/form-data; boundary=#{boundary}", body)

    assert part.name == "file"
    assert part.filename == "audio.raw"
    assert part.content_type == "audio/wav; codecs=1"
    assert part.body == audio
  end

  test "keeps a trailing CRLF that belongs to the part body" do
    boundary = "crlf-boundary"
    content = "line1\r\nline2\r\n"

    body =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="model"\r\n) <>
        "\r\n" <>
        content <>
        "\r\n" <>
        "--#{boundary}--\r\n"

    assert {:ok, [part]} =
             Multipart.parse("multipart/form-data; boundary=#{boundary}", body)

    assert part.body == content
  end

  test "parses headers case-insensitively and leaves missing filename and content type nil" do
    boundary = "field-boundary"

    body =
      "--#{boundary}\r\n" <>
        ~s(CONTENT-DISPOSITION: form-data; name="language"\r\n) <>
        "\r\n" <>
        "en\r\n" <>
        "--#{boundary}--\r\n"

    assert {:ok, [part]} =
             Multipart.parse("multipart/form-data; boundary=#{boundary}", body)

    assert part == %{name: "language", filename: nil, content_type: nil, body: "en"}
  end

  test "handles escaped quotes and semicolons in quoted parameters" do
    boundary = "quoted-param-boundary"

    body =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="file"; filename="my\\\"audio\\\";.wav"\r\n) <>
        "\r\n" <>
        "data\r\n" <>
        "--#{boundary}--\r\n"

    assert {:ok, [part]} =
             Multipart.parse("multipart/form-data; boundary=#{boundary}", body)

    assert part.name == "file"
    assert part.filename == ~s(my"audio";.wav)
  end

  test "ignores preamble and epilogue" do
    boundary = "framed-boundary"

    body =
      "preamble ignored\r\n" <>
        "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="model"\r\n) <>
        "\r\n" <>
        "stt\r\n" <>
        "--#{boundary}--\r\n" <>
        "epilogue ignored"

    assert {:ok, [part]} =
             Multipart.parse("multipart/form-data; boundary=#{boundary}", body)

    assert part == %{name: "model", filename: nil, content_type: nil, body: "stt"}
  end

  test "rejects missing, non-multipart or boundaryless content types" do
    body = "--boundary--"

    assert Multipart.parse(nil, body) == {:error, :invalid_content_type}
    assert Multipart.parse("application/json", body) == {:error, :invalid_content_type}
    assert Multipart.parse("multipart/form-data", body) == {:error, :invalid_content_type}

    assert Multipart.parse("multipart/form-data; boundary=", body) ==
             {:error, :invalid_content_type}

    assert Multipart.parse(~s(multipart/form-data; boundary=""), body) ==
             {:error, :invalid_content_type}
  end

  test "returns malformed when a part has no header and body separator" do
    boundary = "malformed-boundary"

    body =
      "--#{boundary}\r\n" <>
        ~s(Content-Disposition: form-data; name="model"\r\n) <>
        "--#{boundary}--\r\n"

    assert Multipart.parse("multipart/form-data; boundary=#{boundary}", body) ==
             {:error, :malformed}
  end
end

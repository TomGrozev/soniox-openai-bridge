# API

The bridge serves the OpenAI-compatible subset of Open WebUI's speech and
Realtime APIs. All endpoints live behind the speech listener
(`LISTEN_PORT`, default 8099; see [operations.md](operations.md)). Errors use
the OpenAI shape: `{"error": {"message": ..., "type": "bridge_error"}}`.

## `GET /healthz`

Returns `200` with the body `ok`. Used by the container smoke test and as a
readiness probe.

## `POST /v1/audio/transcriptions`

Accepts a `multipart/form-data` body:

| Field | Required | Meaning |
| --- | --- | --- |
| `file` | yes | Audio to transcribe; an empty part is a `400`. |
| `model` | no | Soniox STT model. Falls back to `SONIOX_STT_MODEL`. A model name containing `async` uses Soniox's async file API (upload, create, poll); anything else uses the realtime WebSocket API. |
| `language` | no | Language hint passed to Soniox. |
| `language_hints` | no | Fallback source of the same hint when `language` is empty. |

Limits and responses:

- Request bodies larger than 25 MiB are rejected with `413` ("transcription
  audio exceeds 25 MB limit") and a `connection: close` header; the body is
  drained first so the response is delivered cleanly.
- On success, `200` with `{"text": "<transcript>"}`.
- `400` for an unreadable body, invalid multipart data, or a missing audio file.
- `502` / `504` when Soniox fails or times out; these are recorded as upstream
  errors in [metrics](operations.md#metrics).

The audio format sent to Soniox is derived from the file extension, then the
part's content type, then `auto`.

## `POST /v1/audio/speech`

Accepts a JSON body and streams synthesized audio chunks back
(`chunked` transfer):

| Field | Required | Meaning |
| --- | --- | --- |
| `input` | yes | Non-empty string to synthesize; otherwise `400`. |
| `model` | no | Falls back to `SONIOX_TTS_MODEL`. |
| `voice` | no | Falls back to `SONIOX_TTS_VOICE`. |
| `language` | no | Falls back to `SONIOX_TTS_LANGUAGE`; only the part before the first `-` is used, lowercased. |
| `response_format` | no | One of `mp3`, `wav`, `pcm`, `opus`, `aac`, `flac`. Unknown formats fall back to the configured default (`SONIOX_TTS_AUDIO_FORMAT`, itself falling back to `mp3`). Content types: `audio/mpeg`, `audio/wav`, `audio/L16`, `audio/opus`, `audio/aac`, `audio/flac`. |
| `speed` | no | Number; clamped to 0.7 through 1.3. Omitted for any other type. |

The request body is read fully before synthesis starts; malformed JSON or a
missing `input` returns `400`. Upstream failures produce `502`.

## `GET /v1/audio/models` and `GET /v1/audio/voices`

Return `{"models": [...]}` / `{"voices": [...]}` from the Soniox TTS catalog,
cached for one hour (`TTL` 3,600,000 ms). Voices are the configured TTS
model's voices plus custom voices ready for that model. On upstream failure the
endpoints return `502`.

## `GET /v1/realtime`

A WebSocket upgrade serving Open WebUI's subset of the OpenAI Realtime API,
backed by one Omnio interaction per connection (ADR
[0001](adr/0001-omnio-owns-turn-taking.md), [0003](adr/0003-one-process-per-call.md)).

Refusals, before the upgrade:

- `503` when `SONIOX_OMNIO_API_KEY` is not set (realtime disabled).
- `429` when `SONIOX_OMNIO_MAX_CALLS` calls are already active.

The Omnio model is taken from the `model` query parameter. It defaults to
`omnio-v1`; Open WebUI's OpenAI realtime defaults (`gpt-realtime*`,
`gpt-4o-realtime*`, `gpt-4o-mini-realtime*`) also map to `omnio-v1`, and any
other model name is passed through unchanged to Omnio.

### Client events handled

| Event | Behaviour |
| --- | --- |
| `session.update` | Validated (including 24 kHz PCM16 input/output formats, or `unsupported_audio_format`), then sent to Omnio as an interaction `create`. Accepted once; a second `session.update` gets the error `session_already_configured`. The requested voice is used only when it is one Omnio supports (`Emma`, `Maya`), otherwise the configured `SONIOX_OMNIO_VOICE` applies (logged as a voice fallback). |
| `input_audio_buffer.append` | Base64 PCM16 audio is decoded and forwarded to Omnio in bounded frames; invalid base64 gets the error `invalid_audio`. |
| `conversation.item.create` | A `function_call_output` item completes a pending tool call (see below). A `system` message is Open WebUI's chat snapshot: its text is forwarded as Omnio `state` entries named `chat_context_1` up to `chat_context_32`, each at most 4,000 UTF-8 bytes (longer snapshots are cut). Only changed entries are sent; removed entries are cleared with `nil` content. Other items are ignored, as is `conversation.item.delete`, because the next snapshot replaces the state. |
| `conversation.item.truncate` | Corrects the played position reported to Omnio for that item. |
| `response.cancel` | Cuts the active Omnio output. |
| `response.create` | Acknowledged with an empty `response.created` and `response.done` so Open WebUI can send its next command; Omnio still owns turn-taking (ADR 0001). Its `response.metadata` is copied onto the next Omnio-backed `response.created`, with the latest transcribed `input_item_id` on tool calls. |
| `input_audio_buffer.clear` | Ignored: Omnio has no input-buffer clear operation, so audio already streamed to Omnio can still be finalized after a mute. |
| other events | Ignored, logged at debug level. |

Omnio's spoken outputs map to `response.created`, `response.output_item.added`,
`response.output_audio_transcript.delta`/`.done`, `response.output_audio.delta`/`.done`,
`response.output_item.done` and `response.done`, using bridge-generated IDs.
Omnio's user speech events map to `input_audio_buffer.speech_started`,
`input_audio_buffer.speech_stopped`, `input_audio_buffer.committed` and
`conversation.item.input_audio_transcription.completed`. An empty `user_hearing`
after speech started (Omnio retracting its transcript) emits `speech_stopped`,
`committed` and a completed transcription with an empty transcript, so Open
WebUI clears its speaking state and playback gate.

### Tools

Tools declared in `session.update` pass through to Omnio with a
`timeout_seconds` injected from `SONIOX_OMNIO_TOOL_TIMEOUT_S` (default 600).
A `tool_call` from Omnio is surfaced to the client as a `response.created`
plus `response.output_item.added` (a `function_call` item), argument
`delta`/`done` events and `response.output_item.done`. The client answers
with `conversation.item.create` carrying `function_call_output`. Answers too
large for Omnio's 65,536-byte `tool_result` limit are cut with a note
(the **answer cut** in [GLOSSARY.md](../GLOSSARY.md)). A tool call that times
out or is cancelled by Omnio produces a `response.done` event with status
`cancelled`; a completed one produces `response.done` with status `completed`.

### Limits and errors

| Limit | Value |
| --- | --- |
| Instructions plus tools length | 32,000 characters (instructions length plus JSON-encoded tools length); exceeding gives `session_too_large` and ends the call. |
| Audio format | 24 kHz PCM16 in and out (48,000 bytes per second for playback estimation). |
| Maximum call duration | 7,200,000 ms (2 hours); the call ends at the deadline with a `max_call_duration` error. |
| Concurrent calls | `SONIOX_OMNIO_MAX_CALLS` (default 2). |

Client-side problems (`invalid_json`, `invalid_audio`, `invalid_truncate`,
`invalid_tool_output`, ...) produce a `type: "error"` event and the call
continues. Omnio connection or send failures end the call with errors such as
`omnio_connect_failed` and `omnio_send_failed`.

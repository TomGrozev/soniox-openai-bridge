# Configuration

The bridge reads its configuration from environment variables once at boot,
in `config/runtime.exs`, through `SonioxOpenaiBridge.Config.load!/1`. If any
variable is missing or invalid, the application fails to start with an error
message naming the offending variable. String values are used as given;
whitespace-only values count as empty. Changes require a restart.

## Required variables

| Variable | Description |
| --- | --- |
| `SONIOX_API_KEY` | Soniox API key, used for STT and TTS. Whitespace-only counts as missing. |

## Optional variables

| Variable | Default | Validation | Description |
| --- | --- | --- | --- |
| `SONIOX_REGION` | `us` | `us`, `eu` or `jp` | Selects the Soniox region and its base URLs (see below). |
| `SONIOX_OMNIO_BASE_URL` | `wss://interactions-rt.soniox.com/v1/interactions-websocket` | must be a `ws://` or `wss://` URL with a host | Omnio interactions endpoint. |
| `SONIOX_OMNIO_API_KEY` | unset | must not be empty when set | Omnio API key. When unset, the `/v1/realtime` endpoint is disabled and answers `503`. |
| `SONIOX_OMNIO_VOICE` | `Emma` | non-empty | Default Omnio voice; a client-requested voice is used only when valid (see [api.md](api.md)). |
| `SONIOX_OMNIO_TOOL_TIMEOUT_S` | `600` | positive integer | Timeout, in seconds, injected into each tool Omnio may call. |
| `SONIOX_OMNIO_MAX_CALLS` | `2` | positive integer | Maximum concurrent Realtime calls; further upgrades get `429`. |
| `SONIOX_TTS_MAX_STREAMS` | `3` | positive integer | Maximum concurrent TTS synthesis streams; later callers wait in FIFO order. Up to five streams share one WebSocket connection. |
| `SONIOX_STT_MODEL` | `stt-rt-v6` | non-empty | Model used when a transcription request names none. |
| `SONIOX_TTS_MODEL` | `tts-rt-v2` | non-empty | Model used when a speech request names none. |
| `SONIOX_TTS_VOICE` | `Emma` | non-empty | Voice used when a speech request names none. |
| `SONIOX_TTS_LANGUAGE` | `en` | non-empty | Language used when a speech request names none. |
| `SONIOX_TTS_AUDIO_FORMAT` | `mp3` | non-empty | Format used when a speech request names none. |
| `SONIOX_LOG_LEVEL` | `info` | a standard logger level (`emergency` ... `debug`) | Log level for the default handler. |
| `SONIOX_METRICS_PORT` | `9568` | integer 1 to 65535 | Port for the metrics listener. |
| `LISTEN_PORT` | `8099` | integer 1 to 65535 | Port for the speech listener. |

## Region base URLs

`SONIOX_REGION` derives two fixed base URLs; they cannot be overridden
individually (only the Omnio URL can):

| Region | STT / async base URL | TTS base URL |
| --- | --- | --- |
| `us` | `https://api.soniox.com` | `wss://tts-rt.soniox.com` |
| `eu` | `https://api.eu.soniox.com` | `wss://tts-rt.eu.soniox.com` |
| `jp` | `https://api.jp.soniox.com` | `wss://tts-rt.jp.soniox.com` |

## Omnio is optional

The Realtime endpoint needs `SONIOX_OMNIO_API_KEY`. Without it the bridge
still serves transcription, speech and the catalog endpoints, refuses
`/v1/realtime` with `503` ("realtime is disabled"), and does not start the
call registry that enforces the call cap.

## Fixed application settings

These are compiled into `config/config.exs` and are not environment
configurable:

| Setting | Value | Meaning |
| --- | --- | --- |
| `position_interval_ms` | `250` | How often playback position is reported to Omnio. |
| `max_call_duration_ms` | `7_200_000` (2 hours) | Maximum Realtime call length. |
| `tts_retry_delays_ms` | `[500, 1000, 2000, 4000]` | Backoff when the TTS pool is at its stream limit. |
| `tts_stream_timeout_ms` | `180_000` | Maximum wait for a TTS synthesis stream. |
| `tts_keepalive_interval_ms` | `25_000` | Keepalive interval on warm TTS connections. |

## Example

```sh
export SONIOX_API_KEY="sk-..."
export SONIOX_REGION="us"
export SONIOX_OMNIO_API_KEY="sk-..."   # enables /v1/realtime
export LISTEN_PORT="8099"

mix run --no-halt
```

With Omnio configured, a Realtime URL looks like
`ws://localhost:8099/v1/realtime?model=omnio-v1`. Open WebUI's default OpenAI
realtime model names (`gpt-realtime*`, `gpt-4o-realtime*`,
`gpt-4o-mini-realtime*`) also map to `omnio-v1`, so Open WebUI can keep its
default model parameter; see [api.md](api.md#get-v1realtime).

# Soniox OpenAI bridge

An Elixir bridge that serves Open WebUI's OpenAI-compatible speech endpoints and
Realtime API from Soniox. Open WebUI talks ordinary OpenAI HTTP and WebSocket;
the bridge translates to Soniox STT, Soniox TTS and the Omnio speech-to-speech
agent service.

## Endpoints

| Endpoint | Purpose |
| --- | --- |
| `GET /healthz` | Liveness probe; returns `ok`. |
| `POST /v1/audio/transcriptions` | Multipart audio upload, returns a transcript. |
| `POST /v1/audio/speech` | Streams synthesized speech from a JSON request. |
| `GET /v1/audio/models` | Soniox TTS models (cached one hour). |
| `GET /v1/audio/voices` | Soniox TTS voices (cached one hour). |
| `GET /v1/realtime` | OpenAI Realtime WebSocket subset, backed by Omnio. |

See [docs/api.md](docs/api.md) for request and response details.

## Architecture

Each HTTP request is translated one-to-one to a Soniox call: transcriptions go
to Soniox STT, speech to the Soniox TTS pool of warm WebSocket connections, and
each `/v1/realtime` WebSocket becomes one Omnio interaction owned by a single
process (see [docs/adr/0001-omnio-owns-turn-taking.md](docs/adr/0001-omnio-owns-turn-taking.md)
and [docs/adr/0003-one-process-per-call.md](docs/adr/0003-one-process-per-call.md)).
Configuration is read from environment variables at boot and validated there
(see [docs/configuration.md](docs/configuration.md)).

## Quick start with the container image

The bridge ships as a hardened container image, `ghcr.io/tomgrozev/soniox-openai-bridge`,
built from the release pipeline described in [docs/releasing.md](docs/releasing.md).
It runs as a non-root user with a read-only root filesystem and expects `/tmp`
as a writable tmpfs. The speech listener binds `127.0.0.1:8099` inside the
container, so use host networking (Linux) or a shared network namespace, such
as a Kubernetes pod sidecar:

```sh
docker run --rm --read-only --tmpfs /tmp --cap-drop=ALL --network host \
  -e SONIOX_API_KEY=sk-... \
  ghcr.io/tomgrozev/soniox-openai-bridge
```

`SONIOX_API_KEY` is the only required variable; it enables transcription and
speech. Setting `SONIOX_OMNIO_API_KEY` additionally enables the Realtime
endpoint. All variables, defaults and validation rules are listed in
[docs/configuration.md](docs/configuration.md); runtime details (ports, logs,
metrics) in [docs/operations.md](docs/operations.md).

## Open WebUI integration

Point Open WebUI's audio settings at the bridge's OpenAI-compatible endpoints:

- **STT base URL**: `http://<bridge>/v1` (uses `/audio/transcriptions`).
- **TTS base URL**: `http://<bridge>/v1` (uses `/audio/speech`).
- **Realtime**: a WebSocket URL of `ws://<bridge>/v1/realtime?model=<omnio model>`.

Model, voice and language can be set per request or defaulted through the
environment (see [docs/configuration.md](docs/configuration.md)).

## Development

```sh
mix deps.get
mix precommit   # audit, compile, format, credo, xref, tests
mix test
```

## Documentation index

- [docs/api.md](docs/api.md): endpoints, request/response formats and limits.
- [docs/configuration.md](docs/configuration.md): environment variables and validation.
- [docs/operations.md](docs/operations.md): image internals, logging, metrics.
- [docs/releasing.md](docs/releasing.md): image pipeline, tags and releases.
- [docs/adr/](docs/adr/): architecture decision records.
- [GLOSSARY.md](GLOSSARY.md): project vocabulary.

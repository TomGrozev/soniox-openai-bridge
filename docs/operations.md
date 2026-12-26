# Operations

## The image

The bridge ships as a hardened container image built from `Dockerfile` and
`docker-bake.hcl` (see [releasing.md](releasing.md) for how it is built and
published):

- Base: Chainguard's Wolfi (`cgr.dev/chainguard/wolfi-base`), with tini as
  PID 1 (`/usr/bin/tini -- /app/entrypoint.sh`).
- Runs as non-root user `65532:65532`; designed for a read-only root
  filesystem, all capabilities dropped.
- All ephemeral state lives under `/tmp`, which the operator must mount as a
  writable tmpfs: `RELEASE_TMP=/tmp/bedrock/tmp`, `HOME=/tmp/bedrock/home`,
  `ERL_CRASH_DUMP=/tmp/bedrock/erl_crash.dump`.
- Runs the Elixir release `/app/bin/soniox_openai_bridge start` with
  `RELEASE_DISTRIBUTION=none` (single node, no Erlang distribution).

### Listeners

| Listener | Bind address | Purpose |
| --- | --- | --- |
| Speech | `127.0.0.1:8099` (`LISTEN_PORT`) | `GET /healthz`, the `/v1/audio/*` endpoints and `GET /v1/realtime`. |
| Metrics | `0.0.0.0:9568` (`SONIOX_METRICS_PORT`) | `GET /metrics` (Prometheus format). |

The speech listener binds to loopback inside the container, so a plain
`-p 8099:8099` mapping cannot reach it from the host. Run the client in the
same network namespace (for example a Kubernetes pod sidecar or
`docker run --network container:<bridge>`) or under host networking.

### Running

```sh
docker run --rm --read-only --tmpfs /tmp --cap-drop=ALL \
  -e SONIOX_API_KEY=sk-... \
  -e SONIOX_OMNIO_API_KEY=sk-... \
  --network host \
  ghcr.io/tomgrozev/soniox-openai-bridge
```

The container starts successfully only when the environment passes
[configuration](configuration.md) validation; an invalid value stops the
container immediately.

## Logs

The default logger handler emits one JSON object per line with `time`
(ISO 8601), `level`, `message` and `metadata`. Application metadata such as
`call_id`, `endpoint`, `model`, `duration_ms` and `status` is nested under
`metadata`; OTP bookkeeping keys and request credentials (`conn`, `plug`,
`websock`, `crash_reason`) are dropped. Crash reports are reduced to a label,
the exception module and stack locations; struct values render as their module
name only. No API keys or audio content are logged.

## Metrics

Exposed at `GET /metrics` on the metrics listener, separate from the speech
listener so Prometheus scrapes never share the speech port.

| Metric family | Labels | Type |
| --- | --- | --- |
| `soniox_openai_bridge_requests_total` | `endpoint`, `status` | counter |
| `soniox_openai_bridge_request_duration_seconds` | `endpoint`, `status` | histogram |
| `soniox_openai_bridge_upstream_errors_total` | `service`, `kind` | counter |
| `soniox_openai_bridge_tts_stream_limit_retries_total` | none | counter |
| `soniox_openai_bridge_active_calls` | none | gauge |
| `soniox_openai_bridge_rejected_calls_total` | none | counter |
| `soniox_openai_bridge_call_duration_seconds` | none | histogram |
| `soniox_openai_bridge_calls_total` | `reason` | counter |
| `soniox_openai_bridge_tool_calls_total` | none | counter |
| `soniox_openai_bridge_tool_call_duration_seconds` | none | histogram |
| `soniox_openai_bridge_beam_memory_bytes` | none | gauge (last value) |
| `soniox_openai_bridge_beam_run_queue_length` | none | gauge (last value) |

Label keys are restricted to `endpoint`, `status`, `service`, `kind` and
`reason`; no call, user or voice identifiers are recorded. Histogram buckets
cover HTTP requests (5 ms to 10 s), calls (0.1 s to 7200 s) and tool calls
(50 ms to 600 s).

## Supervision

The application supervisor uses `rest_for_one`: Finch, the metrics reporter,
the TTS pool, the task supervisor, the call registry (only when Omnio is
configured) and the two Bandit listeners. A crash restarts everything after
the failed child, keeping the call cap in step with the listener.

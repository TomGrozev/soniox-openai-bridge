# Open WebUI v0.14.3 Realtime call mode: wire protocol

Primary sources are the `open-webui/open-webui` sources at tag
[`v0.14.3`](https://github.com/open-webui/open-webui/tree/v0.14.3), the deployed
version in g-house.

## Version deployed in g-house

- `the-g-house` pins Helm chart `open-webui` `19.3.0`
  (`k8s/apps/home/open-webui/app/helmrelease.yaml`). The chart's `appVersion` is
  `0.14.3` ([Chart.yaml](https://github.com/open-webui/helm-charts/blob/open-webui-19.3.0/charts/open-webui/Chart.yaml)).
- The pod and its sidecar both run image `ghcr.io/open-webui/open-webui:v0.14.3`
  (`k8s/apps/home/open-webui/overlays/prod/values.yaml`).
- **v0.14.3 has Realtime call mode.** It is implemented in
  [`backend/open_webui/routers/audio/realtime.py`](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py),
  [`src/lib/utils/realtime.ts`](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts),
  [`src/lib/utils/realtime-audio.js`](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime-audio.js),
  and the call UI (`CallPanel.svelte`, `CallOverlay/BridgeCallOverlay.svelte`).
- The deployed prod values do not set any `AUDIO_REALTIME_*` variable, so Realtime
  mode is off by default (`config.py` default `AUDIO_REALTIME_ENABLED=False`).

## Two-hop connection

### Hop 1: browser to Open WebUI backend (WebSocket)

- The browser opens `new WebSocket(url)` where `url = new URL(`${AUDIO_API_BASE_URL}/realtime`, location.href)`
  with `http`→`ws`, `https`→`wss`
  ([realtime.ts#L162-L164](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L162-L164)).
- `AUDIO_API_BASE_URL` is `${WEBUI_BASE_URL}/api/v1/audio`
  ([constants.ts#L15](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/constants.ts#L15)),
  so the browser URL is **`<webui-origin>/api/v1/audio/realtime`** (no query string).
- The backend mounts `audio.router` at `/api/v1/audio`
  ([main.py#L805](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/main.py#L805))
  and `audio.router` includes `realtime.router`
  ([routers/audio/__init__.py#L58-L69](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/__init__.py#L58-L69)).
- The first browser frame must be JSON, at most 8192 bytes, within 10 s:
  `{ "type": "auth", "token"?: string, "chat_id"?: string, "model_id": string, "machine_id"?: string }`
  ([realtime.ts#L171-L177](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L171-L177),
  [realtime.py#L363-L433](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L363-L433)).
  The backend authenticates the token (or session cookie), checks `audio.realtime.enabled`,
  admin or `chat.call` permission, chat ownership, selected chat model/agent and model access,
  then requires a configured model, voice and transcription model.
- `model_id` may be a normal chat model or an agent model prefixed `agent:`.
  Voice is `model.meta.voice.voice` when set, else `audio.realtime.voice`; model is
  `audio.realtime.model`.

### Hop 2: Open WebUI backend to Realtime provider (WebSocket)

- Config `audio.realtime.provider` must be `openai` or `azure`; `auth_type` must be
  `api_key` or `microsoft_entra_id` (Entra only with Azure)
  ([realtime.py#L313-L361](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L313-L361)).
- URL is built from `audio.realtime.openai.api_base_url`: scheme `https`→`wss` (else `ws`),
  same host/netloc, `path.rstrip('/') + '/realtime'`, query `model=<urlencoded audio.realtime.model>`.
  So it connects to **`<base>/realtime?model=<model>`**; base URL may not contain
  credentials, query or fragment.
- Headers: `Authorization: Bearer <audio.realtime.openai.api_key>` for provider
  `openai`; `api-key: <key>` for `azure`; or `Authorization: Bearer <Entra token>`.
- aiohttp connection options: `heartbeat=20`, `max_msg_size=512*1024` bytes
  ([realtime.py#L455-L465](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L455-L465)).
- The first event from the provider must be `type: "session.created"`. The backend then
  sends `session.update` and requires the next provider event to be `type: "session.updated"`
  ([realtime.py#L470-L512](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L470-L512)).
  Any other event closes the call.
- After `session.updated` the backend sends the browser
  `{"type":"bridge.ready","model":<voice model>,"voice":<voice>,"sample_rate":24000}`.
  The browser rejects a sample rate other than 24000
  ([realtime.py#L513](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L513),
  [realtime.ts#L358-L365](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L358-L365)).

## `session.update` sent by the backend

The browser never sends `session.update`; the backend sends this once, immediately after
`session.created` ([realtime.py#L481-L509](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L481-L509)):

```json
{
  "type": "session.update",
  "session": {
    "type": "realtime",
    "output_modalities": ["audio"],
    "instructions": "<audio.realtime.prompt_template or DEFAULT_REALTIME_CALL_PROMPT_TEMPLATE> + <AVATAR_CALL_INSTRUCTIONS if model has gestures>",
    "audio": {
      "input": {
        "format": { "type": "audio/pcm", "rate": 24000 },
        "transcription": { "model": "<audio.realtime.transcription_model>" },
        "turn_detection": {
          "type": "server_vad",
          "interrupt_response": false,
          "create_response": false
        },
        "...keys spread from audio.realtime.input_params (optional JSON object)"
      },
      "output": {
        "format": { "type": "audio/pcm", "rate": 24000 },
        "voice": "<model voice override or audio.realtime.voice>"
      }
    },
    "tools": [CHAT_TOOL, "...play_animation tool if the model has gestures"],
    "tool_choice": "auto"
  }
}
```

- `interrupt_response: false` is explicitly noted in a comment: the client pauses its own
  playback on speech start; the provider must not auto-interrupt/finish responses.
- `create_response: false` means the provider performs VAD and transcription but **does
  not create a response** when speech ends. Open WebUI sends a separate `response.create`
  after saving the transcript (`bridge.respond` flow below).
- `audio.realtime.input_params` is any JSON object read from `AUDIO_REALTIME_INPUT_PARAMS`
  and merged into `audio.input`; it can add/override fields such as noise reduction
  ([config.py#L1696-L1702](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/config.py#L1696-L1702),
  CHANGELOG v0.14.3 mentions `AUDIO_REALTIME_INPUT_PARAMS` for example noise reduction).
- The instructions are `audio.realtime.prompt_template` (env `REALTIME_CALL_PROMPT_TEMPLATE`)
  or `DEFAULT_REALTIME_CALL_PROMPT_TEMPLATE`
  ([config.py#L2632-L2650](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/config.py#L2632-L2650)).
  `AVATAR_CALL_INSTRUCTIONS` is appended only when `protocol.animation_tools` is non-empty
  ([realtime.py#L55-L59](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L55-L59)).

## Tool definitions

### `generate_chat_completion`

Defined as `CHAT_TOOL` ([realtime.py#L38-L53](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L38-L53)):

```json
{
  "type": "function",
  "name": "generate_chat_completion",
  "description": "Handle substantive questions and tasks using the selected chat model, conversation history, and configured tools. Use when new reasoning, information, or actions are needed. Always use for questions about chat tools, capabilities, permissions, or model identity unless a previous function result already answers them. Do not use for small talk, acknowledgments, call status, clarification, repeating or rephrasing an available answer, or duplicating pending or completed work.",
  "parameters": {
    "type": "object",
    "properties": { "request": { "type": "string" } },
    "required": ["request"],
    "additionalProperties": false
  }
}
```

Backend validation when the provider emits a completed `function_call` named
`generate_chat_completion` ([realtime.py#L108-L120](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L108-L120)):

- `arguments` must parse as JSON object with exactly the key `request`, whose value is a
  string with `0 < len(request.strip()) <= 32000`; otherwise the call is closed as fatal.
- Any other function name is fatal (`Unexpected voice function`).

### `play_animation`

Only present when the selected model has `meta.voice_avatar.gestures`
(`avatar_animation_tools`, [voice_avatar.py#L14-L36](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/utils/voice_avatar.py#L14-L36)):

```json
{
  "type": "function",
  "name": "play_animation",
  "description": "Perform one configured gesture. ... Available gestures: <JSON array of {name, description}>",
  "parameters": {
    "type": "object",
    "properties": { "name": { "type": "string", "enum": ["<gesture names>"] } },
    "required": ["name"],
    "additionalProperties": false
  }
}
```

- The backend does not close the call for a bad `play_animation` call. It parses the
  arguments, requires exactly `{"name": <configured gesture>}` after JSON parse, adds
  `"animation_valid": true|false` to the upstream `response.output_item.done` event before
  forwarding it to the browser, and records the animation call
  ([realtime.py#L94-L107](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L94-L107)).
- The browser plays the gesture (if a player is available) and replies
  `bridge.animation.result {call_id, status}` with one of `started|busy|unavailable|cancelled`;
  the backend turns that into a `function_call_output` upstream
  ([realtime.ts#L465-L489](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L465-L489),
  [realtime.py#L209-L231](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L209-L231)).

## Browser ⇄ Open WebUI backend custom protocol

### Browser commands (strict key sets, validated in `CallProtocol.command`)

Source: [realtime.py#L131-L311](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L131-L311).

- `{type:"input_audio_buffer.append", audio:<base64 PCM16LE>}`: decoded audio must be
  non-empty, even byte length, and `<= 48000` bytes (1 s at 24 kHz mono 16-bit).
- `{type:"input_audio_buffer.commit"}`, `{type:"input_audio_buffer.clear"}`: forwarded.
  The browser sends `clear` on mute; it does not send `commit`.
- `{type:"response.cancel", response_id}`: `response_id` must be a response the provider
  previously announced with `response.created`.
- `{type:"conversation.item.truncate", item_id, content_index, audio_end_ms}`:
  `audio_end_ms` must be an int with `0 <= audio_end_ms <= samples*1000//24000`, where
  `samples` is the count of PCM16 samples the provider sent for that
  `(item_id, content_index)` in `response.output_audio.delta`. Unknown item/out-of-range
  produces non-fatal `bridge.error` and is not forwarded upstream.
- `{type:"bridge.context", messages}`: browser sends a snapshot up to 100 messages,
  each `{role: "user"|"assistant", content: string <= 32000}`, total content <= 64000
  chars. Backend replaces the previous snapshot by sending upstream
  `conversation.item.delete` for the previous `chat_context_N` then
  `conversation.item.create` of a system message with `input_text` containing that
  snapshot as JSON.
- `{type:"bridge.animation.result", call_id, status}`: status in
  `started|busy|unavailable|cancelled`.
- `{type:"bridge.animation.respond", response_id}`: only after that response is finished
  and all its animation results are back; backend sends a new `response.create`
  (metadata keeps only `input_item_id`/`call_id`; `tools` is `[]` if metadata has
  `call_id`, else `[CHAT_TOOL]`; `tool_choice` `auto` if tools else `none`).
- `{type:"bridge.result", call_id, status, answer}`: status in
  `completed|failed|cancelled|deferred`, answer string <= 100000; backend sends upstream
  `conversation.item.create` with a `function_call_output` item whose `output` is a
  JSON string `{"status": ..., "answer": ...}`.
- `{type:"bridge.respond", item_id}`: item must have a non-empty completed transcription
  and not already answered; backend sends upstream
  `response.create` with `response.metadata = {input_item_id: item_id}`.
- `{type:"bridge.respond", call_id}`: after `bridge.result`; backend sends upstream
  `response.create` with `tools` = `[]` on failed result else the animation tools,
  `tool_choice` `auto`/`none` accordingly, optional failure `instructions`, and
  `response.metadata = {call_id}`.
- `{type:"bridge.status", status}`: status in `working|approval|deferred`; backend sends
  upstream `response.create` with
  `{conversation:"none", input:[], tools:[], tool_choice:"none", instructions:<short status sentence>, metadata:{status}}`.

`{type:"bridge.ping"}` is handled without upstream traffic and answered with
`{type:"bridge.pong"}`.

### Upstream events the backend understands

`CallProtocol.observe` ([realtime.py#L80-L130](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L80-L130))
and `provider_events` ([realtime.py#L539-L560](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L539-L560)):

| Provider event | Required fields the backend reads | Backend action / browser behavior |
| --- | --- | --- |
| `session.created` | `type` | Must be first event after connect. |
| `session.updated` | `type` | Must be next event after `session.update`. |
| `error` | `error.code` | Only `response_cancel_not_active` is ignored. Any other `error` event closes the call; it is never forwarded to the browser. |
| `response.created` | `response.id`; `response.metadata` optional | Tracked; metadata copied for later `response.create`; forwarded to browser, which maps `metadata.input_item_id`/`metadata.call_id`/`metadata.status`. |
| `response.output_audio.delta` | `response_id`, `item_id`, `content_index`, `delta` (base64 PCM16LE) | Base64 must validate and decode to an even byte count; accumulates `len(pcm)//2` samples per `(item_id, content_index)` for truncate validation; forwarded to browser for playback. |
| `response.output_audio_transcript.delta` / `.done` | `response_id`, `item_id`, `delta` / `transcript` | Forwarded; browser accumulates/saves spoken transcript to chat metadata. |
| `response.output_item.done` | `response_id`, `item.type="function_call"`, `item.status="completed"`, `item.name`, `item.call_id`, `item.arguments` (JSON string) | `generate_chat_completion` validated and recorded; `play_animation` validated and annotated with `animation_valid`; forwarded to browser, which executes the tool. |
| `response.done` | `response.id`, `response.status` | Response marked finished; forwarded; browser finalizes playback/transcript and shows a toast if status is `failed` or `incomplete`. |
| `conversation.item.input_audio_transcription.completed` | `item_id`, `transcript` | Transcript recorded (only non-empty transcripts are accepted for a response); forwarded; browser saves the user message and then sends `bridge.respond {item_id}`. |
| `conversation.item.input_audio_transcription.failed` | `item_id` | Backend immediately sends upstream `conversation.item.delete {item_id}` so the rejected turn disappears from provider history; forwarded; browser shows an error toast and creates no response. |
| `input_audio_buffer.speech_started` | `item_id` | Forwarded; browser marks user speaking and pauses its playback/capture gate. |
| `input_audio_buffer.speech_stopped` | `item_id` | Forwarded; browser clears user-speaking if `item_id` matches the started item. |

- Only events whose `type` starts with `response.`, `conversation.item.` or
  `input_audio_buffer.` are forwarded from provider to browser
  ([realtime.py#L544-L558](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L544-L558)).
- The browser handles exactly the forwarded events above plus the backend-only
  `bridge.ready`, `bridge.error`, `bridge.pong`
  ([realtime.ts#L349-L604](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L349-L604)).
  It uses the GA event names (`response.output_audio.delta`,
  `response.output_audio_transcript.*`, `conversation.item.input_audio_transcription.*`),
  not the older `response.audio.*` names.
- `provider_events` requires every upstream WebSocket frame to be TEXT JSON; anything else
  closes the call.

### Upstream events the backend sends to the provider

Beyond the initial `session.update`, the backend sends:

- `input_audio_buffer.append`, `input_audio_buffer.commit`, `input_audio_buffer.clear`
  (approved browser events).
- `response.cancel {type, response_id}`.
- `conversation.item.truncate {type, item_id, content_index, audio_end_ms}`.
- `conversation.item.delete {type, item_id}` (rejected transcription or old context snapshot).
- `conversation.item.create` with either:
  - `item: {type:"function_call_output", call_id, output:<JSON string>}`: outputs are
    `{"status":..., "answer":...}` for `generate_chat_completion` or
    `{"status":..., "effect":...}` for animation results; or
  - `item: {id:"chat_context_N", type:"message", role:"system", content:[{type:"input_text", text:"Current chat snapshot ..."}]}`.
- `response.create {type, response: {...}}`: the `response` object can contain
  `metadata`, `tools`, `tool_choice`, `instructions`, and for status prompts also
  `conversation: "none"` and `input: []`.

## Audio format

- Everything is **24 kHz, mono, signed 16-bit little-endian PCM**. Both session formats are
  `{"type":"audio/pcm","rate":24000}`.
- Browser capture: `AudioContext({sampleRate: 24000})`; the browser refuses to start if the
  context is not 24000 or AudioWorklet is unavailable
  ([realtime.ts#L138-L143](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L138-L143)).
  `getUserMedia` asks for mono with `echoCancellation` and `noiseSuppression` enabled.
- The AudioWorklet gathers 960 Float32 samples per chunk, converts each to Int16 LE
  (`value * 32768` for negatives else `value * 32767`), producing 1920-byte chunks
  (40 ms at 24 kHz), and posts them to the main thread as `input_audio_buffer.append`
  base64 ([realtime-audio.js#L61-L76](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime-audio.js#L61-L76)).
  The client fails the call if WebSocket `bufferedAmount > 64000` (one second behind).
- Output: provider `response.output_audio.delta` base64 is decoded to Int16 LE, divided by
  32768 into Float32, and queued for 24 kHz playback. Odd byte counts are rejected by both
  backend and browser
  ([realtime.ts#L431-L453](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L431-L453),
  [realtime.py#L121-L126](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L121-L126)).
- On interruption, the browser sends upstream `conversation.item.truncate` with
  `audio_end_ms = max(0, floor(rendered_samples/24 - (baseLatency + outputLatency)*1000))`
  for rendered audio, and `audio_end_ms: 0` for items queued but never rendered
  ([realtime.ts#L222-L266](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts#L222-L266)).
  The backend validates that against the samples the provider actually sent.

## Transcription and turn-taking settings

- Provider transcription model in `session.update` is `audio.realtime.transcription_model`
  (default `gpt-transcribe`; env `AUDIO_REALTIME_TRANSCRIPTION_MODEL`)
  ([config.py#L1695](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/config.py#L1695)).
  The backend refuses to start a call if it is unset.
- VAD settings are provider `server_vad` with `interrupt_response: false` and
  `create_response: false`. The provider must therefore emit
  `input_audio_buffer.speech_started`/`speech_stopped` and
  `conversation.item.input_audio_transcription.completed`/`failed` itself, and must only
  generate when given a `response.create`.
- The browser treats `speech_started.item_id` as the current speech item; transcript
  events for other item IDs do not clear it. On a non-empty completed transcript it stops
  any current playback/response, saves the user message to chat, then sends
  `bridge.respond {item_id}`; the backend turns that into
  `response.create {response:{metadata:{input_item_id:item_id}}}`.
- The resulting response's `response.created.response.metadata.input_item_id` is how the
  browser associates a `generate_chat_completion` call with its transcribed input; the
  provider must echo the metadata supplied in `response.create` back on `response.created`
  (the backend stores `event['response'].get('metadata')`).
- Empty transcripts do not produce a response. A failed transcription produces an error
  toast and the backend deletes the provider-side conversation item.
- `response.output_item.done` with `play_animation` is forwarded only after the backend
  adds `animation_valid`; the browser requires `animation_valid !== false`.

## Error handling

### Backend (`realtime.py`)

- All validation/transport errors are turned into a browser-facing
  `{"type":"bridge.error","message":...}` and the call is closed
  ([realtime.py#L579-L601](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/routers/audio/realtime.py#L579-L601)).
  Safe messages come from its own `ValueError`s; other exceptions are mapped to
  `Voice connection failed`, `Voice connection timed out`, or
  `Voice provider connection closed`. Provider error text is never shown/stringified.
- Handshake errors: provider HTTP 401/403 →
  `Realtime provider authentication rejected. Check the credentials and access.`;
  HTTP 404 → `Realtime endpoint not found. Check the API base URL and deployment name.`
- Timeout budget: 30 s total for connect + handshake; 15 s for `ws_connect`; 10 s for the
  browser auth frame; 5 s per upstream send.
- The only non-fatal browser error is an invalid `conversation.item.truncate` command:
  `{"type":"bridge.error","message":"Invalid audio truncation request","fatal":false}`.
- Connection/auth revalidation every 60 s (up to 60 iterations, one hour), checking the
  user is still valid, Realtime still enabled, and `chat.call` permission; failure closes
  the call with `Call session expired. Start a new call.`
- Protocol safety limits: every event <= 512 KiB; at most 4096 transcripts/responses/
  audio items/function calls; `input_audio_buffer.append` <= 48000 bytes; history <= 100
  messages, <= 64000 chars total; function answers <= 100000 chars.
- The backend ignores provider `error` events only when `error.code` is
  `response_cancel_not_active` (server VAD may finish cancellation before an explicit
  `response.cancel` arrives). Any other provider `error` event closes the call with
  `Voice provider rejected a request`.

### Browser (`realtime.ts`)

- Fatal conditions end the call and show `bridge.error` (or local error): WebSocket
  error/close, malformed server JSON, wrong `sample_rate`, >45 s to connect, >45 s without
  `bridge.pong` (the browser sends `bridge.ping` every 10 s), microphone >1 s behind,
  invalid PCM, unknown/invalid function arguments, failure to save messages, backend
  cancellation not confirmed within 15 s
  ([realtime.ts](https://github.com/open-webui/open-webui/blob/v0.14.3/src/lib/utils/realtime.ts)).
- Non-fatal toasts: `bridge.error` with `fatal:false`, transcription failure, response
  status `failed`/`incomplete`, and toast-only errors from `saveSpeech`/voice metadata.

## Config keys read by the backend (`config.py`, v0.14.3)

Env var → config key defaults ([config.py#L1688-L1702](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/config.py#L1688-L1702),
[config.py#L3407-L3416](https://github.com/open-webui/open-webui/blob/v0.14.3/backend/open_webui/config.py#L3407-L3416)):

| Config key | Env var | Default |
| --- | --- | --- |
| `audio.realtime.enabled` | `AUDIO_REALTIME_ENABLED` | `false` |
| `audio.realtime.provider` | `AUDIO_REALTIME_PROVIDER` | `openai` |
| `audio.realtime.auth_type` | `AUDIO_REALTIME_AUTH_TYPE` | `api_key` |
| `audio.realtime.openai.api_base_url` | `AUDIO_REALTIME_OPENAI_API_BASE_URL` | `https://api.openai.com/v1` |
| `audio.realtime.openai.api_key` | `AUDIO_REALTIME_OPENAI_API_KEY` | empty |
| `audio.realtime.model` | `AUDIO_REALTIME_MODEL` | `gpt-realtime-2.1-mini` |
| `audio.realtime.voice` | `AUDIO_REALTIME_VOICE` | `marin` |
| `audio.realtime.transcription_model` | `AUDIO_REALTIME_TRANSCRIPTION_MODEL` | `gpt-transcribe` |
| `audio.realtime.input_params` | `AUDIO_REALTIME_INPUT_PARAMS` (JSON object) | unset |
| `audio.realtime.prompt_template` | `REALTIME_CALL_PROMPT_TEMPLATE` | `DEFAULT_REALTIME_CALL_PROMPT_TEMPLATE` |

The provider must in particular implement the OpenAI Realtime GA event schema used above:
`session.created`/`session.updated`, `response.created`/`response.output_audio.delta`/
`response.output_audio_transcript.*`/`response.output_item.done`/`response.done`,
`conversation.item.input_audio_transcription.*`, `input_audio_buffer.speech_started`/
`speech_stopped`, accept `conversation.item.create` (`function_call_output` and system
message items), `conversation.item.delete`, `conversation.item.truncate`,
`response.cancel`, `response.create` (including `tools`/`tool_choice`/`metadata`/
`instructions` overrides), and `input_audio_buffer.*`.

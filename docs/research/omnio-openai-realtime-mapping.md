# Omnio Interactions WebSocket ↔ OpenAI Realtime events

Research for [issue #3](https://github.com/TomGrozev/soniox-openai-bridge/issues/3). Facts only; no design decisions.

## Primary sources

Soniox:

- [Interactions WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api) (read in full, 1117 lines)
- [Connecting](https://docs.soniox.com/omnio/connecting)
- [Live conversation](https://docs.soniox.com/omnio/conversation)
- [Playback & interruptions](https://docs.soniox.com/omnio/playback-and-interruptions)
- [Tools](https://docs.soniox.com/omnio/tools)
- [Audio formats](https://docs.soniox.com/omnio/audio-formats)
- [Limits & quotas](https://docs.soniox.com/omnio/limits-and-quotas)
- [Models](https://docs.soniox.com/omnio/models)
- [Voices](https://docs.soniox.com/omnio/voices)
- [Resuming](https://docs.soniox.com/omnio/resume)
- [Managing interactions](https://docs.soniox.com/omnio/managing-interactions)
- [Error handling](https://docs.soniox.com/omnio/error-handling)
- [Events](https://docs.soniox.com/omnio/events)
- [Create interaction](https://docs.soniox.com/api-reference/interactions/create_interaction)
- [Data residency](https://docs.soniox.com/data-residency) and [Projects and regions](https://docs.soniox.com/console/projects)
- [Errors reference](https://docs.soniox.com/api-reference/errors)

OpenAI:

- [Realtime client events](https://developers.openai.com/api/reference/resources/realtime/client-events)
- [Realtime server events](https://developers.openai.com/api/reference/resources/realtime/server-events)
- [Realtime conversations guide](https://developers.openai.com/api/docs/guides/realtime-conversations)

## Shape of the two protocols

Omnio is a speech-to-speech agent model (`omnio-v1`), not an STT + LLM + TTS pipeline exposed to the client. The server owns turn-taking, decides when to speak, can speak without new input (follow-ups, time awareness), can speak while the user is still talking, and calls tools in the background without pausing the conversation ([Live conversation](https://docs.soniox.com/omnio/conversation), [Tools](https://docs.soniox.com/omnio/tools), [WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api)).

OpenAI Realtime is a stateful session with an input audio buffer, a Conversation of Items, and model Responses. The client drives inference with `response.create` or VAD auto-response; server events carry item IDs and response IDs ([Realtime conversations](https://developers.openai.com/api/docs/guides/realtime-conversations)).

Consequences visible throughout the mapping:

- Omnio has no `session.created`/`session.updated` separate from the connection handshake; `interaction_ready` is the first message and carries the effective audio formats.
- Configuration is set once in `create`/`resume`; it cannot be updated mid-interaction. On `resume` only `opening`, `timezone`, `typing_enabled`, `speed`, `user_events_enabled`, `system_events_enabled`, `max_duration_ms`, `client_reference_id`, `connect_timeout_ms`, and `initial_state` can be set; model, instructions, voice, recognition context, tools, languages, and audio formats are inherited and cannot be changed ([Resuming](https://docs.soniox.com/omnio/resume)).
- Omnio has no client-side Conversation item store: no item IDs, no `conversation.item.create`/`retrieve`/`delete`, no `response.create`/`cancel`. Outputs are numbered by `output_index`; the client cannot request a response or cancel one directly (only `stop_agent_output`, which stops playback without triggering a response) ([WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api)).
- Multiple Omnio outputs can be queued and played back-to-back; a new `agent_output_start` may arrive while the previous output is still playing ([WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api#agent_output_start)).

### Connection and authentication

| | Omnio | OpenAI Realtime |
|---|---|---|
| Endpoint | `wss://interactions-rt.soniox.com/v1/interactions-websocket` | WebSocket configured by the Realtime API |
| Server-side auth | Project API key; connect endpoint, send `create` or `resume` as first message within 10 s | API key |
| Client-side auth | REST `POST /v1/interactions` returns `ws_url` (contains `interaction_id`), single-use `temp_api_key`, `expires_at`; connect to `ws_url` and server sends `interaction_ready` | Ephemeral client secret |
| Key transport | `Authorization: Bearer <key>` header (servers) or WebSocket subprotocol list `["soniox-api-key", key]` (browsers); never in URL | Header |
| Auth failures | WebSocket handshake completes; server sends `error` then closes with code `1000` | WS close / error event |
| Temporary key | Single connection, expires at `expires_at` (`connect_timeout_ms`, default 60 s, max 1 h); cannot be reused; reconnect = new `resume` | n/a |
| Transport | `websocket` (default) or `webrtc` (fixed 16 kHz in / 48 kHz out PCM, audio on tracks, JSON on `interactions` data channel) | WebSocket or WebRTC |
| Connection health | Server sends WS pings; >150 unread outgoing messages → `client_stalled`; >65536-byte binary audio message → `invalid_request` and interaction ends | n/a |

Sources: [Connecting](https://docs.soniox.com/omnio/connecting), [WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api), [Create interaction](https://docs.soniox.com/api-reference/interactions/create_interaction), [Audio formats](https://docs.soniox.com/omnio/audio-formats), [Realtime conversations](https://developers.openai.com/api/docs/guides/realtime-conversations).

## Event mapping

### Session and lifecycle

| OpenAI Realtime event | Dir. | Closest Omnio message | Notes / gap |
|---|---|---|---|
| `session.created` | S→C | `interaction_ready` | First message on every Omnio connection. Fields: `interaction_id`, `input_format`, `input_sample_rate`, `input_num_channels`, `output_format`, `output_sample_rate`. No session object, model, voice, or tools echoed. |
| `session.updated` | S→C | none | Omnio has no mid-interaction config update; config is fixed at `create` (a subset can change on `resume`). |
| `session.update` (C→S) | C→S | `create` or `resume` (first message only) | Not accepted during an interaction (`message_rejected` with `unknown_type`). |
| `conversation.created` | S→C | none | No conversation object. |
| `conversation.item.created` / `.added` / `.done` | S→C | `user_input`, `agent_output_*`, `tool_call`/`tool_result` | No item IDs and no item lifecycle events; conversation is observed through message types. |
| `conversation.item.input_audio_transcription.*` | S→C | `user_hearing`, `user_input` | See transcription below. |
| `conversation.item.retrieved` / `.deleted` | S→C | none | No retrieve/delete; transcripts available after the interaction ends via REST `GET /v1/interactions/{id}/transcript` (30-day retention). |
| `error` | S→C | `error` (fatal), plus `message_rejected`, `user_text_rejected`, `event_rejected`, `state_rejected` | Omnio `error` is fatal: connection closes with code `1000`; during an active interaction it is followed by `interaction_ended`. Recoverable per-message failures use the `*_rejected` messages and the interaction continues. OpenAI `error` is generally recoverable and the session stays open. |
| `rate_limits.updated` | S→C | none | Limits surface only as `limit_exceeded` (`429`) or per-message rejections. |
| (session close) | n/a | `stop` (C→S) → `interaction_ended` (S→C) then WS close; or `interaction_ended` on `max_duration`, `client_disconnect`, `client_stalled`, `server_error`, `server_shutdown`, `context_limit_exceeded`, `invalid_request`, `tool_setup_failed` | End reasons listed at [Managing interactions](https://docs.soniox.com/omnio/managing-interactions#end-reasons). |
| (no OpenAI equivalent) | C→S | `stop_agent_output` | Stops current and queued Omnio outputs (like a mute/skip button); server sends `agent_output_cancel` with `cause: "app"` then `agent_output_heard`. Does not make Omnio respond. |
| (no OpenAI equivalent) | C→S | `state` | App state by name (≤32 names, ≤4000 bytes each, 200 msgs/60 s). Omnio never speaks in response to `state`. Rejections: `state_rejected`. |
| (no OpenAI equivalent) | C→S | `event` | User or system events (`user_events_enabled` / `system_events_enabled`), `allow_interrupting_user` flag; accepted events are echoed as `event_recorded`. 20 msgs per type per 60 s, 4000 bytes. Rejections: `event_rejected`. |
| (no OpenAI equivalent) | C→S | `resume` | Creates a new interaction continuing an ended one, inheriting model/instructions/voice/tools/languages/audio formats and history. Useful for connection loss, `max_duration`, `server_shutdown`, `server_error`. No equivalent OpenAI event. |

### Client → server events

| OpenAI client event | Closest Omnio message | Notes / gap |
|---|---|---|
| `input_audio_buffer.append` | binary WS message (raw audio bytes, **not** base64 JSON) | Omnio binary messages are always user audio; empty binary messages ignored. OpenAI uses JSON `{type, audio: base64}`. OpenAI allows up to 15 MiB per append; Omnio max 65,536 bytes per binary message, recommend 20-100 ms chunks, continuous streaming including silence. Exceeding 65,536 bytes is fatal (`invalid_request`). |
| `input_audio_buffer.commit` | none | Omnio detects utterance boundaries server-side; no manual commit. |
| `input_audio_buffer.clear` | none | No client clear of buffered audio. |
| `conversation.item.create` (message / `function_call_output` / history) | `user_text` (typed user input), `tool_result` (function output), `create.history` (prior conversation at session start), `event` / `state` (app context) | No general item creation. Typed input requires `typing_enabled: true`; Omnio returns it as `user_input` with `typed: true`, and combines simultaneous speech + typing into one `user_input`. History is only accepted at `create`/`resume`, up to 500 items and 50,000 characters, in transcript item shape (`user_input`, `agent_output`, `agent_silence`, `interruption`, `event`, `tool_call`, `tool_result`). |
| `conversation.item.retrieve` | none | Use REST transcript after the interaction ends (`interaction_in_progress` during it). |
| `conversation.item.truncate` | `position` (playback reports) | See interruption section: Omnio tracks heard audio continuously via `position` messages (`output_index`, `played_s`, `done`), sent about every 250 ms during playback and `done: true` at the end; no explicit truncate event. |
| `conversation.item.delete` | none | n/a |
| `response.create` | none | Omnio decides when to respond and can respond without new input. No client-triggered response. |
| `response.cancel` | `stop_agent_output` | Omnio cancels outputs itself with `cause` `user`, `agent`, `app`, `error`, or `shutdown`; `stop_agent_output` requests app-cause cancellation. Client must not just stop playing: on `agent_output_cancel` it fades out 10-100 ms, discards unplayed audio, sends `position` with `done: true`, and replaces displayed text with `agent_output_heard`. |
| `output_audio_buffer.clear` (WebRTC/SIP only) | `stop_agent_output` (WebSocket) / `agent_output_cancel` | WebRTC Omnio handles playback server-side; client skips `position` reporting. |
| `session.update` | none mid-interaction; use `create` / `resume` | n/a |

### Server → client events

| OpenAI server event | Closest Omnio message | Notes / gap |
|---|---|---|
| `input_audio_buffer.speech_started` | none directly | Omnio emits `user_hearing` snapshots (final/nonfinal) and `user_input` when words enter the conversation; there is no VAD speech-started event. |
| `input_audio_buffer.speech_stopped` | none directly | No VAD event; `user_input` marks finalized speech (may be split into several `user_input` messages if Omnio acted while the user was still speaking). |
| `input_audio_buffer.committed` | none | n/a |
| `input_audio_buffer.cleared` | none | n/a |
| `input_audio_buffer.timeout_triggered` | none | Omnio can initiate speech after silence or at a time it set itself; no idle-timeout event/config (`idle_timeout_ms` has no Omnio equivalent). |
| `input_audio_buffer.dtmf_event_received` | none | Omnio docs explicitly say it does not detect DTMF; telephony integration must forward digits as a user `event` ([Events](https://docs.soniox.com/omnio/events)). |
| `conversation.item.input_audio_transcription.delta` | `user_hearing` | `user_hearing` has `final` (start, will not change) and `nonfinal` (rest, may change); each snapshot replaces the previous; empty snapshot retracts/clears. No item_id, no per-delta text. |
| `conversation.item.input_audio_transcription.completed` | `user_input` | `{type, text, typed}`; no item_id, no confidence/logprobs. |
| `conversation.item.input_audio_transcription.segment` | none | No segment-level speaker/timing event. |
| `conversation.item.input_audio_transcription.failed` | `user_text_rejected` / `message_rejected` (for typed input only) | No ASR-failure transcription event for speech. |
| `response.created` / `response.done` | `agent_output_start` / `agent_output_text_end` + `agent_output_end` (+ `agent_output_cancel`/`agent_output_heard` if stopped) | Omnio outputs are not "responses": no response id/status, no usage. An output may contain text and audio; `agent_output_start` has only `output_index`. |
| `response.output_item.added` / `.done` | `agent_output_start` / `agent_output_end` | No item ids; `output_index` identifies the output on the connection. |
| `response.content_part.added` / `.done` | none | No content-part layer. |
| `response.output_text.delta` | `agent_output_text` | Text chunks; Omnio sends text ahead of the audio that speaks it. |
| `response.output_text.done` | `agent_output_text_end` | Full text of the output; client should replace collected chunks. |
| `response.output_audio_transcript.delta` | `agent_output_text` | Omnio's `agent_output_text` is the text Omnio speaks (may contain delivery tags such as `[warm]`, `[pause]`). |
| `response.output_audio_transcript.done` | `agent_output_text_end` | n/a |
| `response.output_audio.delta` | `agent_output_audio` | `{output_index, audio: base64, timestamps}` in the interaction's output format. May carry empty `audio` with timestamps only. |
| `response.output_audio.done` | `agent_output_end` | After last audio chunk; client finishes playing buffered audio. |
| (interruption) | `agent_output_cancel` + `agent_output_heard` | Server-initiated. `agent_output_cancel` has `output_index` and `cause`; client must stop immediately (fade 10-100 ms), discard unplayed audio, and report `position` `done: true` including the fade. `agent_output_heard` carries the portion of text the user heard and is always the last message for that output. Must be handled even if `agent_output_end` already arrived. |
| `response.function_call_arguments.delta` / `.done` | `tool_call` (single complete message), `tool_start` | Omnio sends complete `arguments` as a JSON string in one message, no argument deltas. `tool_start` is sent for every tool type (including webhook/MCP); `tool_call` only for `function` tools the client runs. |
| `response.output_item.done` for a function call | `tool_start` / `tool_call` | n/a |
| `response.mcp_call.in_progress` / `.completed` / `.failed` | `tool_start` / `tool_pending` / `tool_result`, `tool_cancel` | MCP (and webhook) tools run on Soniox; the client never gets `tool_call` for them but sees `tool_start`, repeated `tool_pending`, and final `tool_result` (`status`: `ok` | `error` | `cancelled`). |
| `response.mcp_call_arguments.delta` / `.done` | none | Client gets only the final `arguments` in `tool_start`, no streaming arguments for server-run tools. |
| `mcp_list_tools.in_progress` / `.completed` / `.failed` | none | MCP discovery happens at interaction startup; failure ends interaction with `tool_setup_failed`. |
| `conversation.item.truncated` | `agent_output_heard` | Server-derived heard text replaces the output text; no client request needed. |
| `conversation.item.deleted` | none | n/a |
| `output_audio_buffer.started` / `.stopped` / `.cleared` (WebRTC/SIP only) | `agent_output_start`/`agent_output_end`/`agent_output_cancel` on the data channel (WebRTC); WebRTC also sends `playback_position` and `ice_restart` | Omnio WebRTC sends `playback_position` (~every 250 ms, on end, after cancel) instead of client `position`. |
| `conversation.created` / `conversation.item.created` | none | n/a |

## Tool / function calling

OpenAI tool flow: model emits a function-call item (`response.function_call_arguments.delta`/`.done` with `call_id`, `item_id`, `name`, `arguments`), the response ends, client sends `conversation.item.create` with `type: "function_call_output"`, `call_id`, `output`, then `response.create` (or VAD auto-response) to continue ([Client events](https://developers.openai.com/api/reference/resources/realtime/client-events#conversation.item.create), [Server events](https://developers.openai.com/api/reference/resources/realtime/server-events#response.function_call_arguments.done)).

Omnio tool flow ([Tools](https://docs.soniox.com/omnio/tools), [WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api#tool_call)):

- Tools are defined in `create`: `function` (client executes), `webhook` (Soniox POSTs to HTTPS URL), `mcp` (Soniox discovers and calls remote MCP server over Streamable HTTP). Up to 64 tools, at most 8 MCP servers; tool definitions share a 32,000-character limit with `instructions`; tool parameters are JSON Schema.
- `tool_call` is sent only for `function` tools; `{call_id, name, arguments}` with `arguments` as a JSON string; client parses/validates.
- Client answers `tool_result` with the same `call_id` and exactly one of `result` or `error` (text; JSON-stringify structured data). Each ≤65,536 bytes UTF-8; oversize ends the call as failed (server sends its own `tool_result` with `status: "error"` and ignores further results for that `call_id`).
- Must answer within the tool's `timeout_seconds` (default 60 s; docs say tools timeout_seconds default 60, webhook/MCP tools range 1-30 default 10). On timeout or interaction end while running: server sends `tool_cancel` and ignores later `tool_result`.
- `message_rejected` for a `tool_result` leaves the call open; client can resend a corrected result.
- Server sends `tool_pending` repeatedly while waiting, and a final server-side `tool_result` with `status` `ok` | `error` | `cancelled` and `output`.
- Tool calls run in the background and never pause the conversation: user can keep talking, Omnio can make several calls concurrently, and Omnio uses the result when it returns. Interrupting speech does not cancel tool execution. Some operations are long-running: return an immediate result and report the final outcome with a `system` event.
- Omnio has no built-in "end conversation"; docs recommend a function tool (`hang_up`/`end_session`) whose client handler sends `stop` after the closing output finishes.
- Omnio runs an internal agent loop that decides when to speak and call tools; there is no explicit "function call response" item or second `response.create` step like OpenAI.

## Audio formats and sample rates

| | Omnio input | Omnio output | OpenAI input | OpenAI output |
|---|---|---|---|---|
| Default | `pcm_s16le`, 16,000 Hz, mono | `pcm_s16le`, 24,000 Hz | `audio/pcm`, 24,000 Hz (PCM only supports 24 kHz) | same format family; `audio/pcm` 24,000 Hz |
| Other formats | `auto` (container detection: aac, aiff, amr, asf, flac, mp3, ogg, wav, webm), `mulaw`, `alaw`, and 18 raw PCM variants (`pcm_s8`, `pcm_u8`, `pcm_s16le/be`, `pcm_u16le/be`, `pcm_s24le/be`, `pcm_u24le/be`, `pcm_s32le/be`, `pcm_u32le/be`, `pcm_f32le/be`, `pcm_f64le/be`) | `pcm_s16le`, `pcm_f32le`, `mulaw`, `alaw`, `wav`, `aac`, `mp3`, `opus`, `flac` | `audio/pcm`, `audio/pcmu`, `audio/pcma` | `audio/pcm`, `audio/pcmu`, `audio/pcma` |
| Sample rates | `8000`, `16000`, `24000`, `44100`, `48000` | `pcm_s16le`/`pcm_f32le`/`wav`: 8/16/24/44.1/48 kHz; `mulaw`/`alaw`: only 8000; `aac`/`mp3`/`flac`: 16/24/44.1/48 kHz; `opus`: 8/16/24/48 kHz. Default: 8000 for mulaw/alaw, 24000 otherwise | 24000 only for `audio/pcm` | 24000 only for `audio/pcm` |
| Channels | 1 or 2 for raw (stereo mixed to mono); `auto` has null rate/channels | mono for raw formats | mono (PCM 24 kHz default) | n/a |
| Framing | Binary WS messages, 20-100 ms recommended, ≤65,536 bytes each | Base64 chunks in JSON `agent_output_audio` | Base64 in JSON `input_audio_buffer.append`, up to 15 MiB | Base64 chunks in `response.output_audio.delta` |
| WebRTC | fixed `pcm_s16le` 16 kHz mono | fixed `pcm_s16le` 48 kHz | WebRTC (default PCM 24 kHz) | WebRTC |
| Word/char timings | `return_timestamps: true` adds per-character start/end times (seconds) to `agent_output_audio` | n/a | not in core events | n/a |

Omnio validates output sample rate vs format at creation: unsupported combination is rejected with `invalid_request` and no interaction is created. Clients should configure capture/playback from `interaction_ready`, not hard-code. For `auto` input, `input_sample_rate`, `input_num_channels` are null and are determined from the container. Omnio recommends browser mic `auto` (WebM/Opus) + output `pcm_s16le` 24000; phone `mulaw` 8000 both ways; native app input `pcm_s16le` 16000 mono + output `pcm_s16le` 24000.

Sources: [Audio formats](https://docs.soniox.com/omnio/audio-formats), [WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api#interaction_ready), [Playback & interruptions](https://docs.soniox.com/omnio/playback-and-interruptions#word-timings), [OpenAI Realtime client events](https://developers.openai.com/api/reference/resources/realtime/client-events) (audio format and append schemas).

## Turn detection and conversational timing

- OpenAI: `audio.input.turn_detection` is configurable per session: `server_vad` (with `threshold`, `prefix_padding_ms` default 300 ms, `silence_duration_ms` default 500 ms, `create_response` default true, `interrupt_response` default true, `idle_timeout_ms` 5000-30000), `semantic_vad` (`eagerness`, `create_response`, `interrupt_response`), or `null` (manual commit via `input_audio_buffer.commit` then `response.create`). Server emits `input_audio_buffer.speech_started`, `speech_stopped`, `committed`, `timeout_triggered`; with manual turns the client owns commit and `response.create` ([Server events](https://developers.openai.com/api/reference/resources/realtime/server-events), [Client events](https://developers.openai.com/api/reference/resources/realtime/client-events)).
- Omnio: no turn-detection configuration. Built-in by the model: it distinguishes interruptions from acknowledgements ("mhm", "right"), can act/speak while the user is still talking (then `user_input` is split into pieces interleaved with Omnio's action messages), can stay silent, can initiate speech after silence or at a self-set time (reminders), and can respond to an `event` considered urgent via `allow_interrupting_user: true`. Client must keep streaming audio including while Omnio speaks.
- Omnio has no speech-start/stop events; live captions are `user_hearing` snapshots and finalized words arrive as `user_input`.
- Omnio "manual" typed input is `user_text`, treated as a finished utterance: responds immediately if silent, interrupts if speaking; requires `typing_enabled`.
- Omnio `opening` config (`user` or `agent`, optional fixed text) controls who speaks first: this is a session-level choice like an initial `response.create`; on resume `opening: {"mode":"agent"}` picks the conversation back up. OpenAI has no equivalent field (client triggers first response).

## Interruption, truncation, and playback accounting

| Concern | OpenAI | Omnio |
|---|---|---|
| Server cancels an in-progress response | VAD `interrupt_response` or `response.cancel` → `response.done` with status `cancelled`; text/audio done events emitted | `agent_output_cancel` (`output_index`, `cause` in `user`, `agent`, `app`, `error`, `shutdown`) followed by `agent_output_heard` (`output_index`, `text`) |
| Client reports how much was played | `conversation.item.truncate` with `item_id`, `content_index`, `audio_end_ms`; server replies `conversation.item.truncated` and removes unheard transcript | `position` messages: `output_index`, `played_s` (actual played audio, not buffered), `done`; send ~every 250 ms while playing and `done: true` once at the end (or after cancel). Without them Omnio assumes the user heard nothing and may repeat itself. |
| Server record of heard text | truncation removes unseen text from transcript | `agent_output_heard` text is the heard portion; transcript `agent_output` items contain only heard speech; `interruption` transcript item after an interrupted output corresponds to `agent_output_cancel` with `cause: "user"` + non-empty `agent_output_heard` |
| Playback buffering | n/a | Buffer ~300 ms before starting; play outputs in `output_index` order with no gap; handle new output arriving while previous plays |
| Render text in sync with audio | n/a | `return_timestamps: true` gives per-character timestamps in `agent_output_audio` (relative to start of output); strip delivery tags (`[warm]`, `[pause]`) after cutting at playback position |
| Stop agent output without ending | `response.cancel` / `output_audio_buffer.clear` (WebRTC/SIP) | `stop_agent_output` → cancels playing and queued outputs with `cause: "app"` + `agent_output_heard`; no response triggered |
| Changes of mind do not undo tools | n/a | Interruption does not cancel tool execution or reverse completed operations; expose a reversing tool (e.g. `cancel_booking`); in-progress search starts a new search while previous call completes |

Sources: [Playback & interruptions](https://docs.soniox.com/omnio/playback-and-interruptions), [WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api#position), [Managing interactions](https://docs.soniox.com/omnio/managing-interactions#interruptions-in-the-transcript), [OpenAI client events](https://developers.openai.com/api/reference/resources/realtime/client-events#conversation.item.truncate).

## Transcription events

| OpenAI | Omnio | Difference |
|---|---|---|
| `conversation.item.input_audio_transcription.delta` | `user_hearing` | Omnio sends cumulative snapshots `{final, nonfinal}`, each replaces the previous; no per-item delta, no item_id. Empty snapshot clears (retraction, commit, or treated as acknowledgement). |
| `conversation.item.input_audio_transcription.completed` | `user_input` | `{text, typed}`. No item_id, no language/logprob metadata. One continuous utterance may be split into several `user_input` messages when Omnio acted while the user was still speaking. |
| `conversation.item.input_audio_transcription.segment` | none | No speaker/segment timestamps. |
| `conversation.item.input_audio_transcription.failed` | none for speech | Typed text rejection is `user_text_rejected` with reasons `too_long`, `rate_limited`, `typing_disabled`. |
| Message language metadata | none | Omnio messages carry no language metadata; docs tell clients to detect RTL direction themselves. |

Agent-side text: OpenAI `response.output_audio_transcript.delta`/`.done` and `response.output_text.delta`/`.done`; Omnio `agent_output_text` chunks + `agent_output_text_end` whole text (same text stream for spoken output, may include delivery tags). Omnio does not expose logprobs/confidence.

Sources: [WebSocket API](https://docs.soniox.com/api-reference/interactions/websocket-api#user_hearing), [Live conversation](https://docs.soniox.com/omnio/conversation#display-captions), [OpenAI server events](https://developers.openai.com/api/reference/resources/realtime/server-events#conversation.item.input_audio_transcription.completed).

## Regions and data residency

- Soniox data residency: a project's region determines where audio and transcripts are processed and stored; API keys are region-specific and must call the region's API domain. System data (account metadata, usage, billing) may be processed outside the region.
- Regional endpoints ([Data residency](https://docs.soniox.com/data-residency)):
  - US: `api.soniox.com`, `stt-rt.soniox.com`, `tts-rt.soniox.com`
  - EU: `api.eu.soniox.com`, `stt-rt.eu.soniox.com`, `tts-rt.eu.soniox.com`
  - Japan: `api.jp.soniox.com`, `stt-rt.jp.soniox.com`, `tts-rt.jp.soniox.com`
  - India: `api.in.soniox.com`, `stt-rt.in.soniox.com`, `tts-rt.in.soniox.com`
- **Omnio is available only in the United States**, at `api.soniox.com` and `interactions-rt.soniox.com`. The docs state that in other regions the interactions endpoints answer `403` `interactions_not_available_in_region`; `webrtc_region_not_available` (`400`) applies where WebRTC transport is not offered ([Data residency](https://docs.soniox.com/data-residency), [Errors](https://docs.soniox.com/api-reference/errors)).
- Live probe on 2026-12-20 with a bogus bearer token: `POST https://api.jp.soniox.com/v1/interactions`, `POST https://api.eu.soniox.com/v1/interactions`, and `GET https://api.{jp,eu}.soniox.com/v1/interaction-models` returned bare HTTP `404` responses with no body, not `403`. Either way, the interactions endpoints do not work in `jp`.
- The map's leaning `SONIOX_REGION=jp` (and JP-region keys) for STT/TTS therefore conflicts with Omnio's US-only availability: an Omnio key/project must be in the US region, and the Omnio WS endpoint is `wss://interactions-rt.soniox.com/v1/interactions-websocket`. Cross-region data residency for Omnio (keeping audio in JP) is not offered in the docs.

## Limits and concurrency

Omnio ([Limits & quotas](https://docs.soniox.com/omnio/limits-and-quotas)):

Values published:

- Concurrent interactions: organization and project limits, displayed/requestable in Soniox Console (no numeric default published in docs). Over-limit connections/requests are rejected with `limit_exceeded` (`429`); temporary-key clients may retry with the same key before `expires_at`.
- Stored interactions: organization and project limits; interactions and transcripts stored 30 days after end (auto-deleted at retention); stored interactions count toward limits; delete to free capacity.
- Interaction requests per minute: organization and project limits; applies to Interactions REST API requests and server-side WebSocket connections using a project API key.
- Interaction duration: default 1 hour (`max_duration_ms` default 3,600,000), range 1,000-7,200,000 ms (2 hours); ending reason `max_duration`.
- Connection timeout: `connect_timeout_ms` default 60,000, max 3,600,000 (REST-created interactions only); temp key expires at `expires_at`.
- Per-interaction: user text/event content ≤4,000 UTF-8 bytes; `user_text` and `event` each ≤20 messages per 60 s; `state` ≤200 per 60 s; audio binary message ≤65,536 bytes; instructions + tools ≤32,000 characters; ≤64 tools including ≤8 MCP servers; recognition context ≤10,000 chars (omnio-v1); `client_reference_id` ≤256 chars; ≤150 unread outgoing messages (else `client_stalled`).
- Billing: fixed price per connected time including silence and tool runtime; usage allowance proportional to connected time; over-allowance billed separately; resumed interactions billed separately.
- Omnio's own concurrent-interaction quota and TTS limits are separate product quotas in the Console; the docs do not state whether Omnio interactions share the organization's TTS stream limit (3-stream limit mentioned in the map is not referenced by Omnio docs). That remains unestablished by public docs; check Console limits or Soniox support.

OpenAI Realtime: `rate_limits.updated` reports `requests` and `tokens` rate limits; `error` reports `type`/`code`. No published concurrency numbers in the API reference pages consulted.

## Gaps summary (no close OpenAI equivalent on Omnio)

1. No client session updates after connect; config fixed at `create` (subset mutable on `resume`). No `session.created`/`session.updated` config echo; only `interaction_ready` with formats.
2. No input audio buffer events (`commit`, `clear`); no manual turn control; no VAD configuration or speech started/stopped/timeout events.
3. No conversation item IDs or item CRUD (`conversation.item.create`/`retrieve`/`truncate`/`delete`), no `response.create`/`cancel`, no `response.created`/`done`, no `conversation.item.added`/`done`.
4. Omnio output stream is a flat sequence of outputs (`output_index`) with text + audio, cancellations and `agent_output_heard`; OpenAI response/item/content hierarchy, response statuses, usage, and rate limit updates are absent.
5. Truncation is replaced by continuous `position` reports (~250 ms) plus server-driven `agent_output_cancel`/`agent_output_heard`; client fade-out 10-100 ms is required.
6. Function calling has one `tool_call` and one `tool_result` per call, with `result`/`error` text, timeout, cancellation, and background execution without pausing conversation; no argument delta events. Webhook/MCP tools are server-executed (only progress/outcome messages reach the client).
7. Omnio is US-only; `jp` region is not supported for Omnio (docs: 403 `interactions_not_available_in_region`; live probe: bare 404).
8. Omnio `error` is fatal; per-message rejections are non-fatal. No `rate_limits.updated`.
9. No DTMF detection (forward keypad input as `event`); no transcription segment/failed events, no confidence/logprob, no language metadata.
10. No idle-timeout configuration; Omnio initiates speech itself after silence or at a self-set time.
11. Omnio has extra messages with no OpenAI equivalent: `state`, `event`/`event_recorded`, `user_text` (typed input), `resume`, `stop_agent_output`, WebRTC `playback_position`/`ice_restart`, delivery tags and per-character timestamps.

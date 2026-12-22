# Soniox OpenAI bridge

Serves Open WebUI's OpenAI-style speech endpoints and Realtime API from Soniox.

## Language

**Omnio**:
Soniox's speech-to-speech agent service. A call to it is an **Interaction**.
_Avoid_: Soniox realtime, voice agent

**Interaction**:
One Omnio call, opened with `create` and ending in `interaction_ended`. It maps one-to-one to a Realtime session on the bridge.
_Avoid_: Omnio session

**Omnio output**:
One spoken reply from **Omnio**, identified by its `output_index` within an **Interaction**. The bridge presents it as one OpenAI response holding one assistant item.
_Avoid_: turn, message

**Played position**:
How much of an **Omnio output** the user has heard, in seconds, which the bridge reports to **Omnio**.
_Avoid_: truncation point

**Tool round trip**:
One `generate_chat_completion` call: **Omnio** sends `tool_call`, Open WebUI's chat model answers, and the bridge returns the answer to Omnio as `tool_result`.
_Avoid_: delegation, function call output

**Answer cut**:
Shortening a chat answer that is too large for Omnio's `tool_result` limit (65,536 bytes), with a note that it was cut.
_Avoid_: truncation (that means **Played position**)

**Call process**:
The single `WebSock` process that owns one `/v1/realtime` call: the client socket, the **Omnio** connection, timers and generated IDs.
_Avoid_: call worker, session process

**TTS pool**:
The supervised `Speech.Pool` process that keeps warm Soniox TTS WebSocket connections and schedules synthesis streams across them.
_Avoid_: TTS cache, synthesizer pool

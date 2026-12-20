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

# Omnio owns turn-taking on the Realtime endpoint

Open WebUI turns off auto-response and sends its own `response.create` after each transcript. Omnio has no client-triggered response: it decides when to speak, can talk while the user is still speaking, and can start speaking on its own. The bridge lets Omnio decide. It accepts `response.create` and ignores it, and it wraps each **Omnio output** in made-up `response.created` / `response.done` events. Holding Omnio's output until `response.create` arrives would add latency and work against Omnio's turn detection.

## Consequences

- The bridge makes up OpenAI response and item IDs and keeps them in a small per-session table, because Omnio has none.
- `response.create` does not trigger an Omnio response. The bridge answers it with an empty `response.created` and `response.done` because Open WebUI sends no further client commands until one arrives, and copies its `response.metadata` onto the next Omnio-backed `response.created`. Tool calls also carry the latest transcribed `input_item_id` so Open WebUI can attach the call to the user turn even when a tool call arrives before its `response.create`.
- Voice-activity events (`speech_started`, `speech_stopped`, `committed`) are made up from `user_hearing` and `user_input`; an empty `user_hearing` after speech started also sends an empty completed transcript so Open WebUI clears its speaking state.
- Open WebUI's chat snapshot (a system `conversation.item.create`) is mirrored into Omnio `state` entries so Omnio has the conversation context without a separate history API. Omnio's model name defaults to `omnio-v1` for Open WebUI's default realtime model names.
- Omnio has no input-buffer clear operation, so `input_audio_buffer.clear` is ignored and audio already streamed can still be finalized after a mute.
- Omnio needs playback `position` reports, but Open WebUI only reports playback when it truncates. The bridge estimates `played_s` itself, and a truncate corrects the estimate.

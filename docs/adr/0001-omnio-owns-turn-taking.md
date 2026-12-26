# Omnio owns turn-taking on the Realtime endpoint

Open WebUI turns off auto-response and sends its own `response.create` after each transcript. Omnio has no client-triggered response: it decides when to speak, can talk while the user is still speaking, and can start speaking on its own. The bridge lets Omnio decide. It accepts `response.create` and ignores it, and it wraps each **Omnio output** in made-up `response.created` / `response.done` events. Holding Omnio's output until `response.create` arrives would add latency and work against Omnio's turn detection.

## Consequences

- The bridge makes up OpenAI response and item IDs and keeps them in a small per-session table, because Omnio has none.
- `response.create` does not trigger a response, but its `response.metadata` is copied onto the next bridge-made `response.created`. Tool calls also carry the latest transcribed `input_item_id` so Open WebUI can attach the call to the user turn even when a tool call arrives before its `response.create`.
- Voice-activity events (`speech_started`, `speech_stopped`, `committed`) are made up from `user_hearing` and `user_input`.
- Omnio needs playback `position` reports, but Open WebUI only reports playback when it truncates. The bridge estimates `played_s` itself, and a truncate corrects the estimate.

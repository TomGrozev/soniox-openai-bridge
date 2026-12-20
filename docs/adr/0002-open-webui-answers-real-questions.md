# Open WebUI's chat model answers real questions during a call

Omnio is built for live conversation, and Soniox's own docs say to hand off deep reasoning, research and coding to an external LLM. So **Omnio** handles the conversation, and each real question goes back to Open WebUI through the `generate_chat_completion` function tool. Open WebUI runs the selected chat model with its chat history and tools, and Omnio speaks the answer. We rejected letting Omnio answer from its own model, and handing questions to an LLM through a Soniox-run webhook or MCP tool. Either way the call would lose Open WebUI's history, tools and saved transcript, and Open WebUI treats any function name it doesn't know as fatal.

## Consequences

- **Tool round trip**: Open WebUI's `function_call_output` output `{"status", "answer"}` becomes an Omnio `tool_result`. A `completed` status puts the answer in `result`, `failed` puts it in `error`, and `deferred` sends a `result` saying the answer comes later. The `response.create` that follows is ignored, as ADR 0001 says: Omnio speaks once the result arrives, and it chooses when.
- Open WebUI's status prompts (`working`, `approval`, `deferred`) arrive as `response.create` and are dropped. While the tool runs, Omnio keeps talking on its own.
- **Answer cut**: Omnio ends a call when a `tool_result` is over 65,536 bytes, and Open WebUI allows answers up to 100,000 characters. The bridge cuts a longer answer at a UTF-8 character boundary, leaving room for a short note that the answer was cut.
- `generate_chat_completion` is created with `timeout_seconds` from `SONIOX_OMNIO_TOOL_TIMEOUT_S`, default 600. Soniox documents only a minimum of 1 and a default of 60 for function tools. If the timeout runs out, Omnio sends `tool_cancel`, and the bridge sends `response.done` with status `cancelled`.
- Instructions pass through from Open WebUI's `session.update` unchanged; the prompt is tuned in Open WebUI with `REALTIME_CALL_PROMPT_TEMPLATE`. Instructions plus tools over 32,000 characters end the call with an `error`.
- Voice: a name from `session.update` that is an Omnio voice is used as is. Any other name (such as Open WebUI's default, `marin`) falls back to `SONIOX_OMNIO_VOICE`, with a debug log.

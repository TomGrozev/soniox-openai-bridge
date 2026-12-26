# One process per call holds both sockets

Each `/v1/realtime` call runs in a single **Call process**: the `WebSock` handler Bandit starts for the Open WebUI socket also owns the Mint.WebSocket connection to **Omnio**. Mint is process-less, so one process can hold both sockets without a relay process between them. A separate Omnio connection process under a `DynamicSupervisor` would add a message hop per frame and a second lifetime to keep in step, for no gain: if either side dies, the call is over anyway.

## Consequences

- Event translation lives in a pure module (`SonioxOpenaiBridge.Realtime.Translate`), so it is tested without sockets.
- No `DynamicSupervisor` for calls. A `Registry` holds the live Call processes, and `Registry.count/1` enforces `SONIOX_OMNIO_MAX_CALLS` (default 2) before the upgrade; a crashed call frees its slot on its own.
- Call processes do not hibernate: with so few calls the memory saved is negligible and waking would delay the next audio frame.

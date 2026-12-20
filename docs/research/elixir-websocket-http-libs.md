# Elixir libraries for the HTTP and WebSocket connections to Soniox

Research ticket: [#4](https://github.com/TomGrozev/soniox-openai-bridge/issues/4).
Versions and repository activity checked 2026-12-20 against hex.pm, GitHub and the libraries' own source/docs.
Target project: Plug app on Bandit, Elixir `~> 1.19` (see `mix.exs`), no Phoenix.

## Summary of package status

| Package | Latest on hex.pm | Released | License | Source |
|---|---|---|---|---|
| `bandit` | 1.16.0 | 2026-12-11 | MIT | [mtrudel/bandit](https://github.com/mtrudel/bandit) |
| `websock_adapter` | 0.7.2 | 2026-11-09 | MIT | [phoenixframework/websock_adapter](https://github.com/phoenixframework/websock_adapter) |
| `websock` | 0.5.4 | 2026-12-11 | MIT | [phoenixframework/websock](https://github.com/phoenixframework/websock) |
| `mint` | 1.12.1 | 2026-12-14 | Apache-2.0 | [elixir-mint/mint](https://github.com/elixir-mint/mint) |
| `mint_web_socket` | 1.0.6 | 2026-08-12 | Apache-2.0 | [elixir-mint/mint_web_socket](https://github.com/elixir-mint/mint_web_socket) |
| `fresh` | 0.4.4 | 2024-04-13 | MIT | [bunopnu/fresh](https://github.com/bunopnu/fresh) |
| `gun` | 2.9.0 | 2026-12-07 | ISC | [ninenines/gun](https://github.com/ninenines/gun) |
| `websockex` | 0.5.2 | 2026-12-07 | MIT | [dominicletz/websockex](https://github.com/dominicletz/websockex) |
| `req` | 0.7.5 (stable), 0.8.0-rc.0 (pre-release) | 2026-10-06 / 2026-08-18 | Apache-2.0 | [wojtekmach/req](https://github.com/wojtekmach/req) |
| `finch` | 0.25.0 | 2026-11-18 | MIT | [sneako/finch](https://github.com/sneako/finch) |

Elixir requirement declared by each package's latest hex release (`meta.elixir` on hex.pm): `bandit ~> 1.13`, `websock ~> 1.9`, `websock_adapter ~> 1.9`, `mint ~> 1.15`, `mint_web_socket ~> 1.15`, `fresh ~> 1.14`, `websockex ~> 1.11`, `req ~> 1.18` (0.8.0-rc.0), `finch ~> 1.15`; `gun` is Erlang (rebar3) and has no Elixir requirement. All satisfy Elixir 1.19.

## Server side: Bandit + WebSock + WebSockAdapter

- Bandit is an HTTP/1.x, HTTP/2 and WebSocket server for Plug and WebSock, written in Elixir on Thousand Island; default HTTP server for Phoenix since 1.7.11; its README states 100% on h2spec (strict) and Autobahn suites, run in CI. ([README](https://github.com/mtrudel/bandit#readme))
- A WebSocket upgrade is a normal Plug call: the app calls `WebSockAdapter.upgrade(conn, MyWebSock, state, opts)`; the handler module implements the `WebSock` behaviour (`init/1`, `handle_in/2`, optional `handle_control/2`, `handle_info/2`, `handle_shutdown/1`, `terminate/2`). ([Bandit WebSocket README](https://github.com/mtrudel/bandit/blob/main/lib/bandit/websocket/README.md), [WebSock README](https://github.com/phoenixframework/websock#readme))
- `WebSockAdapter.upgrade/4` defaults: `timeout: 60_000` (idle time with no client data), `compress: false`, `max_frame_size: 10_000_000` (the function does `Keyword.put_new(opts, :max_frame_size, 10_000_000)`), `early_validate_upgrade: true`; it also accepts `validate_utf8`, `fullsweep_after`, `max_heap_size`, `deflate_options`. For Bandit (unlike Cowboy) the whole opts list is passed through unchanged. ([WebSockAdapter upgrade docs](https://github.com/phoenixframework/websock_adapter))
- Bandit `websocket_options` defaults: `enabled: true`, `max_frame_size: 8_000_000`, `max_fragmented_message_size: 8_000_000`, `validate_text_frames: true`, `compress: true` globally (per-upgrade `compress: true` is still required), `max_inflate_ratio: 25`, `log_protocol_errors: :short`, `shutdown_close: 1000`. ([Bandit options docs](https://github.com/mtrudel/bandit/blob/main/lib/bandit.ex))
- Per-upgrade connection opts override Bandit's global `websocket_options` (`Bandit.WebSocket.Handler.handle_connection/2` merges `state.opts.websocket` with the upgrade's `connection_opts`), so a plain `WebSockAdapter.upgrade/4` call carries the 10 MB default above. The upgrade's `timeout` becomes Bandit's persistent read timer.
- WebSocket transport is HTTP/1.1 only on Bandit: `Bandit.HTTP2.Stream.supported_upgrade?/2` returns `false` for every protocol, and `Bandit.HTTP1.Socket` returns true only for `:websocket`. Bandit does not implement RFC 8441 (WebSocket over HTTP/2). ([`lib/bandit/http2/stream.ex`, `lib/bandit/http1/socket.ex`](https://github.com/mtrudel/bandit/tree/main/lib/bandit))
- Process model: one process per HTTP/1 connection, which becomes the WebSocket process after upgrade; HTTP/2 uses one connection process plus one stream process per request. Thousand Island feeds data to the handler and then sets the socket `active: :once` again when the handler returns `{:continue, state}`, so a slow `WebSock` callback stops further reads from that socket (kernel buffering aside). WebSocket frames are parsed and dispatched synchronously in that single process. ([Bandit HTTP/1 and HTTP/2 READMEs](https://github.com/mtrudel/bandit/tree/main/lib/bandit), [Thousand Island handler](https://github.com/mtrudel/thousand_island/blob/main/lib/thousand_island/handler.ex))
- Bandit HTTP/2: flow control is fully implemented; the stream receive window bounds data queued in a stream's mailbox while the stream is blocked, and sends blocked on the connection send window sit in a `pending_sends` queue with a 15 s expiry. Defaults include `max_concurrent_streams: 500` and `max_header_list_size: 262_144`. ([Bandit HTTP/2 README](https://github.com/mtrudel/bandit/blob/main/lib/bandit/http2/README.md), [`lib/bandit/http2/connection.ex`](https://github.com/mtrudel/bandit/blob/main/lib/bandit/http2/connection.ex))
- Thousand Island options (Bandit's `thousand_island_options`): `port` (0 = dynamic port, read via `ThousandIsland.listener_info/1`), `num_acceptors: 100`, `num_connections: 16_384` per acceptor, `read_timeout: 60_000`, `handshake_timeout: 5_000`, `shutdown_timeout: 15_000`, `transport_module`/`transport_options`. ([Thousand Island options](https://github.com/mtrudel/thousand_island/blob/main/lib/thousand_island.ex))
- TLS server: `scheme: :https` with `certfile`/`keyfile` (or `thousand_island_options.transport_options`), run through `Plug.SSL.configure/1`, ALPN advertised as `h2`/`http/1.1`; Bandit also binds `ip: :loopback` and plain `:http` for the sidecar case. ([Bandit `start_link/1`](https://github.com/mtrudel/bandit/blob/main/lib/bandit.ex))

## WebSocket client candidates (to Soniox STT / TTS / Omnio)

Soniox is a WSS endpoint reached from the bridge; the client libraries differ in process model, reconnect and back-pressure.

### Mint.WebSocket (on Mint)

- Maintenance: Mint 1.12.1 (2026-12-14), Mint.WebSocket 1.0.6 (2026-08-12); changelog shows Elixir 1.19 struct-update warning fixed in 1.0.5 and conventional header casing in 1.0.6. Apache-2.0. Maintained in the elixir-mint org. ([CHANGELOG](https://github.com/elixir-mint/mint_web_socket/blob/main/CHANGELOG.md))
- Process-less: "the entire HTTP and WebSocket states are kept in immutable data structures"; the caller owns the process, socket messages, reconnection and failure handling. (`Mint.HTTP.connect/4` defaults to active mode with `active: :once`; passive mode via `mode: :passive` and `Mint.WebSocket.recv/3`.) API: `Mint.WebSocket.upgrade/5` -> `stream/2` until `:done` -> `new/5` -> `encode/2` + `stream_request_body/3`, `stream/2` + `decode/2`. ([README](https://github.com/elixir-mint/mint_web_socket#readme), [Mint.WebSocket source](https://github.com/elixir-mint/mint_web_socket/blob/main/lib/mint/web_socket.ex))
- Protocol support: HTTP/1 WebSocket (one WebSocket per connection, source comment "HTTP/1 only allows one WebSocket per connection") and HTTP/2 WebSockets via RFC 8441 extended CONNECT when the server advertises `enable_connect_protocol`; otherwise returns `%Mint.WebSocketError{reason: :extended_connect_disabled}`. In HTTP/2 mode multiple WebSocket streams can share one HTTP/2 connection. Permessage-deflate extension is included; Autobahn conformance runs in CI.
- Limits/back-pressure: `new/5` accepts `max_message_size` (default 8_000_000) and `mode: :active | :passive`; active mode re-arms `active: :once` after each processed message. On HTTP/2, Mint offers `connection_window_size` (default 16 MB), `receive_window_update_threshold` (default 160_000), and `stream_window_refill: :auto | :manual` (manual: window only refilled by `Mint.HTTP2.refill_window/3`, so an unconsumed stream stops receiving while others continue). ([Mint.HTTP connect options](https://github.com/elixir-mint/mint/blob/main/lib/mint/http.ex), [Mint.WebSocket source](https://github.com/elixir-mint/mint_web_socket/blob/main/lib/mint/web_socket.ex))
- TLS: through `Mint.HTTP.connect(:https, ...)`; uses the OS CA store on OTP 25+ (otherwise add `:castore`); `transport_opts` are passed to the transport (e.g. `verify`, `cacertfile`). ([Mint README](https://github.com/elixir-mint/mint#readme))
- Pooling/warmth: no pool, no reconnect and no auto-pong layer; the caller can hold many upgraded connections in one or more processes and keep them warm. HTTP/1 cannot multiplex WebSockets on one connection; HTTP/2 can if the server supports RFC 8441.

### Fresh (on Mint.WebSocket)

- Maintenance: latest hex release 0.4.4 (2024-04-13); last commit on `main` is also 2024-04-13, despite issues filed in 2026. PR #5 "Compatibility with Elixir v1.19+" (remove charlist `elixirc_paths`) was closed unmerged on 2026-08-21; the issue says it "warns on v1.19 but will fail v1.20, as they must be strings". MIT. ([repo](https://github.com/bunopnu/fresh), [PR #5](https://github.com/bunopnu/fresh/pull/5))
- Behaviour: `use Fresh` + `start_link/1`; one `:gen_statem` process per connection; callbacks `handle_connect/3`, `handle_control/2`, `handle_in/2`, `handle_info/2`, `handle_error/2`, `handle_disconnect/3`, `handle_terminate/2`. ([Fresh source](https://github.com/bunopnu/fresh/blob/main/lib/fresh.ex))
- Reconnection: automatic when `handle_disconnect`/`handle_error` returns `:reconnect` (the default), with exponential backoff factor 1.5, initial 250 ms, max 30 s (`backoff_initial`, `backoff_max`); default `ping_interval: 30_000` ms sends empty ping frames. Connection is forced to `protocols: [:http1]` (so no RFC 8441 multiplexing). ([Fresh.Connection](https://github.com/bunopnu/fresh/blob/main/lib/fresh/connection.ex))
- Back-pressure: socket handled by Mint in active `active: :once` mode inside the connection process, so a slow callback delays the next read; `Fresh.send/2` is `:gen_statem.cast` and always returns `:ok` (no caller-side back-pressure). No message-size option beyond `Mint.WebSocket` defaults.
- TLS: `transport_opts` passed through to `Mint.HTTP.connect/4`; headers and `mint_upgrade_opts` configurable.
- Pooling/warmth: one process per connection, supervised by the caller (`child_spec/1` exists); no pool. TLS/SNI/CONNECT proxy are inherited from Mint options (Fresh does not add proxy options itself).

### WebSockex

- Maintenance: 0.5.2 released 2026-12-07, commits active in Dec 2026, MIT, now at [dominicletz/websockex](https://github.com/dominicletz/websockex); 0.5.2 adds TLS verification by default, `close_output/3` half-close, HTTP CONNECT proxy, `inet_family`, `connect_host`, and fixes for Elixir 1.19/1.20. ([CHANGELOG](https://github.com/dominicletz/websockex/blob/master/CHANGELOG.md))
- Behaviour: callback module (`use WebSockex`) implemented as its own special process fitting supervision trees; `handle_connect/2`, `handle_frame/2`, `handle_cast/2`, `handle_info/2`, `handle_ping/2`, `handle_pong/2`, `handle_disconnect/2`; options include `async: true`, `handle_initial_conn_failure: true`, `name`. `handle_disconnect/2` receives `%{reason, attempt_number, conn}` and the callback returns `{:reconnect, state}` (or with a new `WebSockex.Conn`) or `{:ok, state}` to stop. ([WebSockex source](https://github.com/dominicletz/websockex/blob/master/lib/websockex.ex))
- Back-pressure: `send_frame/3` is a synchronous call (`:gen.call` with default 5_000 ms timeout), so callers block until the frame is written; the socket is set `active: true` (not `:once`), so there is no library-level receive window/flow control. ([`lib/websockex.ex`, `lib/websockex/conn.ex`](https://github.com/dominicletz/websockex/tree/master/lib))
- TLS: `wss://` verifies peer certificate and hostname by default, using OS trust store on OTP 25+ or `:castore` fallback; options `cacerts:`, `ssl_options:`, `insecure: true`; also `:proxy`, `:inet_family`, `:connect_host`. ([README](https://github.com/dominicletz/websockex#readme))
- Telemetry: emits `[:websockex, :connected]`, `[:websockex, :disconnected]`, `[:websockex, :frame, :received]`, `[:websockex, :frame, :sent]`, `[:websockex, :terminate]`.
- Pooling/warmth: one process per connection; no pool API, caller supervises and manages reconnects (no built-in backoff sleep; the callback decides).

### Gun (Erlang/OTP)

- Maintenance: Gun 2.9.0 (2026-12-07), ISC, active ninenines project. ([hex.pm](https://hex.pm/packages/gun), [manual](https://ninenines.eu/docs/en/gun/2.9/manual/gun/))
- Model: one Gun connection process per host/connection; HTTP requests are streams on that connection (`gun:request`, `gun:await`/`gun:await_body`), so HTTP/2 requests multiplex over one connection. WebSocket upgrade uses `gun:ws_upgrade/2,3,4`; the user guide states "Only HTTP/1.1 connections can be upgraded to Websocket", and after upgrade "you no longer have access to functions for performing requests" on that connection. Frames are delivered as `{gun_ws, ConnPid, StreamRef, Frame}` messages. ([WebSocket guide](https://ninenines.eu/docs/en/gun/2.9/guide/websocket/))
- Reconnect: `retry` default 5 with `retry_timeout` default 5000 ms, but the WebSocket guide recommends `retry: 0` because Gun cannot automatically re-upgrade to WebSocket after reconnecting.
- Back-pressure: `flow` (initial flow-control value) is disabled by default for HTTP/1 streams, HTTP/2 streams and WebSocket connections; enabling it makes Gun deliver at most that many messages until `gun:update_flow/3`. WebSocket options: `max_frame_size` default 1_000_000, `keepalive` default infinity, `silence_pings` default true (pong replies are automatic).
- TLS: `transport: :tls`, `tls_opts` passed to `:ssl`; Gun fills `cacerts` from `:public_key.cacerts_get/0` when neither `cacerts` nor `cacertfile` is given, adds HTTPS hostname matching, ALPN and SNI. Default protocols are `[http]` over TCP and `[http2, http]` over TLS; for WebSocket over TLS the guide says to restrict the protocol to HTTP/1.1. ([`src/gun.erl`](https://github.com/ninenines/gun/blob/master/src/gun.erl))
- Pooling/warmth: no connection pool manager; one process per connection, typically owned/supervised by the caller. Multiple WebSocket connections on one HTTP/2 connection are not supported because ws upgrade is HTTP/1.1 only.

## HTTP REST client: Req / Finch / Mint

- Req 0.7.5 is the current stable (0.8.0-rc.0 is a pre-release requiring Elixir 1.18+, changing steps/streaming internals). Req's default adapter is `Req.Finch`, i.e. Req runs on Finch (and therefore Mint). ([Req CHANGELOG](https://github.com/wojtekmach/req/blob/main/CHANGELOG.md), [Req.Finch](https://github.com/wojtekmach/req/blob/main/lib/req/finch.ex))
- Finch 0.25.0 (MIT) is built on Mint and NimblePool. Pool options: `:protocols` default `[:http1]`; `:count` default 1 shard; `:size` default 50 HTTP/1 connections per shard, opened lazily up to the cap and queued when busy; for HTTP/2, `:size` is ignored and each shard is a single multiplexing connection, so `:count` sets the number of parallel HTTP/2 connections; `:conn_opts` forwarded to `Mint.HTTP.connect/4`; `:conn_max_idle_time` default `:infinity` (HTTP/1); `:pool_max_idle_time` default `:infinity` (HTTP/1); `:start_pool_metrics?` default false; `:http2` options (`wait_for_server_settings?`, `ping_interval`, `max_connection_age`, jitter). Request options: `:pool_timeout` default 5_000, `:receive_timeout` default 15_000, `:request_timeout` default `:infinity`. ([Finch README/options](https://github.com/sneako/finch#readme))
- Warmth/idle: Finch starts HTTP/1 connections on demand (no eager connect API) and keeps pools alive while supervised; Req notes HTTP/1 pools per `{scheme, host, port}` are "not automatically terminated" unless `pool_max_idle_time` is configured, and shows supervising a custom pool `{Finch, name: MyFinch, pools: %{default: [size: 70]}}` with `finch: [name: MyFinch]` on requests. `connect_options` on a Req request dynamically starts or reuses a Finch pool with given Mint connection options (`:protocols`, `:transport_opts`, `:timeout` default 30_000, `:proxy` etc.). ([Req.Finch](https://github.com/wojtekmach/req/blob/main/lib/req/finch.ex))
- HTTP/2 multiplexing in Finch: `protocols: [:http2]` gives one multiplexing connection per shard; HTTP/2 pools ignore `:size`, use `:count` for multiple connections. Finch's docs note response streaming over HTTP/2 emits chunks "as fast as the server sends them, with no back-pressure", and `{:stream, req_body_fun}` request bodies are not supported on HTTP/2 pools (`{:stream, enumerable}` is).
- Req extras: automatic decoding, redirects, retries (`:max_retries` default 3, exponential backoff with jitter), request/response streaming, `Req.Test`.
- TLS: both go through Mint `transport_opts` (OS CA store on OTP 25+, `:castore` fallback). Req: `connect_options: [transport_opts: [...]]`; Finch: `conn_opts: [transport_opts: [...]]` (Finch adds `timeout: 5_000`, `nodelay: true`, `keepalive: true` defaults for new connections).
- Could not find WebSocket support in Req/Finch: Req advertises HTTP request/response streaming, not a WebSocket client; WebSockets are a Mint/Mint.WebSocket concern.

## Testing tooling

- Bandit as a fake server: Bandit exposes the standard OTP `child_spec`/`start_link`, so it can be started in tests with a Plug (`Bandit.start_link(plug: MyPlug, port: 0, startup_log: false)`); the chosen port is read with `ThousandIsland.listener_info(pid)` returning `{:ok, {ip, port}}`. For WebSocket endpoints, a test Plug calls `WebSockAdapter.upgrade(conn, TestWebSock, state, opts)`, or Bandit can serve `WebSockAdapter.Plug` directly with `impl:`/`state:`. Fresh's own test suite does exactly this: `Fresh.TestServer` starts `{Bandit, plug: Fresh.TestRouter, scheme: :http, port: port}` and its handler is a `WebSock` module. ([Fresh test server](https://github.com/bunopnu/fresh/blob/main/test/support/test_server.ex), [WebSockAdapter docs](https://github.com/phoenixframework/websock_adapter))
- Bandit HTTPS in tests: `scheme: :https` with test `certfile`/`keyfile`, or client TLS options overridden for a locally trusted cert.
- Req.Test: built-in Plug-based HTTP stubs/mocks for Req without a socket: `Req.Test.stub(name, plug)`, `Req.Test.expect(name, count, plug)`, request option `plug: {Req.Test, name}`; concurrent-safe via nimble_ownership, with `Req.Test.allow/3` for spawned processes; helpers `Req.Test.json/2`, `html/2`, `text/2`, `transport_error/2`. Also `Req.request(plug: {MyPlug, opts})` can run a request through any Plug directly. ([Req.Test](https://github.com/wojtekmach/req/blob/main/lib/req/test.ex))
- Conformance/built-in suites referenced by the libraries: Bandit runs Autobahn WebSocket and h2spec in CI; Mint.WebSocket runs Autobahn in CI. These are library-side, not app test helpers.

## Elixir 1.19 notes

- Fresh 0.4.4 is the only candidate whose repo shows no source change since 2024 and an unmerged Elixir 1.19 compatibility PR; its `mix.exs` uses charlist `elixirc_paths` (`~c"lib"`, `~c"test/support"`), which warns on 1.19 and is reported to fail on 1.20.
- WebSockex 0.5.2 (2026-12-07) includes the Elixir 1.19/1.20 bitstring pin-size fixes and OTP 29 test certificate update.
- Mint.WebSocket 1.0.5 fixed an Elixir 1.19+ struct-update warning; Mint 1.12.1 is current.
- Bandit 1.16.0, WebSock 0.5.4 and WebSockAdapter 0.7.2 were all released in Nov/Dec 2026; Bandit declares `~> 1.13`, WebSock/Adapter `~> 1.9`.
- Req 0.8.0-rc.0 requires Elixir 1.18+; Req 0.7.5 is the stable line. Finch 0.25.0 declares `~> 1.15`.

## Primary sources

- hex.pm API: `https://hex.pm/api/packages/<name>` and `https://hex.pm/api/packages/<name>/releases/<version>` (versions, release dates, Elixir requirements). Checked 2026-12-20.
- GitHub API repo/commit/issue endpoints for the repositories listed above (activity, licenses, PR state).
- Bandit docs and source: <https://github.com/mtrudel/bandit>, <https://hex.pm/packages/bandit>
- WebSock / WebSockAdapter: <https://github.com/phoenixframework/websock>, <https://github.com/phoenixframework/websock_adapter>
- Thousand Island: <https://github.com/mtrudel/thousand_island>
- Mint / Mint.WebSocket: <https://github.com/elixir-mint/mint>, <https://github.com/elixir-mint/mint_web_socket>
- Fresh: <https://github.com/bunopnu/fresh>, <https://hex.pm/packages/fresh>
- WebSockex: <https://github.com/dominicletz/websockex>
- Gun: <https://ninenines.eu/docs/en/gun/2.9/manual/gun/>, <https://ninenines.eu/docs/en/gun/2.9/guide/websocket/>
- Req / Finch: <https://github.com/wojtekmach/req>, <https://github.com/sneako/finch>

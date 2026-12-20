# Whether Omnio calls count against the organisation's 3-stream text-to-speech limit

Research for [issue #14](https://github.com/TomGrozev/soniox-openai-bridge/issues/14). Sources consulted on 2026-12-20; all are Soniox first-party pages.

## Question

When the bridge uses Omnio sessions in their own US project with their own API key, do they share the organisation's concurrent text-to-speech stream limit (default 3 streams)? What limits does Omnio have of its own, and how are limits scoped (organisation vs project)?

## Short answer

No, on the documented accounting. Soniox tracks three separate concurrency counters per scope, and Omnio interactions are counted under `interaction_concurrent`, not `tts_concurrent`:

- `transcribe_concurrent`: open Speech-to-Text WebSocket sessions.
- `tts_concurrent`: open Text-to-Speech WebSocket streams and active `POST /tts` REST requests.
- `interaction_concurrent`: connected Soniox Omnio interactions.

[Concurrency limits](https://docs.soniox.com/console/concurrency-limits)

So Omnio sessions consume the organisation/project Omnio interaction limit, while `/v1/audio/speech` traffic consumes the TTS stream/request limit. The default 3 concurrent TTS streams still applies to TTS traffic across the organisation (all projects, organisation limit checked first), and putting Omnio in a separate project does not change that Omnio uses a different counter.

## Evidence

### Concurrency is counted per service

[Concurrency limits](https://docs.soniox.com/console/concurrency-limits):

> Each project and organization has a limit on the number of Speech-to-Text WebSocket sessions and Text-to-Speech WebSocket streams it can have open at the same time, and on the number of Soniox Omnio interactions connected at the same time. Active `POST /tts` REST requests count toward the same `tts_concurrent` limit.

The same page lists the three tracked services under both the `project` and `organization` scopes, and defines them:

- `transcribe_concurrent`: open Speech-to-Text WebSocket sessions.
- `tts_concurrent`: open Text-to-Speech WebSocket streams and active Text-to-Speech REST requests.
- `interaction_concurrent`: connected Soniox Omnio interactions.

[Get concurrency limits API reference](https://docs.soniox.com/api-reference/other/get_concurrency_limits) shows the same three counters under `project` and `organization`, and notes the endpoint is region-scoped.

### Organisation limit is checked first, then project

[Concurrency limits](https://docs.soniox.com/console/concurrency-limits):

> The organization limit is checked first, then the project limit. A request is rejected as soon as one is at its cap, and the `429` response identifies which tier rejected it.

[Limits (Console)](https://docs.soniox.com/console/limits):

> By default, a project uses the organization's quotas. To keep one project from using up your whole quota, go to Project > **Limits** and set a lower value for that project. To undo it, select **Inherit from organization**.

> Each product has **one main limit**, such as the number of Speech-to-Text streams that can run at once. When you raise the main limit, Soniox raises the related limits with it.

[Projects and regions](https://docs.soniox.com/console/projects): a project is a workspace inside an organisation; each project has its own API keys, usage reports, limits, and stored files and transcripts.

### Text-to-speech limits

[Real-time TTS limits & quotas](https://docs.soniox.com/tts/rt/limits-and-quotas):

| Limit | Value | Notes |
| --- | --- | --- |
| Requests per minute | 100 | |
| Concurrent streams | 3 | Maximum number of TTS streams running concurrently across all your WebSocket connections. |
| Concurrent connections | Multiple of concurrent streams | Derived from the concurrent streams limit. |
| Streams per connection | 5 | Fixed. |
| Stream duration | 2 minutes | Fixed. |

[REST TTS limits & quotas](https://docs.soniox.com/tts/rest-api/limits-and-quotas): 100 requests per minute, **3 concurrent requests**, 2-minute audio duration cap. Active `POST /tts` requests count toward the same `tts_concurrent` limit ([Concurrency limits](https://docs.soniox.com/console/concurrency-limits)).

These pages do not themselves name organisation vs project scope; the scope rules are the console pages above (organisation limit checked first; projects inherit organisation quotas unless a lower project cap is set).

### Omnio's own limits

[Omnio limits & quotas](https://docs.soniox.com/omnio/limits-and-quotas):

| Limit | Value |
| --- | --- |
| Concurrent interactions | Organization and project limits |
| Stored interactions | Organization and project limits |
| Interaction requests per minute | Organization and project limits |
| Interaction duration | 1 hour by default, up to 2 hours (`max_duration_ms`) |
| Connection timeout | 60 seconds by default, up to 1 hour (`connect_timeout_ms`) |

The page gives **no numeric default** for concurrent interactions; it only says organisation and project limits, viewable and raisable in the [Soniox Console](https://console.soniox.com/org/limits). Exceeding concurrent interactions is rejected with `limit_exceeded` before the interaction starts. Stored interactions are kept for 30 days and count toward organisation/project limits.

Per-interaction defaults on the same page:

| Limit | Current default |
| --- | --- |
| User text and event content length | 4,000 bytes (UTF-8) |
| User text rate / event rate | 20 messages each per 60 seconds |
| State update rate | 200 messages per 60 seconds |
| Audio message size | 65,536 bytes |
| Instructions and tools size | 32,000 characters shared |
| Number of tools | 64 tools, at most 8 MCP servers |
| Recognition context size | 10,000 characters (`omnio-v1`) |
| Client reference ID length | 256 characters |
| Unread messages | 150 messages |

Omnio is billed separately from the dedicated speech APIs: $2.40 per connected hour with input/output audio included ([Soniox pricing](https://soniox.com/pricing)), while TTS is token-priced at about $0.70 per hour of generated speech.

### Error reporting

[Errors](https://docs.soniox.com/api-reference/errors#limit-exceeded): `limit_exceeded` (HTTP 429) covers several limits; clients read `message`/`error_message` for the specific cause. The concurrent-requests sub-cause says it applies to "streaming workloads such as STT WebSocket, TTS WebSocket, TTS REST, and connected interactions", evaluated on the organisation or project.

## Not stated by any source

- Whether Omnio internally opens TTS WebSocket streams or `POST /tts` requests that would increment `tts_concurrent`. The public concurrency documentation defines `tts_concurrent` as TTS WebSocket streams and TTS REST requests, and counts Omnio only under `interaction_concurrent`; no page says Omnio consumes TTS concurrency.
- The numeric default for Omnio concurrent interactions (only "Organization and project limits").
- Whether the organisation-level concurrency counters are shared across projects in different regions. The API endpoint is described as region-scoped, and Omnio is US-only, so a US Omnio project and a TTS project in another region may see region-scoped organisation counters; the docs do not state this explicitly.

## Implication for the bridge

- The default 3-stream TTS cap applies to the bridge's `/v1/audio/speech` upstream TTS connections (and any `POST /tts` calls) for the whole organisation, regardless of which project in the organisation the key belongs to; a separate project only lets you set a lower project cap. The bridge should cap its own TTS concurrency at or below the configured limit and back off on 429.
- Omnio calls in the separate US project are limited by the organisation/project Omnio concurrent-interaction limit, not by the 3-stream TTS limit. The bridge's `OMNIO_MAX_CALLS` should be sized against the Omnio limit shown in the Console, not against the TTS 3-stream limit.

## Sources

- <https://docs.soniox.com/console/concurrency-limits>
- <https://docs.soniox.com/console/limits>
- <https://docs.soniox.com/console/projects>
- <https://docs.soniox.com/tts/rt/limits-and-quotas>
- <https://docs.soniox.com/tts/rest-api/limits-and-quotas>
- <https://docs.soniox.com/omnio/limits-and-quotas>
- <https://docs.soniox.com/omnio>
- <https://docs.soniox.com/omnio/how-it-works>
- <https://docs.soniox.com/api-reference/other/get_concurrency_limits>
- <https://docs.soniox.com/api-reference/errors#limit-exceeded>
- <https://docs.soniox.com/faq>
- <https://soniox.com/pricing>

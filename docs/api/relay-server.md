---
slug: api/relay-server
title: Relay Server API
description: HTTP and WebSocket API of the RxCode mobile-sync relay (rxcode-relay).
---

# Relay Server API

`rxcode-relay` (`relay-server/`) is a Go WebSocket relay and APNs/FCM
forwarder for the RxCode desktop ↔ mobile sync channel. A configurable queue
backs encrypted replay for personal Agent transcripts. The relay never decrypts
payloads: all sync messages are E2E encrypted between device pairs using
Curve25519 + ChaCha20-Poly1305, and the relay only sees opaque envelopes
(`{v, to, from, nonce, ct}`) plus a destination pubkey.

```bash
# Run locally
go mod tidy
go run . -addr :8787
```

## Endpoints

### `GET /ws?pubkey=<64-hex>`

Upgrades to a WebSocket. The connecting client claims the `pubkey`; the relay
does not verify ownership because the E2E layer already prevents reading or
forging messages. **Drop-on-offline:** if the recipient pubkey isn't currently
connected, the envelope is dropped and the sender receives a `delivery_failed`
notice.

### `GET /agent-messages` and `POST /agent-messages`

The mobile Agent tab reads personal Agent transcript updates from an encrypted
FIFO published by the paired Mac. The queue carries settled transcript updates
and completion markers. Agent photo messages carry an encrypted reference in
replay and live transcript updates. Devices exchange photo bytes through
presigned object storage. The paired connection still delivers live streaming
deltas and transcript baselines after first use or a gap. Both operations
require an RxAuth access token in `Authorization: Bearer <token>` and
`X-Agent-Stream`, a 64-character
lowercase hex capability derived from the pairing secret and conversation
scope. The authenticated RxAuth subject and capability together identify one
queue. Both devices need the same RxAuth account to use this queue. The
relay caches successful account lookups within each replica for up to 30
seconds.

Append with `POST` and a JSON body of `{"id":"<UUID>","envelope":"<base64>"}`.
The envelope contains the existing version, sender and recipient public keys,
nonce, and authenticated ciphertext. The encrypted payload binds the event
ID and belongs to one conversation. A successful response is
`{"cursor":"<opaque>"}`. Retrying the same ID returns its original cursor
and keeps the first envelope, including retries resealed with a new nonce.

Read with `GET` and optional `after` and `limit` parameters. An omitted
`after` starts at the retained head. A known `after` returns entries strictly
after that cursor. The default page size is 16 and the allowed range is
1–64. The response looks like this:

```json
{
  "entries": [{"cursor":"<opaque>","id":"<UUID>","envelope":"<base64>"}],
  "cursor": "<last entry, previous cursor, or empty>",
  "gap": false
}
```

Apply entries in response order and persist the last applied cursor with the
local transcript. An empty up-to-date page repeats the supplied cursor. An
unknown, expired, or trimmed cursor sets `gap: true` and returns a page at
the retained head, if present. Recover the transcript baseline from the Mac
before accepting an incomplete history. The relay exposes up to 24 hours of
updates and retains up to 256 entries or 4 MiB per stream. The decoded
envelope limit and aggregate page envelope budget are 1 MiB each. The
most recent 512 append receipts can survive replay trimming. Idle stream
keys expire after 24 hours without a new append.

Malformed inputs return `400`, invalid tokens return `401`, and oversized
appends return `413`. Write quotas return `429` when the account reaches
16 streams, the relay reaches 512 streams, or retained envelopes reach 32
MiB across queues. The route returns `503` while its selected backing store
is unavailable. Older relays and clients continue to use the paired-device
path. Drivers implement the same API, cursor and retry behavior.

### `POST /push`

The desktop submits APNs or FCM pushes. The optional `provider` field selects
`"apns"` (default) or `"fcm"`. For APNs, `push_type` selects one of three
delivery modes (defaults to `alert`).

**`alert`** — encrypted banner (decrypted on-device by the iOS Notification
Service Extension):

```json
{
  "device_token": "<hex APNs token>",
  "apns_environment": "sandbox",
  "encrypted_alert": "<base64 ciphertext>",
  "category": "permission_request",
  "collapse_id": "<id>"
}
```

**`liveactivity`** — ActivityKit start/update/end push. `apns_payload` is
forwarded verbatim and the topic is suffixed with `.push-type.liveactivity`.
Live Activity content-state is **not** E2E encrypted:

```json
{
  "device_token": "<hex push-to-start or per-activity token>",
  "apns_environment": "sandbox",
  "push_type": "liveactivity",
  "apns_payload": { "aps": { "event": "update", "content-state": {} } },
  "collapse_id": "<id>"
}
```

**`background`** — silent `content-available` push to refresh the home-screen
widget. Body is `{ device_token, apns_environment, push_type: "background",
apns_payload }`, forwarded verbatim at low priority.

**FCM alert** — encrypted Android banner sent as an FCM HTTP v1 data message;
the Android app decrypts `enc` locally:

```json
{
  "provider": "fcm",
  "device_token": "<FCM registration token>",
  "encrypted_alert": "<base64 ciphertext>",
  "category": "permission_request",
  "collapse_id": "<id>"
}
```

The relay signs a JWT with the configured APNs auth key, keeps both sandbox and
production APNs clients alive, and routes each push by `apns_environment`. If
older desktop clients omit the field, `APNS_PRODUCTION` is used as the
compatibility default.

### `GET /healthz`

Liveness probe. Reports the active routing mode as
`"mode": "single-node" | "multi-node"`.

## Configuration

Every option is settable via CLI flag or environment variable; precedence is
**flag > env > `.env` file**.

| Flag | Env var | Purpose |
| --- | --- | --- |
| `-addr` | `RELAY_ADDR` | Listen address (default `:8787`). |
| `-apns-key` | `APNS_KEY_PATH` | Path to a `.p8` auth key file. |
| *(none)* | `APNS_KEY_B64` | `.p8` contents base64-encoded — preferred for env. Wins over `APNS_KEY_PATH`. |
| `-apns-key-id` | `APNS_KEY_ID` | 10-char Key ID from the Apple developer portal. |
| `-apns-team-id` | `APNS_TEAM_ID` | 10-char Team ID. |
| `-apns-topic` | `APNS_TOPIC` | iOS app bundle identifier (e.g. `app.rxlab.rxcodemobile`). |
| `-apns-production` | `APNS_PRODUCTION` | Compatibility default when a push omits `apns_environment`. |
| `-fcm-project-id` | `FCM_PROJECT_ID` | Firebase project ID (optional if present in the service-account JSON). |
| `-fcm-service-account` | `GOOGLE_APPLICATION_CREDENTIALS` | Path to Firebase service-account JSON. |
| *(none)* | `FCM_SERVICE_ACCOUNT_JSON` | Raw Firebase service-account JSON. |
| *(none)* | `FCM_SERVICE_ACCOUNT_B64` | Base64-encoded service-account JSON, preferred for container secrets. |
| `-redis-url` | `REDIS_URL` | Redis URL for the live WebSocket backplane. Empty uses local routing. |
| `-agent-queue-driver` | `AGENT_QUEUE_DRIVER` | Agent transcript replay storage. Defaults to `go`; accepts `redis` and `rabbitmq`. |
| `-agent-queue-redis-url` | `AGENT_QUEUE_REDIS_URL` | Optional separate Redis URL for replay. With the Redis driver, an empty value uses `REDIS_URL`. |
| `-agent-queue-rabbitmq-url` | `AGENT_QUEUE_RABBITMQ_URL` | Required AMQP URL for RabbitMQ replay. |
| `-agent-queue-rabbitmq-stream` | `AGENT_QUEUE_RABBITMQ_STREAM` | Durable stream name. Defaults to `rxcode.agent.queue.v1`. |

### Agent replay queue examples

Use these settings in `.env` or the process environment. The live WebSocket
backplane is configured independently.

```dotenv
# Default, one relay process, no broker
AGENT_QUEUE_DRIVER=go
```

```dotenv
# Shared live routing and replay for multiple relay processes
REDIS_URL=rediss://redis.example:6379/0
AGENT_QUEUE_DRIVER=redis
# Optional separate Redis for replay
# AGENT_QUEUE_REDIS_URL=rediss://agent-redis.example:6379/0
```

```dotenv
# Durable RabbitMQ stream owned by one relay process
AGENT_QUEUE_DRIVER=rabbitmq
AGENT_QUEUE_RABBITMQ_URL=amqps://rabbitmq.example:5671/%2F
AGENT_QUEUE_RABBITMQ_STREAM=rxcode.agent.queue.v1
```

- **Go** keeps entries and retry receipts in one process. A restart clears
  both and existing cursors report a gap. Use one relay replica.
- **Redis** reuses the existing Agent key namespace. Configure durable Redis
  storage and persistence to retain cursors and retry receipts across restarts.
  Use `redis://` for local brokers or `rediss://` for TLS. All relay replicas
  must point to the same replay store. Set `REDIS_URL` separately for
  WebSocket fanout.
- **RabbitMQ** requires a broker with stream queues, AMQP 0-9-1, publisher
  confirms, and a user with configure, write and read access to the stream
  and its writer-lock queue. Use `amqp://` for local brokers or `amqps://`
  with a certificate trusted by the relay. Keep heartbeats enabled. One
  relay process owns a given stream and serves all cursor readers. It
  rebuilds its replay and retry index from the confirmed stream on start and
  reconnect. RabbitMQ also caps the journal at 128 MiB and 24 hours, with
  segment-based reclamation. An unplanned change of stream name or backing
  store requires a fresh cursor and history baseline.

Provide broker credentials through deployment secrets. An invalid driver,
invalid URL, unavailable broker, or failure to acquire the RabbitMQ writer
lock fails startup. A temporary broker outage after startup returns `503`
until the backend is available. Use Redis for rolling multi-replica
deployments. The checked-in Kubernetes configuration explicitly selects
Redis. When upgrading another relay previously using Redis for Agent replay,
set `AGENT_QUEUE_DRIVER=redis` to retain its existing queue.

## Scaling

- **Single-node (default).** Leave `REDIS_URL` unset and run exactly 1 replica;
  routing is in-memory and offline recipients yield a `delivery_failed` notice.
- **Multi-node.** Set `REDIS_URL`. Envelopes whose recipient isn't on the local
  pod are published to the `relay:route` channel; per-pubkey presence keys
  (`relay:presence:*`) keep `delivery_failed` accurate cluster-wide. Scale to
  any replica count with the shared Redis Agent replay driver — no sticky
  sessions required.

Kubernetes manifests for a multi-replica deployment live in `relay-server/k8s/`.

See [Architecture Overview](../architecture/overview) for where the relay fits
in the overall system.

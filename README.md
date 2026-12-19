<p align="center">
  <img src="docs/hero.svg" alt="idempotency_guard: retried API requests run once" width="100%">
</p>

<p align="center">
  <a href="https://rubygems.org/gems/idempotency_guard"><img src="https://img.shields.io/gem/v/idempotency_guard.svg?color=059669" alt="Gem version"></a>
  <a href="https://rubygems.org/gems/idempotency_guard"><img src="https://img.shields.io/gem/dt/idempotency_guard.svg?color=059669" alt="Downloads"></a>
  <a href="https://github.com/radwanalmsora/idempotency_guard/actions/workflows/ci.yml"><img src="https://github.com/radwanalmsora/idempotency_guard/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/ruby-%3E%3D%202.7-CC342D.svg" alt="Ruby 2.7+">
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-green.svg" alt="MIT license"></a>
</p>

**idempotency_guard** is a Rack middleware that makes `POST` and `PATCH` requests safe to retry, using the
`Idempotency-Key` header popularised by Stripe. A client that retries after a timeout or a dropped
connection gets the original response back instead of creating a second payment, a second order or a
second email.

## The problem

Networks fail in the worst possible spot: after your server did the work, before the client heard about it.

<p align="center">
  <img src="docs/retry-sequence.svg" alt="Sequence diagram: the response is lost, the client retries, the guard replays the saved response" width="100%">
</p>

Without protection that retry charges the customer twice. With `idempotency_guard` the retry is answered
from the saved response and your endpoint is not called again.

## Why this gem

| | |
|---|---|
| **Handles the hard cases** | Concurrent retries get `409`, key reuse with a different request gets `422`. |
| **Isolated per client** | Keys are scoped to the caller (Authorization header by default), so users can never see each other's responses. |
| **Safe by default** | Server errors, `429` and incomplete responses are never saved. A crashing request frees its key immediately. |
| **Zero dependencies** | Pure Ruby standard library. Works with any Rack app: Rails, Sinatra, Hanami, Roda. |
| **Pluggable storage** | In-memory for single processes, or any `Rails.cache` compatible store (Redis, Memcached) for many servers. |
| **Streaming friendly** | Response bodies are passed through as they are produced, no waiting for the full body. |
| **Observable** | One hook gives you events for metrics and logs. |
| **Tested** | Real thread race tests and `Rack::Lint` conformance. |

## Install

```ruby
# Gemfile
gem "idempotency_guard"
```

## Quick start

### Any Rack app

```ruby
# config.ru
require "idempotency_guard"

use IdempotencyGuard::Middleware
run MyApp
```

### Rails

Use a shared cache so every server and every worker sees the same keys.

```ruby
# config/application.rb
config.middleware.use IdempotencyGuard::Middleware,
                      store: IdempotencyGuard::Stores::CacheStore.new(Rails.cache),
                      required: true
```

`Rails.cache` should be backed by Redis or Memcached in production. `FileStore` and `MemoryStore` are
only safe for a single process.

### Calling it

Clients send a unique key per logical operation (a UUID v4 works well) and reuse the **same** key when retrying:

```bash
curl -i -X POST https://api.example.com/payments \
  -H "Idempotency-Key: 8e03978e-40d5-43e8-bc93-6894a57f9324" \
  -H "Authorization: Bearer $TOKEN" \
  -d '{"amount": 1000}'
```

Run it a second time and the response comes back with `idempotent-replayed: true`, without your
endpoint running again.

## What happens to each request

<p align="center">
  <img src="docs/request-flow.svg" alt="Flow: new key runs, finished key replays, running key gets 409, different request gets 422" width="100%">
</p>

| Situation | Response |
|---|---|
| New key | Your endpoint runs. The response is saved. |
| Key seen before, same request, finished | Saved response, plus `idempotent-replayed: true`. |
| Key seen before, same request, still running | `409` with `retry-after: 1`. |
| Key seen before, different method, path, query or body | `422`. |
| `required: true` and no key | `400` with code `idempotency_key_required`. |
| Key longer than 255 characters or not printable ASCII | `400` with code `invalid_idempotency_key`. |
| Method not protected, or no key and `required: false` | Passes straight through. |

Error responses are JSON:

```json
{ "error": { "code": "idempotency_key_in_progress", "message": "A request with this Idempotency-Key is still being processed." } }
```

### Concurrent requests

If a client fires the same request twice at once, only one runs. The other is told to come back.

<p align="center">
  <img src="docs/concurrency.svg" alt="Timeline: request B receives 409 while A runs, then a replay after A finishes" width="100%">
</p>

The claim is atomic in every store, so any number of simultaneous requests with one key run your endpoint exactly once.

### What is saved

Saved: every response below `500` except `408`, `425` and `429`, including validation errors such as `422`.
A retry should see the same answer the first request got.

Not saved, so the client can safely try again: `5xx` responses, `408`, `425`, `429`, responses that raised an
exception, file bodies (`to_path`), hijacked connections, responses larger than `max_response_bytes`,
and responses that were not fully delivered (the client disconnected mid-stream).
In all of these the key is freed immediately.

`set-cookie` and `transfer-encoding` are never replayed.

## Options

```ruby
use IdempotencyGuard::Middleware,
    store: IdempotencyGuard::Stores::Memory.new,
    header: "Idempotency-Key",
    methods: %w[POST PATCH],
    ttl: 86_400,
    lock_ttl: 60,
    required: false,
    scope: ->(env) { env["HTTP_AUTHORIZATION"] },
    exclude_headers: %w[set-cookie transfer-encoding],
    max_response_bytes: 1_048_576,
    instrument: nil
```

| Option | Default | Meaning |
|---|---|---|
| `store` | `Stores::Memory.new` | Where keys and responses live. See [Stores](#stores). |
| `header` | `"Idempotency-Key"` | Request header that carries the key. |
| `methods` | `POST`, `PATCH` | Methods that are protected. `GET`, `PUT` and `DELETE` are idempotent by definition, but you can add them. |
| `ttl` | `86_400` (24h) | Seconds a finished response is kept. |
| `lock_ttl` | `60` | Seconds an unfinished request holds its key. Set it **above** your slowest endpoint. If the process dies mid-request, the key unlocks after this time. |
| `required` | `false` | Reject protected requests that have no key with `400`. |
| `scope` | Authorization header | `->(env)` returning what separates one client from another. Hashed before it reaches the store. |
| `exclude_headers` | `set-cookie`, `transfer-encoding` | Response headers that are not saved. |
| `max_response_bytes` | `1_048_576` | Bigger responses are delivered normally but not saved. |
| `instrument` | `nil` | `->(event, info)` called for metrics and logs. |

## Stores

### `Stores::Memory`

Thread-safe, in-process, with a size cap and expiry. Perfect for tests, development and a single server process.

```ruby
IdempotencyGuard::Stores::Memory.new(max_entries: 10_000)
```

### `Stores::CacheStore`

Wraps any object that implements `read`, `write(key, value, expires_in:, unless_exist:)` and `delete`.
That covers `Rails.cache` and every `ActiveSupport::Cache` store. With Redis or Memcached the lock is taken
with an atomic "set if not exists", so it is safe across processes and servers.

```ruby
IdempotencyGuard::Stores::CacheStore.new(Rails.cache, namespace: "idempotency")
```

### Your own store

Any object with these three methods works:

| Method | Returns | Must be |
|---|---|---|
| `claim(key, fingerprint, lock_ttl)` | `[state, response]` where state is `:acquired`, `:in_progress`, `:completed` (with the saved response) or `:mismatch` | **Atomic** |
| `complete(key, fingerprint, response, ttl)` | anything | Replaces the lock with the finished response |
| `release(key)` | anything | Frees the key |

`response` is a plain Hash with string keys (`"status"`, `"headers"`, `"body"`), so it serializes with Marshal or JSON.

## Security

- **Keys are scoped.** By default the `Authorization` header decides who owns a key, and it is hashed with
  SHA-256 before it is used, so credentials never appear in your cache. If you authenticate with cookies or
  sessions, pass your own scope: `scope: ->(env) { env["rack.session"]["user_id"] }`.
- **Without any scope** (for example unauthenticated endpoints) keys are shared by everyone, which is
  usually what you want for public webhooks but never for user data.
- **A key is bound to its request.** The method, path, query string and body are fingerprinted with SHA-256.
  Reusing a key with anything different is rejected rather than answered with the wrong response.
- **Mount order matters.** Put the middleware after authentication so the scope reflects the real caller.

## Observability

```ruby
use IdempotencyGuard::Middleware,
    instrument: ->(event, info) {
      Rails.logger.info("idempotency #{event} key=#{info[:key]}")
      # or: ActiveSupport::Notifications.instrument("idempotency_guard.#{event}", info)
    }
```

| Event | When | Extra info |
|---|---|---|
| `:acquired` | A new key was claimed and the endpoint will run | |
| `:stored` | The response was saved | `status` |
| `:replayed` | A saved response was returned | |
| `:in_progress` | A concurrent retry was answered with `409` | |
| `:mismatch` | A reused key was answered with `422` | |
| `:skipped` | A response was not saved because of its status or type | `status` |
| `:released` | The key was freed without saving | `reason` |
| `:store_error` | The store failed while saving. The client still got its response. | `error` |

A failing hook never affects the request.

## Good to know

- **It is a guarantee about retries, not about crashes.** If your process dies after the side effect but
  before the response is saved, the key unlocks after `lock_ttl` and a retry will run the endpoint again.
  For money movement, also make the operation itself safe (a unique constraint, or a database transaction
  that commits together with your own idempotency record).
- **Choose `lock_ttl` above your slowest request.** If a request outlives its lock, a retry can start in parallel.
- **Bodies are read into memory** to fingerprint them. Use the guard on API endpoints, not on large uploads
  (exclude them with `methods`, or mount the guard only on the API path).
- **Store failures are not hidden.** If the store raises while claiming a key, the error reaches your app,
  because silently skipping protection would defeat its purpose.
- **Multiple servers need a shared store.** `Stores::Memory` only protects within one process.

## Development

```bash
git clone https://github.com/radwanalmsora/idempotency_guard.git
cd idempotency_guard
bundle install
bundle exec rake test
```

## Contributing

Bug reports and pull requests are welcome on
[GitHub](https://github.com/radwanalmsora/idempotency_guard). Please include a test with your change.

## License

Released under the [MIT License](LICENSE.txt).

## [Unreleased]

## [0.3.0] - 2026-12-02

- Detect dropped connections: socket errors, EOF, server `ERROR`, and unanswered keepalive `PING`s move the client to `:disconnected` and emit `:disconnect` with a `reason`
- Add `stale_timeout:` option and `Client#disconnect_reason`
- Writes on a lost connection raise `Yaic::ConnectionError`; pending operations fail fast instead of timing out
- `quit` no longer raises on a dead connection and emits `:disconnect` exactly once
- Socket writes are written completely (partial writes handled) with a write timeout instead of an unflushed queue
- The read loop waits for socket readability instead of polling every millisecond

## [0.1.0] - 2025-11-28

- Initial release

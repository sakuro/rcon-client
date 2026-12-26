## [Unreleased]

### Added

- `timeout:` option for `connect` and `execute`, raising `TimeoutError`. It defaults to 10 seconds; pass `nil` to wait indefinitely.

### Fixed

- `close` no longer raises `NoMethodError` when called before the reader thread has started.
- A failed write now raises `ConnectionError` instead of `Errno::EPIPE` or `IOError`.
- `execute` now raises `ConnectionError` instead of blocking forever when the connection is lost or closed.
- `execute` on a client that is not connected raises `ConnectionError` instead of `NoMethodError`.

## [0.5.0] - 2026-04-23

- Initial release

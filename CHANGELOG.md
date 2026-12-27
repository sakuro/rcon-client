## [Unreleased]

## [0.6.0] - 2026-12-27

### Added

- `timeout:` option for `new` and `open`, limiting `connect` and each response wait in `execute`. Exceeding it raises `TimeoutError`.

### Changed

- **`connect` and `execute` now time out after 10 seconds by default** instead of waiting indefinitely. Pass a larger `timeout:` for slow commands, or `timeout: nil` to restore the previous behaviour.

### Fixed

- `close` no longer raises `NoMethodError` when called before the reader thread has started.
- A failed write now raises `ConnectionError` instead of `Errno::EPIPE` or `IOError`.
- `execute` now raises `ConnectionError` instead of blocking forever when the connection is lost or closed.
- `execute` on a client that is not connected raises `ConnectionError` instead of `NoMethodError`.

## [0.5.0] - 2026-04-23

- Initial release

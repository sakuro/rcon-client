## [Unreleased]

### Fixed

- `close` no longer raises `NoMethodError` when called before the reader thread has started.
- A failed write now raises `ConnectionError` instead of `Errno::EPIPE` or `IOError`.

## [0.5.0] - 2026-04-23

- Initial release

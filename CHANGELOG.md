# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- `Xander.ChainSync` support for Alonzo era blocks. Use `sync_from: :alonzo`
to sync from the start of the Alonzo era (currently supported on the mainnet
and preview networks). On preview, which starts in the Alonzo era, this syncs
from the first block of the chain. Alonzo blocks are passed to `handle_block/2`
with `era: :alonzo`.
- `Xander.ChainSync` support for Babbage era blocks. Use `sync_from: :babbage`
to sync from the start of the Babbage era (currently supported on the mainnet
and preview networks). Blocks passed to `handle_block/2` now include an `:era`
key.
- `Xander.Query` support for retrying connection to node when it is not available.
- `Xander.Transport` module to abstract transport layer details for connecting
to Cardano nodes, providing a unified interface for both Unix socket
connections (via `:gen_tcp`) and SSL connections (via `:ssl`).

### Changed

- `Xander.ChainSync` with `sync_from: :conway` now syncs from the start of the
Conway era on the preprod and preview networks, in addition to mainnet. On
other networks, `start_link/2` logs an error and returns `:ignore`.
`Xander.ChainSync.Ledger.conway_boundary_target/0` is replaced by
`conway_boundary_target/1`, which takes the network and returns
`{:ok, target}` or `{:error, {:unsupported_network, network}}`.
- `run_queries.exs` and `submit_tx.exs` read the network from the
`CARDANO_NETWORK` environment variable (default `preview`), like
`run_chain_sync.exs`.
- Refactored `Xander.Query` to use the new `Xander.Transport` module,
eliminating the need for mini-protocol implementations to handle
transport-specific logic.

- Refactored `Xander.Transaction` to use the new `Xander.Transport` module.

- Refactored `Xander.ChainSync` to use the new `Xander.Transport` module.

### Fixed

- Fix `Xander.ChainSync` accepting Babbage and Conway block headers with the
wrong number of header body fields. A malformed header could give the wrong
field as the block body size. The header body must now have exactly 10
fields, and a header with a different number of fields returns
`{:error, :unsupported_era}`.

- Fix `Xander.ChainSync` staying in the `disconnected` state forever, with
the socket open, when the connection, the handshake or the intersection
fails. It now closes the socket and connects again after 5 seconds, like
`Xander.Query`. A `msgIntersectNotFound` reply no longer logs an
"Unknown response" warning.

- Fix `Xander.ChainSync` passing its internal struct instead of the client
state to `handle_block/2` while catching up to the tip.

- Fix reading multiplexer messages on `Xander.Util.plex/1`. This fix properly
accounts for the Mode bit in the multiplexer which fixes the reading of
protocol ID.

- Fix multiplexer header for outgoing messages. Properly setting the Mode as 1
bit and the mini protocol ID as 15 bits.

## [v0.3.0](https://github.com/wowica/xander/releases/tag/v0.3.0) (2025-08-14)

### Added

- Initial support for ChainSync mini-protocol. 
 - Added `Xander.ChainSync` behaviour with support for 
 `handle_block` and `handle_rollback` callback functions.
 - Support for syncing from either the Conway era boundary, a specific slot and
 block hash, or the current known tip of the chain.
 - Decoding partial block information. Only block number and block body size are
 passed to the `handle_block` client, and slot_number and block_hash are
 passed to the `handle_rollback` callback.

## [v0.2.0](https://github.com/wowica/xander/releases/tag/v0.2.0) (2025-05-08)

### Added

- Support for TxSubmission mini-protocol.
- Integration tests on CI using Yaci DevKit.

## [v0.1.1](https://github.com/wowica/xander/releases/tag/v0.1.1) (2025-02-19)

### Fixed

- Issue where the ledger state tracked by the Query OTP process wouldn't be
updated after establishing a connection. The result was that queries would
always return the same value.

## [v0.1.0](https://github.com/wowica/xander/releases/tag/v0.1.0) (2024-02-17)

### Added

- Establish connection to Cardano node via Unix socket file or Demeter.run URL
- Support for Ledger State Queries:
  * `:get_current_era`
  * `:get_current_block_height`
  * `:get_epoch_number`
  * `:get_current_tip`

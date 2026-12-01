# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Added

- `Xander.ChainSync` resumes from the last block passed to `handle_block/2`
after a reconnect, instead of syncing again from the `sync_from` option. It
keeps the points of the last blocks and sends some of them in
msgFindIntersect, back to the point k = 2160 blocks before the newest one.
When the newest of them is not on the node's chain, `handle_rollback/2` is
called with the intersection point, which can be older than the newest point
that both chains have. The blocks of the node's chain after it are then passed
to `handle_block/2`, also those that were passed before and are still on the
chain, so a client must implement `handle_rollback/2`. When none of them
is on the node's chain, the process connects again every 5 seconds and keeps the
points, because a node that is behind for a short time gives the same reply.
After 60 of these replies in a row (about 5 minutes), it stops with
`{:shutdown, :intersection_not_found}`. But if `handle_block/2` and
`handle_rollback/2` were not called yet, and `sync_from` is not
`{:points, points}`, the process logs an error, connects again after 5 seconds
and uses `sync_from` again. With `{:points, points}`, it stops at the first of
these replies if the node never found one of the points, because the points or
the network can be wrong.
- Blocks passed to `Xander.ChainSync.handle_block/2` include their
`:slot_number` and `:block_hash` (the hex encoded Blake2b-256 hash of the
block header). `Xander.ChainSync.Response.Header` has new `:slot_number` and
`:hash` fields.
- `sync_from: {:points, [{slot, block_hash}, ...]}` option for
`Xander.ChainSync`, to resume from a checkpoint stored by the client, e.g.
after a restart of the application. The points can be in any order. Up to 1,000
points are all sent to the node before the first call of `handle_block/2` or
`handle_rollback/2`, so syncing starts after the newest one that is on the
node's chain. Of a longer list, only the newest 900 points and at most 100 of
the older ones are sent.
- `Xander.ChainSync` connects again when the node does not send the rest of a
message for 30 seconds, for example on a connection that is half open. There is
no timeout when no part of a message has arrived, because at the tip it is
normal to wait for a block. Connecting to the node has a timeout of 10 seconds.
- `Xander.CBOR`, an implementation of CBOR as specified by RFC 8949, with optional
deterministic encoding and strict validity checks. It tells invalid bytes from
incomplete ones. Input that is nested more than 131,072 levels deep is not decoded,
and text that is not valid UTF-8, maps with keys that encode to the same bytes, and a
`DateTime` with a year outside of -9999..9999 are not encoded.
- `:max_in_flight` option for `Xander.ChainSync`, the number of msgRequestNext
pipelined to the node (default 1).
- `:max_message_size` option for `Xander.ChainSync`, the size in bytes of the largest
message that is accepted from the node, or `:infinity` (default 1,048,576, that is
1 MiB). When a message is larger, the process stops with
`{:invalid_message, :message_too_large}`, also while it finds the intersection. The
Constitution limits the body and the header of a block to 127,880 bytes, but a private
network with larger blocks needs a higher value. It is not a hard limit on memory,
because decoding a message can use several hundred times its size. An application
that had a `:max_message_size` of its own in the initial state of its client no longer
gets it.
- `Xander.Messages.find_intersection/1`, which builds a msgFindIntersect with
several points, and `Xander.ChainSync.Intersection.find_intersection/3`,
which sends it.
- `Xander.Blake2b`, a Blake2b-256 implementation about 20 times faster than
the `blake2` package. It is used for transaction and block hashes.
- `Xander.ChainSync` decodes the transactions of Conway era blocks. Blocks
passed to `handle_block/2` now include a `:transactions` key with a list of
`Xander.ChainSync.Transaction` structs (`nil` for Alonzo and Babbage blocks).
Each transaction has its hash, whether it is valid, the inputs it spends, its
outputs (address and value, including native assets), its collateral inputs
and its collateral return output. `Xander.ChainSync.Transaction.consumed_inputs/1`
and `produced_outputs/1` return what a transaction spends and creates
depending on whether it is valid, which can be used to track address
balances. `run_chain_sync.exs` displays this information for each Conway block.
- `Xander.Address` module to encode raw address bytes as Bech32 (Shelley) or
Base58 (Byron) strings.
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

- `Xander.ChainSync.Response.decode/1` returns
`{:ok, %Xander.ChainSync.Response.IntersectNotFound{}}`, with the tip, for
msgIntersectNotFound, instead of `{:error, :intersection_not_found}`.
`Xander.ChainSync.Intersection.find_intersection/3` still returns the error. It
returns `{:error, {:unexpected_point, point}}` when the node finds a point that
was not sent.
- `Xander.ChainSync` with `sync_from: {slot, block_hash}` logs an error and
returns `:ignore` when the point is not valid. A tuple that is not a point was
treated as the tip of the node.
- `Xander.Handshake.Response.validate/1` returns byte strings in the version
table of a msgQueryReply as `%Xander.CBOR.Tag{}` instead of `%CBOR.Tag{}`.
- `Xander.ChainSync` handles each reply from the node in its own event, with
the socket in active mode, instead of reading blocks in a loop while catching
up. One read from the socket can hold several replies, for example when
`:max_in_flight` is more than 1. The process goes back to its mailbox after each
of them, so `:sys.get_state/1` and other system messages are handled between
blocks. The `new_blocks` state is renamed to `syncing`, and the `catching_up`
state now only finds the intersection.
- The `blake2` package is no longer a dependency. `Xander.Blake2b` replaces it.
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

- Elixir 1.18 or later is required.

- A reply to the handshake of more than 65,536 bytes is not decoded.
`Xander.Handshake.propose/4` returns `{:error, :message_too_large}`, and
`Xander.ChainSync`, `Xander.Query` and `Xander.Transaction` connect again after 5
seconds.

- Replaced the `cbor` dependency with `Xander.CBOR`. In the reason of a rejected
transaction, and in the result of a query, byte strings, tags, simple values,
infinities and NaN are now `%Xander.CBOR.Tag{}` structs instead of `%CBOR.Tag{}`.
Their fields are the same. An application that uses the `cbor` package itself must
add it to its own dependencies.

- The results of `Xander.Query` and the IDs of `Xander.Transaction.Hash.get_id/1`
change for some unusual or invalid CBOR, which is not in the replies to the queries
of this library or in valid transactions. Dates and times alone in tag 0, invalid
URIs in tag 32 and bignums that are not a byte string are tags instead of `Date`,
`Time`, `URI` and integers, URIs have no `:authority`, and tag 0 with a year outside
of -9999..9999 in UTC is a tag instead of a `DateTime`. Tags with other invalid content
are no longer an error. Simple values below 32 in two bytes, bignums of more than
131,072 bytes and nesting of more than 131,072 levels are errors.

- When a reply to `Xander.Query` is incomplete or not valid CBOR, or has more bytes
after it, the process closes the connection and connects again at once. The caller
gets `{:error, :parse_failed}`, as before, and the callers that wait get
`{:error, :disconnected}`, because the next bytes could be the reply to another query.

### Fixed

- Fix `Xander.ChainSync` treating any reply to msgFindIntersect that it could
not decode, such as a reply split across two socket reads, as
msgIntersectNotFound. The reply is now read until it is complete, and only
msgIntersectNotFound gives `{:error, :intersection_not_found}`. After other
errors, ChainSync connects again and keeps the points to resume from.
- Fix `Xander.ChainSync` crashing with a `FunctionClauseError` on
`:gen_statem.call/2` while connected or syncing. It now replies
`{:error, :not_supported}`.
- Fix `Xander.ChainSync` stalling, and dropping a block, when the node replies
to msgRequestNext with msgAwaitReply before reaching the tip of the chain.
Nodes send msgAwaitReply whenever they have no block ready (Dingo does so
while its ledger is behind), and the blocks that follow then arrive
right away. ChainSync now keeps requesting and reading blocks after any
msgAwaitReply, instead of expecting another msgAwaitReply after each block.
Other fixes to how messages from the node are read:
  - Bytes received from the node are kept until they form a complete message,
  so messages split across socket reads or multiplexer segments, and reads that
  hold more than one message, are handled without losing data.
  - A reply that takes longer than the receive timeout no longer stalls the
  sync. It is waited for with the socket in active mode.
  - The client state returned by `handle_block/2` and `handle_rollback/2` is
  no longer lost when blocks are received during the move to the
  `new_blocks` state or are split across several reads.
  - The connection is opened again when the node closes it, instead of staying
  disconnected.
  - A message that can't be decoded stops the process with
  `{:invalid_message, reason}`, instead of crashing or waiting for more data.
  This includes messages with an unexpected shape and bytes that are not valid
  CBOR. As a reply to msgFindIntersect, such a message makes the process connect
  again and keep the points to resume from.

- Fix `Xander.ChainSync` crashing when the tip of the node is the origin, that
is, when the node has no blocks.

- Fix `Xander.ChainSync` crashing, or connecting again for no reason, when it
syncs from the tip and the reply to the first msgRequestNext is a msgAwaitReply
or is split across reads. It now gets the tip from the msgIntersectNotFound reply
to a msgFindIntersect with a point that does not exist.

- Fix `Xander.ChainSync` not calling `handle_rollback/2` when the intersection is
older than the last block and the node sends no msgRollBackward to it. It is now
called as soon as the intersection is found.

- Fix `Xander.ChainSync`, `Xander.Query` and `Xander.Transaction` crashing on some
replies to the handshake: a msgQueryReply, invalid CBOR, a trailing byte, and a
refusal in `Xander.Query`. `Xander.Query` and `Xander.Transaction` now close the
socket and connect again after 5 seconds. A reply that is split across reads is now
read until it is complete.

- Fix `Xander.Transaction` staying in the `disconnected` state forever when it
can't connect to the node, when the handshake fails, or when the connection is
lost. It now connects again after 5 seconds, like `Xander.Query`.

- Fix `Xander.Transaction.send/2` never returning when the connection is lost
while the process waits for the node, and the process crashing when it is lost
before the transaction is sent, or over SSL. All the callers that wait now get
`{:error, :disconnected}`. The process also sees at once that the connection is
lost when no transaction is in progress.

- Fix `Xander.Transaction` when the reply of the node is split across reads or
multiplexer segments, for example a large rejection. The caller got
`{:error, :parse_failed}`, and the rest of the reply could become the reply to the
next transaction, or crash the process. The reply is now read until it is complete.
When the rest does not arrive in 30 seconds, or when the node sends an invalid reply
or more than one reply, the process connects again.
`Xander.Transaction.Response.parse_response/1` returns different error reasons for
invalid CBOR.

- Fix `Xander.Transaction` taking data that the node sent before a transaction as
the reply to that transaction. It now closes the connection and connects again.

- Fix `Xander.ChainSync` crashing on a cast or another event that it does not
expect. The event is ignored.

- Fix the recent points of `Xander.ChainSync` after a rollback to a point that has
the same slot as a point of another fork.

- Fix `Xander.ChainSync` stopping at a Conway block whose outer array has an
indefinite length.

- Fix `Xander.ChainSync.start_link/2` raising for an improper list in
`sync_from: {:points, points}`, and the process crashing for an upper-case hash in
`sync_from: {slot, block_hash}`.

- Fix `Xander.Messages` corrupting messages with a payload above 65,535 bytes. They
are split into several multiplexer segments.

- Fix `Xander.ChainSync` accepting messages with a negative slot, block number or
block body size, with a block body size that is not an integer, or with a block
hash that does not have 32 bytes.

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

- Fix `Xander.Query` crashing on a reply with bytes after it, on some invalid CBOR,
and on messages of a socket that is closed already.

- Fix `Xander.Query` giving a caller the result of the query of another caller, or
failing each query from then on, after a reply that was incomplete.

- Fix `Xander.Transaction.Hash.get_id/1`, and the transaction ID returned by
`Xander.Transaction.send/2`, for a transaction body that does not encode back to
the same bytes after decoding, such as a body with items of indefinite length, or a
map with more than 32 keys. The ID is now the hash of the body as it is serialized
in the transaction.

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

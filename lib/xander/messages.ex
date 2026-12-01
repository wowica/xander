defmodule Xander.Messages do
  @moduledoc """
  This module builds protocol messages ready to be sent to the server.
  """

  alias Xander.CBOR

  @mini_protocols %{
    handshake: 0,
    chain_sync: 5,
    local_tx_submission: 6,
    local_state_query: 7,
    local_tx_monitor: 9
  }

  @get_current_block_height [2]
  @get_current_era [0, [2, [1]]]
  @get_epoch_number [0, [0, [6, [1]]]]
  @get_current_tip [3]

  # See the CDDL for details on mapping of messages to numbers.
  # https://github.com/IntersectMBO/ouroboros-network/blob/main/ouroboros-network-protocols/cddl/specs/local-state-query.cddl
  @message_query 3
  @message_acquire [8]
  @message_release [5]

  # See the CDDL for details on mapping of messages to numbers.
  # https://github.com/IntersectMBO/ouroboros-network/blob/main/ouroboros-network-protocols/cddl/specs/local-tx-submission.cddl
  @message_submit_tx 0
  @conway_era 6
  # Tag number 24 (CBOR data item) can be used to tag the embedded
  # byte string as a single data item encoded in CBOR format.
  # https://datatracker.ietf.org/doc/html/rfc8949#embedded-di
  @encoded_cbor_tag 24

  # See the CDDL for details on mapping of messages to numbers.
  # https://github.com/IntersectMBO/ouroboros-network/blob/main/ouroboros-network-protocols/cddl/specs/chain-sync.cddl
  @msg_next_request [0]
  @msg_find_intersection 4

  @doc """
  Acquires a snapshot of the mempool, allowing the protocol to make queries.

  ## Examples

      iex> <<_timestamp::32, msg::binary>> = Xander.Messages.msg_acquire()
      iex> msg
      <<0, 7, 0, 2, 129, 8>>

  """
  def msg_acquire do
    payload = CBOR.encode(@message_acquire)
    frame(@mini_protocols.local_state_query, payload)
  end

  @doc """
  Releases the current snapshot of the mempool, allowing the protocol to return
  to the idle state.

  ## Examples

      iex> <<_timestamp::32, msg::binary>> = Xander.Messages.msg_release()
      iex> msg
      <<0, 7, 0, 2, 129, 5>>

  """
  def msg_release do
    payload = CBOR.encode(@message_release)
    frame(@mini_protocols.local_state_query, payload)
  end

  @doc """
  Builds a static query to get the current era.

  Payload CBOR: [3, [0, [2, [1]]]]
  Payload Bitstring: <<130, 3, 130, 0, 130, 2, 129, 1>>

  ## Examples

    iex> <<_timestamp::32, msg::binary>> = Xander.Messages.get_current_era()
    iex> msg
    <<0, 7, 0, 8, 130, 3, 130, 0, 130, 2, 129, 1>>
  """
  @spec get_current_era() :: binary()
  def get_current_era do
    payload = build_query(@get_current_era)
    bitstring_payload = CBOR.encode(payload)

    frame(@mini_protocols.local_state_query, bitstring_payload)
  end

  @doc """
  Builds a static query to get the current block height.

  Payload CBOR: [3, [2]]
  Payload Bitstring: <<130, 3, 129, 2>>

  ## Examples

    iex> <<_timestamp::32, msg::binary>> = Xander.Messages.get_current_block_height()
    iex> msg
    <<0, 7, 0, 4, 130, 3, 129, 2>>
  """
  @spec get_current_block_height() :: binary()
  def get_current_block_height do
    payload = build_query(@get_current_block_height)
    bitstring_payload = CBOR.encode(payload)

    frame(@mini_protocols.local_state_query, bitstring_payload)
  end

  @doc """
  Builds a static query to get the current epoch number.

  Payload CBOR: [3, [0, [0, [6, [1]]]]]
  Payload Bitstring: <<130, 3, 130, 0, 130, 0, 130, 6, 129, 1>>

  ## Examples

    iex> <<_timestamp::32, msg::binary>> = Xander.Messages.get_epoch_number()
    iex> msg
    <<0, 7, 0, 10, 130, 3, 130, 0, 130, 0, 130, 6, 129, 1>>
  """
  def get_epoch_number do
    payload = build_query(@get_epoch_number)
    bitstring_payload = CBOR.encode(payload)

    frame(@mini_protocols.local_state_query, bitstring_payload)
  end

  @doc """
  Builds a static query to get the current tip of the chain

  Payload CBOR: [3]
  Payload Bitstring: <<129, 3>>

  ## Examples

    iex> <<_timestamp::32, msg::binary>> = Xander.Messages.get_current_tip()
    iex> msg
    <<0, 7, 0, 4, 130, 3, 129, 3>>

  """
  @spec get_current_tip() :: binary()
  def get_current_tip do
    payload = build_query(@get_current_tip)
    bitstring_payload = CBOR.encode(payload)

    frame(@mini_protocols.local_state_query, bitstring_payload)
  end

  @spec transaction(binary()) :: binary()
  def transaction(tx_hex) do
    bitstring_payload =
      tx_hex
      |> Base.decode16!(case: :mixed)
      |> build_transaction()
      |> CBOR.encode()

    frame(@mini_protocols.local_tx_submission, bitstring_payload)
  end

  def next_request() do
    bitstring_payload = CBOR.encode(@msg_next_request)
    frame(@mini_protocols.chain_sync, bitstring_payload)
  end

  # Must be called second on ChainSync
  def find_intersection(slot_no, block_hash) do
    # block_hash nil means sync from genesis.
    point = if block_hash == nil, do: :origin, else: {slot_no, block_hash}
    find_intersection([point])
  end

  @doc """
  Builds a msgFindIntersect message with several points, newest first.

  Each point is `{slot_number, block_hash_bytes}`, or `:origin` for the
  start of the chain. The node replies with the newest point it has on its
  chain.

  ## Examples

      iex> <<_timestamp::32, msg::binary>> = Xander.Messages.find_intersection([{1, <<170>>}, :origin])
      iex> msg
      <<0, 5, 0, 8, 130, 4, 130, 130, 1, 65, 170, 128>>

  """
  @spec find_intersection([{non_neg_integer(), binary()} | :origin]) :: binary()
  def find_intersection(points) when is_list(points) do
    points = Enum.map(points, &encode_point/1)
    bitstring_payload = CBOR.encode([@msg_find_intersection, points])

    frame(@mini_protocols.chain_sync, bitstring_payload)
  end

  # The empty point is the start of the chain.
  defp encode_point(:origin), do: []

  defp encode_point({slot_no, block_hash}) when is_binary(block_hash),
    do: [slot_no, %CBOR.Tag{tag: :bytes, value: block_hash}]

  defp build_query(query), do: [@message_query, query]

  defp build_transaction(tx_binary) do
    tag = %CBOR.Tag{tag: :bytes, value: tx_binary}
    [@message_submit_tx, [@conway_era, %CBOR.Tag{tag: @encoded_cbor_tag, value: tag}]]
  end

  # The payload size of a multiplexer segment has 16 bits.
  @max_segment_size 65_535

  # Splits the payload into multiplexer segments.
  defp frame(mini_protocol_id, <<segment::binary-size(@max_segment_size), rest::binary>>)
       when rest != <<>>,
       do: segment(mini_protocol_id, segment) <> frame(mini_protocol_id, rest)

  defp frame(mini_protocol_id, payload), do: segment(mini_protocol_id, payload)

  # middle 16 bits are: 1 bit == 0 for initiator and 15 bits for the mini protocol ID
  defp segment(mini_protocol_id, payload),
    do: <<
      header_timestamp()::big-32,
      0::1,
      mini_protocol_id::15,
      byte_size(payload)::big-16,
      payload::binary
    >>

  # Returns the lower 32 bits of the system's monotonic time in microseconds
  defp header_timestamp,
    do:
      System.monotonic_time(:microsecond)
      |> Bitwise.band(0xFFFFFFFF)
end

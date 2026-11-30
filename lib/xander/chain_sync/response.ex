defmodule Xander.ChainSync.Response do
  @moduledoc """
  This module is responsible for decoding CBOR responses and parsing them into Ouroboros-specific structs.
  """
  alias Xander.ChainSync.Transaction
  alias Xander.Util

  require Logger

  # See https://www.rfc-editor.org/rfc/rfc8949.html#section-3.4
  @encoded_cbor_data_tag 24

  # Era indexes used by the hard fork combinator when wrapping blocks.
  @supported_eras %{5 => :alonzo, 6 => :babbage, 7 => :conway}

  def parse_response(response) do
    case Util.plex(response) do
      {:ok, %{payload: response_payload}} ->
        decode(response_payload)

      _ ->
        {:error, "Failed to parse response"}
    end
  end

  defmodule Block do
    defstruct [:bytes, :hash, :slot_number]
  end

  defmodule Header do
    @moduledoc """
    A block received in a msgRollForward message.

    `:slot_number` and `:hash` identify the block on the chain. `:hash` is
    the hex encoded Blake2b-256 hash of the original bytes of the block
    header, the same hash that points on the chain refer to.

    `:transactions` holds the decoded transactions of Conway blocks, and is
    `nil` for the other eras.
    """
    defstruct [
      :era,
      :block_body_size,
      :block_number,
      :slot_number,
      :hash,
      :bytes,
      :transactions
    ]
  end

  defmodule IntersectFound do
    @type t() :: %__MODULE__{}
    defstruct [:point, :tip]
  end

  defmodule RollBackward do
    @type t() :: %__MODULE__{}
    defstruct [:point, :tip]
  end

  defmodule RollForward do
    @type t() :: %__MODULE__{}
    defstruct [:header, :tip]
  end

  defmodule AwaitReply do
    @type t() :: %__MODULE__{}
    defstruct []
  end

  @doc """
  Decodes a CBOR payload and returns a Ouroboros-specific struct.
  This function should be used in favor of using CBOR.decode/1 from the CBOR hex package directly.
  """
  @spec decode(cbor :: binary()) ::
          {:ok,
           AwaitReply.t()
           | RollForward.t()
           | RollBackward.t()
           | IntersectFound.t()}
          | {:error, any()}
  def decode(cbor_data) do
    case decode_message(cbor_data) do
      {:ok, message, _rest} -> {:ok, message}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Decodes the first message of a CBOR payload, like `decode/1`, and also
  returns the bytes that follow it.

  Returns `{:error, :incomplete_cbor_data}` when the payload does not hold a
  complete message yet.
  """
  @spec decode_message(cbor :: binary()) ::
          {:ok,
           AwaitReply.t()
           | RollForward.t()
           | RollBackward.t()
           | IntersectFound.t(), binary()}
          | {:error, any()}
  def decode_message(cbor_data) do
    case CBOR.decode(cbor_data) do
      {:ok, message, rest} ->
        with {:ok, parsed} <- parse_message(message), do: {:ok, parsed, rest}

      {:error, _} ->
        {:error, :incomplete_cbor_data}
    end
  end

  defp parse_message([1]), do: {:ok, %AwaitReply{}}

  defp parse_message([2, header, tip]) do
    with {:ok, parsed_header} <- parse_header(header),
         {:ok, parsed_tip} <- parse_block(tip) do
      {:ok, %RollForward{header: parsed_header, tip: parsed_tip}}
    end
  end

  defp parse_message([3, point, tip]) do
    with {:ok, parsed_point} <- parse_point(point),
         {:ok, parsed_block} <- parse_block(tip) do
      {:ok, %RollBackward{point: parsed_point, tip: parsed_block}}
    end
  end

  defp parse_message([5, point, tip]) do
    with {:ok, parsed_point} <- parse_point(point),
         {:ok, parsed_block} <- parse_block(tip) do
      {:ok, %IntersectFound{point: parsed_point, tip: parsed_block}}
    end
  end

  # msgIntersectNotFound: the node has none of the given points.
  defp parse_message([6, _tip]), do: {:error, :intersection_not_found}

  defp parse_message(unknown_response) do
    Logger.warning("Unknown response: #{inspect(unknown_response)}")
    {:error, :unknown_response}
  end

  # Parses a decoded CBOR header into a Header struct.
  # The input should be a decoded CBOR Tag containing the header data.
  defp parse_header(header) do
    %CBOR.Tag{
      tag: @encoded_cbor_data_tag,
      value: %CBOR.Tag{
        tag: :bytes,
        value: header_bytes
      }
    } = header

    # Blocks are wrapped by the hard fork combinator as [era_index, block],
    # where block = [header, tx_bodies, tx_witnesses, aux_data, invalid_txs]
    # and header = [header_body, body_signature].
    with {:ok, [era_index, [[header_body | _] | _] | _], _rest}
         when is_map_key(@supported_eras, era_index) <- CBOR.decode(header_bytes),
         era = Map.fetch!(@supported_eras, era_index),
         {:ok, block_number, slot_number, block_body_size} <-
           parse_header_body(era, header_body),
         {:ok, hash} <- block_hash(header_bytes),
         {:ok, transactions} <- decode_transactions(era, header_bytes) do
      {:ok,
       %Header{
         era: era,
         block_number: block_number,
         slot_number: slot_number,
         hash: hash,
         block_body_size: block_body_size,
         bytes: header_bytes,
         transactions: transactions
       }}
    else
      {:error, {:invalid_transactions, _reason} = error} ->
        Logger.error("Could not decode block transactions: #{inspect(error)}")
        {:error, error}

      {:error, reason} ->
        {:error, reason}

      _unsupported_era ->
        Logger.error(
          "Could not parse block. Only alonzo, babbage and conway era formats are currently supported."
        )

        {:error, :unsupported_era}
    end
  end

  # Alonzo uses the 15-field Shelley header body:
  # [block_number, slot, prev_hash, issuer_vkey, vrf_vkey, nonce_vrf,
  #  leader_vrf, block_body_size, block_body_hash, hot_vkey, sequence_number,
  #  kes_period, sigma, protocol_major, protocol_minor]
  defp parse_header_body(:alonzo, [block_number, slot, _, _, _, _, _, block_body_size | rest])
       when length(rest) == 7,
       do: {:ok, block_number, slot, block_body_size}

  # Babbage and Conway share the same 10-field header body:
  # [block_number, slot, prev_hash, issuer_vkey, vrf_vkey, vrf_result,
  #  block_body_size, block_body_hash, operational_cert, protocol_version]
  defp parse_header_body(era, [block_number, slot, _, _, _, _, block_body_size | rest])
       when era in [:babbage, :conway] and length(rest) == 3,
       do: {:ok, block_number, slot, block_body_size}

  defp parse_header_body(_era, _header_body), do: :unsupported_header_body

  # The block hash is the hash of the original bytes of the header, so the
  # header is not re-encoded.
  defp block_hash(block_bytes) do
    with {:ok, raw_header} <- Transaction.raw_header(block_bytes) do
      {:ok, raw_header |> Xander.Blake2b.hash256() |> Base.encode16(case: :lower)}
    end
  end

  # Transactions are only decoded for Conway blocks.
  defp decode_transactions(:conway, block_bytes) do
    case Transaction.decode_block(block_bytes) do
      {:ok, transactions} -> {:ok, transactions}
      {:error, reason} -> {:error, {:invalid_transactions, reason}}
    end
  end

  defp decode_transactions(_era, _block_bytes), do: {:ok, nil}

  defp parse_block(block) do
    [[slot_number, block_payload], _block_height] = block

    %CBOR.Tag{
      tag: :bytes,
      value: block_bytes
    } = block_payload

    {:ok,
     %Block{
       slot_number: slot_number,
       hash: Base.encode16(block_bytes, case: :lower),
       bytes: block_bytes
     }}
  end

  defp parse_point([]) do
    {:ok, %{}}
  end

  defp parse_point(point) do
    [
      slot_number,
      %CBOR.Tag{tag: :bytes, value: block_bytes}
    ] = point

    rollback_block_hash = Base.encode16(block_bytes, case: :lower)

    {:ok,
     %Block{
       slot_number: slot_number,
       hash: rollback_block_hash,
       bytes: block_bytes
     }}
  end
end

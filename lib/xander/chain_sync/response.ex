defmodule Xander.ChainSync.Response do
  @moduledoc """
  This module is responsible for decoding CBOR responses and parsing them into Ouroboros-specific structs.
  """
  alias Xander.Util

  require Logger

  # See https://www.rfc-editor.org/rfc/rfc8949.html#section-3.4
  @encoded_cbor_data_tag 24

  # Era indexes used by the hard fork combinator when wrapping blocks.
  @supported_eras %{6 => :babbage, 7 => :conway}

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
    defstruct [:era, :block_body_size, :block_number, :bytes]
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
    case CBOR.decode(cbor_data) do
      {:ok, [1], _rest} ->
        {:ok, %AwaitReply{}}

      {:ok, [2, header, tip], _rest} ->
        with {:ok, parsed_header} <- parse_header(header),
             {:ok, parsed_tip} <- parse_block(tip) do
          {:ok, %RollForward{header: parsed_header, tip: parsed_tip}}
        end

      {:ok, [3, point, tip], _rest} ->
        with {:ok, parsed_point} <- parse_point(point),
             {:ok, parsed_block} <- parse_block(tip) do
          {:ok, %RollBackward{point: parsed_point, tip: parsed_block}}
        end

      {:ok, [5, point, tip], _rest} ->
        with {:ok, parsed_point} <- parse_point(point),
             {:ok, parsed_block} <- parse_block(tip) do
          {:ok, %IntersectFound{point: parsed_point, tip: parsed_block}}
        end

      # msgIntersectNotFound: the node has none of the given points.
      {:ok, [6, _tip], _rest} ->
        {:error, :intersection_not_found}

      {:ok, unknown_response, _rest} ->
        Logger.warning("Unknown response: #{inspect(unknown_response)}")
        {:error, :unknown_response}

      {:error, _} ->
        {:error, :incomplete_cbor_data}
    end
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

    case CBOR.decode(header_bytes) do
      # Blocks are wrapped by the hard fork combinator as [era_index, block],
      # where block = [header, tx_bodies, tx_witnesses, aux_data, invalid_txs]
      # and header = [header_body, body_signature].
      # Babbage and Conway share the same 10-field header body:
      # [block_number, slot, prev_hash, issuer_vkey, vrf_vkey, vrf_result,
      #  block_body_size, block_body_hash, operational_cert, protocol_version]
      {:ok, [era_index, [[[block_number, _, _, _, _, _, block_body_size | _] | _] | _] | _],
       _rest}
      when is_map_key(@supported_eras, era_index) ->
        {:ok,
         %Header{
           era: Map.fetch!(@supported_eras, era_index),
           block_number: block_number,
           block_body_size: block_body_size,
           bytes: header_bytes
         }}

      {:ok, _unsupported_era, _rest} ->
        Logger.error(
          "Could not parse block. Only babbage and conway era formats are currently supported."
        )

        {:error, :unsupported_era}

      {:error, reason} ->
        {:error, reason}
    end
  end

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

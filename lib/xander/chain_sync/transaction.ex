defmodule Xander.ChainSync.Transaction do
  @moduledoc """
  Decodes the transactions of a Conway era block.

  Only the information needed to track unspent outputs is decoded: the
  inputs a transaction spends, the outputs it creates and the collateral
  fields. This is enough to build an output indexer that knows the balance
  of each address.

  ## Using the decoded transactions in an indexer

  A transaction is either valid or invalid (its Plutus scripts failed in
  phase 2 validation). The two cases change the ledger differently:

    * a valid transaction spends its `:inputs` and creates its `:outputs`.
    * an invalid transaction spends its `:collateral_inputs` and creates its
      `:collateral_return` output, if it has one. Its `:inputs` and `:outputs`
      are ignored by the ledger.

  `consumed_inputs/1` and `produced_outputs/1` apply these rules. An output
  is referenced by later transactions as the hash of the transaction that
  created it and the output's `:index`.
  """

  alias Xander.CBOR

  defmodule Input do
    @moduledoc """
    A reference to an output created by a previous transaction.
    """
    defstruct [:tx_hash, :index]

    @type t :: %__MODULE__{
            tx_hash: String.t(),
            index: non_neg_integer()
          }
  end

  defmodule Output do
    @moduledoc """
    An output created by a transaction.

    The `:value` holds the amount of lovelace and the native assets of the
    output. Assets are a map of policy id to a map of asset name to quantity,
    with policy ids and asset names hex encoded.
    """
    defstruct [:index, :address, :value]

    @type value :: %{
            lovelace: non_neg_integer(),
            assets: %{String.t() => %{String.t() => pos_integer()}}
          }

    @type t :: %__MODULE__{
            index: non_neg_integer(),
            address: String.t(),
            value: value()
          }
  end

  defstruct [
    :hash,
    :index,
    :valid?,
    inputs: [],
    outputs: [],
    collateral_inputs: [],
    collateral_return: nil
  ]

  @type t :: %__MODULE__{
          hash: String.t(),
          index: non_neg_integer(),
          valid?: boolean(),
          inputs: [Input.t()],
          outputs: [Output.t()],
          collateral_inputs: [Input.t()],
          collateral_return: Output.t() | nil
        }

  # Keys of the Conway transaction body map.
  @inputs_key 0
  @outputs_key 1
  @collateral_inputs_key 13
  @collateral_return_key 16

  # CBOR tag for sets, used by Conway for inputs and collateral inputs.
  @set_tag 258

  # The hard fork combinator wraps a block as [era_index, block].
  @hfc_wrapper_size 2

  # A Conway block is [header, transaction_bodies, transaction_witness_sets,
  # auxiliary_data_set, invalid_transactions].
  @block_size 5

  @doc """
  Returns the inputs that the transaction spends: its inputs when the
  transaction is valid, its collateral inputs when it is not.
  """
  @spec consumed_inputs(t()) :: [Input.t()]
  def consumed_inputs(%__MODULE__{valid?: true, inputs: inputs}), do: inputs
  def consumed_inputs(%__MODULE__{valid?: false, collateral_inputs: inputs}), do: inputs

  @doc """
  Returns the outputs that the transaction creates: its outputs when the
  transaction is valid, its collateral return output (if any) when it is not.
  """
  @spec produced_outputs(t()) :: [Output.t()]
  def produced_outputs(%__MODULE__{valid?: true, outputs: outputs}), do: outputs
  def produced_outputs(%__MODULE__{valid?: false, collateral_return: nil}), do: []
  def produced_outputs(%__MODULE__{valid?: false, collateral_return: output}), do: [output]

  @doc """
  Decodes the transactions of a Conway block.

  Expects the CBOR bytes of a block as sent by the node in a ChainSync
  msgRollForward message, which is wrapped by the hard fork combinator as
  `[era_index, block]`.

  Transaction hashes are computed from the original bytes of each
  transaction body, so they match the hashes used on chain.
  """
  @spec decode_block(binary()) :: {:ok, [t()]} | {:error, term()}
  def decode_block(block_bytes) when is_binary(block_bytes) do
    with {:ok, raw_bodies, invalid_indexes} <- split_block(block_bytes) do
      decode_bodies(raw_bodies, MapSet.new(invalid_indexes))
    end
  end

  @doc """
  Returns the original CBOR bytes of the header of a block
  (`[header_body, body_signature]`).

  Expects the CBOR bytes of a block wrapped by the hard fork combinator as
  `[era_index, block]`, like `decode_block/1`. The block hash is the
  Blake2b-256 hash of these bytes.
  """
  @spec raw_header(binary()) :: {:ok, binary()} | {:error, :invalid_block}
  def raw_header(block_bytes) when is_binary(block_bytes) do
    with {:ok, @hfc_wrapper_size, rest} <- array_header(block_bytes),
         {:ok, _era_index, rest} <- CBOR.decode(rest),
         {:ok, size, rest} when size != 0 <- array_header(rest),
         {:ok, _header, raw_header, _rest} <- raw_item(rest) do
      {:ok, raw_header}
    else
      _ -> {:error, :invalid_block}
    end
  end

  # Walks the block bytes to keep the original bytes of each transaction
  # body. Re-encoding a decoded body could give different bytes (for example
  # with indefinite length arrays) and so a different hash.
  defp split_block(block_bytes) do
    with {:ok, @hfc_wrapper_size, rest} <- array_header(block_bytes),
         {:ok, _era_index, rest} <- CBOR.decode(rest),
         {:ok, block_size, rest} when block_size in [@block_size, :indefinite] <-
           array_header(rest),
         {:ok, _header, rest} <- CBOR.decode(rest),
         {:ok, raw_bodies, rest} <- raw_array_items(rest),
         {:ok, _witness_sets, rest} <- CBOR.decode(rest),
         {:ok, _auxiliary_data, rest} <- CBOR.decode(rest),
         {:ok, invalid_indexes, rest} <- CBOR.decode(rest),
         :ok <- end_of_block(block_size, rest),
         {:ok, invalid_indexes} <- unwrap_list(invalid_indexes) do
      {:ok, raw_bodies, invalid_indexes}
    else
      {:ok, _unexpected_size, _rest} -> {:error, :invalid_block}
      {:error, _reason} -> {:error, :invalid_block}
      :error -> {:error, :invalid_block}
    end
  end

  # A block of indefinite length has a break after its last item.
  defp end_of_block(@block_size, _rest), do: :ok
  defp end_of_block(:indefinite, <<0xFF, _rest::binary>>), do: :ok
  defp end_of_block(:indefinite, _rest), do: :error

  defp decode_bodies(raw_bodies, invalid_indexes) do
    raw_bodies
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {{raw_body, body}, index}, {:ok, acc} ->
      case parse_body(body) do
        {:ok, fields} ->
          tx =
            struct!(
              __MODULE__,
              [
                hash: hash(raw_body),
                index: index,
                valid?: not MapSet.member?(invalid_indexes, index)
              ] ++ fields
            )

          {:cont, {:ok, [tx | acc]}}

        :error ->
          {:halt, {:error, {:invalid_transaction_body, index}}}
      end
    end)
    |> case do
      {:ok, txs} -> {:ok, Enum.reverse(txs)}
      error -> error
    end
  end

  defp parse_body(%{@inputs_key => inputs, @outputs_key => outputs} = body) do
    with {:ok, inputs} <- parse_inputs(inputs),
         {:ok, outputs} <- parse_outputs(outputs),
         {:ok, collateral_inputs} <- parse_inputs(Map.get(body, @collateral_inputs_key, [])),
         {:ok, collateral_return} <-
           parse_collateral_return(Map.get(body, @collateral_return_key), length(outputs)) do
      {:ok,
       [
         inputs: inputs,
         outputs: outputs,
         collateral_inputs: collateral_inputs,
         collateral_return: collateral_return
       ]}
    end
  end

  defp parse_body(_body), do: :error

  defp parse_inputs(inputs) do
    with {:ok, inputs} <- unwrap_list(inputs) do
      map_all(inputs, &parse_input/1)
    end
  end

  defp parse_input([%CBOR.Tag{tag: :bytes, value: <<_::binary-size(32)>> = tx_hash}, index])
       when is_integer(index) and index >= 0 do
    {:ok, %Input{tx_hash: Base.encode16(tx_hash, case: :lower), index: index}}
  end

  defp parse_input(_input), do: :error

  defp parse_outputs(outputs) when is_list(outputs) do
    outputs
    |> Enum.with_index()
    |> map_all(fn {output, index} -> parse_output(output, index) end)
  end

  defp parse_outputs(_outputs), do: :error

  # The collateral return output is referenced by the index that follows the
  # last regular output.
  defp parse_collateral_return(nil, _index), do: {:ok, nil}
  defp parse_collateral_return(output, index), do: parse_output(output, index)

  # Post-Alonzo output: {0: address, 1: value, ? 2: datum_option, ? 3: script_ref}
  defp parse_output(%{0 => address, 1 => value}, index), do: build_output(address, value, index)

  # Legacy output: [address, value, ? datum_hash]
  defp parse_output([address, value | _datum_hash], index),
    do: build_output(address, value, index)

  defp parse_output(_output, _index), do: :error

  defp build_output(%CBOR.Tag{tag: :bytes, value: address}, value, index)
       when byte_size(address) > 0 do
    with {:ok, value} <- parse_value(value) do
      {:ok, %Output{index: index, address: Xander.Address.encode(address), value: value}}
    end
  end

  defp build_output(_address, _value, _index), do: :error

  # value = coin / [coin, multiasset<positive_coin>]
  defp parse_value(lovelace) when is_integer(lovelace) and lovelace >= 0,
    do: {:ok, %{lovelace: lovelace, assets: %{}}}

  defp parse_value([lovelace, multiasset]) when is_integer(lovelace) and lovelace >= 0 do
    with {:ok, assets} <- parse_multiasset(multiasset) do
      {:ok, %{lovelace: lovelace, assets: assets}}
    end
  end

  defp parse_value(_value), do: :error

  # multiasset = {policy_id => {asset_name => quantity}}
  defp parse_multiasset(multiasset) when is_map(multiasset) do
    with {:ok, policies} <- map_all(Map.to_list(multiasset), &parse_policy/1) do
      {:ok, Map.new(policies)}
    end
  end

  defp parse_multiasset(_multiasset), do: :error

  defp parse_policy({%CBOR.Tag{tag: :bytes, value: policy_id}, assets}) when is_map(assets) do
    with {:ok, assets} <- map_all(Map.to_list(assets), &parse_asset/1) do
      {:ok, {Base.encode16(policy_id, case: :lower), Map.new(assets)}}
    end
  end

  defp parse_policy(_policy), do: :error

  defp parse_asset({%CBOR.Tag{tag: :bytes, value: name}, quantity})
       when is_integer(quantity) and quantity >= 0,
       do: {:ok, {Base.encode16(name, case: :lower), quantity}}

  defp parse_asset(_asset), do: :error

  # Sets are encoded either as a plain array or as an array with tag 258.
  defp unwrap_list(%CBOR.Tag{tag: @set_tag, value: list}) when is_list(list), do: {:ok, list}
  defp unwrap_list(list) when is_list(list), do: {:ok, list}
  defp unwrap_list(_value), do: :error

  # Applies fun to each element, stopping at the first element that fails.
  defp map_all(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn element, {:ok, acc} ->
      case fun.(element) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, results} -> {:ok, Enum.reverse(results)}
      :error -> :error
    end
  end

  defp hash(raw_body), do: raw_body |> Xander.Blake2b.hash256() |> Base.encode16(case: :lower)

  # Returns each item of a CBOR array along with its original bytes.
  defp raw_array_items(bytes) do
    case array_header(bytes) do
      {:ok, :indefinite, rest} -> raw_items_until_break(rest, [])
      {:ok, size, rest} -> raw_items(size, rest, [])
      error -> error
    end
  end

  defp raw_items(0, rest, acc), do: {:ok, Enum.reverse(acc), rest}

  defp raw_items(size, bytes, acc) do
    with {:ok, item, raw, rest} <- raw_item(bytes) do
      raw_items(size - 1, rest, [{raw, item} | acc])
    end
  end

  defp raw_items_until_break(<<0xFF, rest::binary>>, acc), do: {:ok, Enum.reverse(acc), rest}

  defp raw_items_until_break(bytes, acc) do
    with {:ok, item, raw, rest} <- raw_item(bytes) do
      raw_items_until_break(rest, [{raw, item} | acc])
    end
  end

  defp raw_item(bytes) do
    with {:ok, item, rest} <- CBOR.decode(bytes) do
      {:ok, item, binary_part(bytes, 0, byte_size(bytes) - byte_size(rest)), rest}
    end
  end

  # Reads the header of a CBOR array (major type 4) and returns its size.
  defp array_header(<<4::3, 31::5, rest::binary>>), do: {:ok, :indefinite, rest}
  defp array_header(<<4::3, size::5, rest::binary>>) when size < 24, do: {:ok, size, rest}
  defp array_header(<<4::3, 24::5, size::8, rest::binary>>), do: {:ok, size, rest}
  defp array_header(<<4::3, 25::5, size::16, rest::binary>>), do: {:ok, size, rest}
  defp array_header(<<4::3, 26::5, size::32, rest::binary>>), do: {:ok, size, rest}
  defp array_header(<<4::3, 27::5, size::64, rest::binary>>), do: {:ok, size, rest}
  defp array_header(_bytes), do: {:error, :expected_array}
end

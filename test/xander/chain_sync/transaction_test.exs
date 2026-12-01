defmodule Xander.ChainSync.TransactionTest do
  use ExUnit.Case, async: true

  alias Xander.CBOR
  alias Xander.ChainSync.Transaction
  alias Xander.ChainSync.Transaction.{Input, Output}

  @conway_era_index 7
  @header [[1, 2, 3, 4, 5, 6, 7, 8, 9, 10], <<>>]

  @tx_hash_a String.duplicate("aa", 32)
  @tx_hash_b String.duplicate("bb", 32)
  @tx_hash_c String.duplicate("cc", 32)

  # An enterprise address on a test network and on mainnet, from CIP-19.
  @testnet_address_hex "609493315cd92eb5d8c4304e67b7e16ae36d61d34502694657811a2c8e"
  @testnet_address "addr_test1vz2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzerspjrlsz"
  @mainnet_address_hex "619493315cd92eb5d8c4304e67b7e16ae36d61d34502694657811a2c8e"
  @mainnet_address "addr1vx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzers66hrl8"

  @policy_id String.duplicate("0f", 28)

  defp bytes(hex), do: %CBOR.Tag{tag: :bytes, value: Base.decode16!(hex, case: :mixed)}
  defp set(items), do: %CBOR.Tag{tag: 258, value: items}
  defp input(tx_hash, index), do: [bytes(tx_hash), index]

  defp block(bodies, invalid_indexes \\ []) do
    CBOR.encode([@conway_era_index, [@header, bodies, [], %{}, invalid_indexes]])
  end

  defp blake2b_256(bytes), do: bytes |> Xander.Blake2b.hash256() |> Base.encode16(case: :lower)

  describe "decode_block/1" do
    test "returns no transactions for an empty block" do
      assert {:ok, []} = Transaction.decode_block(block([]))
    end

    test "decodes a block whose outer array has an indefinite length" do
      bodies = [%{0 => [input(@tx_hash_a, 0)], 1 => [[bytes(@testnet_address_hex), 5]]}]
      parts = Enum.map_join([@header, bodies, [], %{}, [0]], &CBOR.encode/1)
      indefinite = <<0x82, @conway_era_index, 0x9F>> <> parts

      assert {:ok, [%Transaction{valid?: false}] = txs} =
               Transaction.decode_block(indefinite <> <<0xFF>>)

      assert Transaction.decode_block(block(bodies, [0])) == {:ok, txs}

      # No break after the last item, and one item more.
      assert Transaction.decode_block(indefinite) == {:error, :invalid_block}
      assert Transaction.decode_block(indefinite <> <<0, 0xFF>>) == {:error, :invalid_block}
    end

    test "decodes inputs and outputs" do
      body = %{
        0 => set([input(@tx_hash_a, 0), input(@tx_hash_b, 3)]),
        1 => [
          %{0 => bytes(@testnet_address_hex), 1 => 5_000_000},
          %{0 => bytes(@mainnet_address_hex), 1 => 2_000_000, 2 => [0, bytes(@tx_hash_c)]}
        ],
        2 => 170_000
      }

      assert {:ok, [tx]} = Transaction.decode_block(block([body]))

      assert %Transaction{
               index: 0,
               valid?: true,
               inputs: [
                 %Input{tx_hash: @tx_hash_a, index: 0},
                 %Input{tx_hash: @tx_hash_b, index: 3}
               ],
               outputs: [
                 %Output{
                   index: 0,
                   address: @testnet_address,
                   value: %{lovelace: 5_000_000, assets: %{}}
                 },
                 %Output{
                   index: 1,
                   address: @mainnet_address,
                   value: %{lovelace: 2_000_000, assets: %{}}
                 }
               ],
               collateral_inputs: [],
               collateral_return: nil
             } = tx
    end

    test "decodes inputs encoded as a plain array" do
      body = %{0 => [input(@tx_hash_a, 1)], 1 => [], 2 => 0}

      assert {:ok, [%Transaction{inputs: [%Input{tx_hash: @tx_hash_a, index: 1}]}]} =
               Transaction.decode_block(block([body]))
    end

    test "decodes legacy array outputs, with and without a datum hash" do
      body = %{
        0 => set([input(@tx_hash_a, 0)]),
        1 => [
          [bytes(@testnet_address_hex), 1_000_000],
          [bytes(@testnet_address_hex), 3_000_000, bytes(@tx_hash_c)]
        ],
        2 => 0
      }

      assert {:ok, [%Transaction{outputs: [first, second]}]} =
               Transaction.decode_block(block([body]))

      assert %Output{index: 0, address: @testnet_address, value: %{lovelace: 1_000_000}} = first
      assert %Output{index: 1, address: @testnet_address, value: %{lovelace: 3_000_000}} = second
    end

    test "decodes multi-asset values" do
      value = [
        1_500_000,
        %{bytes(@policy_id) => %{bytes("") => 1, bytes("546f6b656e") => 42}}
      ]

      body = %{
        0 => set([input(@tx_hash_a, 0)]),
        1 => [%{0 => bytes(@testnet_address_hex), 1 => value}],
        2 => 0
      }

      assert {:ok, [%Transaction{outputs: [output]}]} = Transaction.decode_block(block([body]))

      assert output.value == %{
               lovelace: 1_500_000,
               assets: %{@policy_id => %{"" => 1, "546f6b656e" => 42}}
             }
    end

    test "decodes collateral inputs and the collateral return output" do
      body = %{
        0 => set([input(@tx_hash_a, 0)]),
        1 => [
          %{0 => bytes(@testnet_address_hex), 1 => 1_000_000},
          %{0 => bytes(@testnet_address_hex), 1 => 2_000_000}
        ],
        2 => 0,
        13 => set([input(@tx_hash_b, 1)]),
        16 => %{0 => bytes(@mainnet_address_hex), 1 => 4_000_000},
        17 => 500_000
      }

      assert {:ok, [tx]} = Transaction.decode_block(block([body]))

      assert tx.collateral_inputs == [%Input{tx_hash: @tx_hash_b, index: 1}]

      # The collateral return output follows the last regular output.
      assert tx.collateral_return == %Output{
               index: 2,
               address: @mainnet_address,
               value: %{lovelace: 4_000_000, assets: %{}}
             }
    end

    test "flags the transactions listed as invalid in the block" do
      bodies =
        for hash <- [@tx_hash_a, @tx_hash_b, @tx_hash_c] do
          %{0 => set([input(hash, 0)]), 1 => [], 2 => 0}
        end

      assert {:ok, txs} = Transaction.decode_block(block(bodies, [1]))
      assert Enum.map(txs, & &1.index) == [0, 1, 2]
      assert Enum.map(txs, & &1.valid?) == [true, false, true]
    end

    test "hashes the original transaction body bytes" do
      body = %{0 => set([input(@tx_hash_a, 0)]), 1 => [], 2 => 0}
      block_bytes = block([body])

      assert {:ok, [%Transaction{hash: hash}]} = Transaction.decode_block(block_bytes)
      assert hash == blake2b_256(CBOR.encode(body))
    end

    test "hashes bodies that use indefinite length arrays as they are on chain" do
      output = CBOR.encode(%{0 => bytes(@testnet_address_hex), 1 => 1_000_000})

      # {0: inputs, 1: [_ output], 2: fee}, with an indefinite length outputs
      # array. Encoding the decoded body again would give a definite length
      # array and so a different hash.
      raw_body =
        <<0xA3>> <>
          CBOR.encode(0) <>
          CBOR.encode(set([input(@tx_hash_a, 0)])) <>
          CBOR.encode(1) <>
          <<0x9F>> <> output <> <<0xFF>> <> CBOR.encode(2) <> CBOR.encode(0)

      # Block with an indefinite length array of transaction bodies.
      block_bytes =
        <<0x82>> <>
          CBOR.encode(@conway_era_index) <>
          <<0x85>> <>
          CBOR.encode(@header) <>
          <<0x9F>> <>
          raw_body <> <<0xFF>> <> CBOR.encode([]) <> CBOR.encode(%{}) <> CBOR.encode([])

      assert {:ok, [tx]} = Transaction.decode_block(block_bytes)
      assert tx.hash == blake2b_256(raw_body)

      {:ok, decoded_body, ""} = CBOR.decode(raw_body)
      refute tx.hash == blake2b_256(CBOR.encode(decoded_body))

      assert [%Output{index: 0, address: @testnet_address}] = tx.outputs
    end

    test "returns an error for a transaction body without outputs" do
      body = %{0 => set([input(@tx_hash_a, 0)]), 2 => 0}

      assert {:error, {:invalid_transaction_body, 0}} = Transaction.decode_block(block([body]))
    end

    test "returns an error for a malformed input" do
      body = %{0 => set([[bytes("abcd"), 0]]), 1 => [], 2 => 0}

      assert {:error, {:invalid_transaction_body, 0}} = Transaction.decode_block(block([body]))
    end

    test "returns an error for bytes that are not a block" do
      assert {:error, :invalid_block} = Transaction.decode_block(CBOR.encode([7, [@header]]))
      assert {:error, :invalid_block} = Transaction.decode_block(CBOR.encode(%{}))
      assert {:error, :invalid_block} = Transaction.decode_block(<<0x82, 0x07>>)
    end
  end

  describe "decode_block/1 with a block from the preview network" do
    # Block 2344119 of the preview network, as sent by a node in a ChainSync
    # msgRollForward message.
    @block_bytes File.read!(
                   Path.join(__DIR__, "../../fixtures/preview_conway_block_2344119.cbor")
                 )

    test "decodes the transaction" do
      assert {:ok, [tx]} = Transaction.decode_block(@block_bytes)

      assert tx.hash == "80395503d02e26e3842c42d2610a41c6404c8c9a8218cf9a39e7ebb429f31a73"
      assert tx.index == 0
      assert tx.valid?

      assert tx.inputs == [
               %Input{
                 tx_hash: "8fb0bd04b91b16825470d0648dce1c48b9794b2f523942e94801a185c63eca4b",
                 index: 0
               },
               %Input{
                 tx_hash: "f4627ec3caab1ddf4298f07079b6af97ad5fa415611f552dc8679235291165f3",
                 index: 0
               }
             ]

      script_address = "addr_test1wruy35kumnu7lwsarjycq965mvvfp88ygeg0jzyr9vvry2cfu9u6c"

      wallet_address =
        "addr_test1qz8576c3ra3wpcvq43ac6tyjavsxg0ljfdmj999auux35r5j2hwax7w5ku9pfzwquc6kkn70u45teq0jrp9khwmh86pqwzg6sz"

      assert tx.outputs == [
               %Output{
                 index: 0,
                 address: script_address,
                 value: %{
                   lovelace: 5_000_000,
                   assets: %{
                     "f848d2dcdcf9efba1d1c89801754db18909ce44650f908832b18322b" => %{
                       # "ADA Handle Settings"
                       "4144412048616e646c652053657474696e6773" => 1
                     }
                   }
                 }
               },
               %Output{
                 index: 1,
                 address: script_address,
                 value: %{lovelace: 39_203_760, assets: %{}}
               },
               %Output{
                 index: 2,
                 address: wallet_address,
                 value: %{lovelace: 9_961_094_326, assets: %{}}
               }
             ]

      assert tx.collateral_inputs == [
               %Input{
                 tx_hash: "8fb0bd04b91b16825470d0648dce1c48b9794b2f523942e94801a185c63eca4b",
                 index: 0
               }
             ]

      assert tx.collateral_return == %Output{
               index: 3,
               address: wallet_address,
               value: %{lovelace: 8_947_129, assets: %{}}
             }
    end
  end

  describe "consumed_inputs/1 and produced_outputs/1" do
    setup do
      output = %Output{index: 0, address: @testnet_address, value: %{lovelace: 1, assets: %{}}}
      collateral_return = %Output{output | index: 1}

      tx = %Transaction{
        hash: @tx_hash_c,
        index: 0,
        valid?: true,
        inputs: [%Input{tx_hash: @tx_hash_a, index: 0}],
        outputs: [output],
        collateral_inputs: [%Input{tx_hash: @tx_hash_b, index: 0}],
        collateral_return: collateral_return
      }

      %{tx: tx}
    end

    test "a valid transaction spends its inputs and creates its outputs", %{tx: tx} do
      assert Transaction.consumed_inputs(tx) == tx.inputs
      assert Transaction.produced_outputs(tx) == tx.outputs
    end

    test "an invalid transaction spends its collateral and creates its collateral return",
         %{tx: %Transaction{} = tx} do
      tx = %Transaction{tx | valid?: false}

      assert Transaction.consumed_inputs(tx) == tx.collateral_inputs
      assert Transaction.produced_outputs(tx) == [tx.collateral_return]
    end

    test "an invalid transaction without a collateral return creates no outputs",
         %{tx: %Transaction{} = tx} do
      tx = %Transaction{tx | valid?: false, collateral_return: nil}

      assert Transaction.produced_outputs(tx) == []
    end
  end
end

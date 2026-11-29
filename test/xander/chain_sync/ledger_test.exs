defmodule Xander.ChainSync.LedgerTest do
  use ExUnit.Case, async: true

  alias Xander.ChainSync.Ledger
  alias Xander.ChainSync.Ledger.IntersectionTarget

  describe "conway_boundary_target/1" do
    for {network, slot, hash} <- [
          {:mainnet, 133_660_799,
           "e757d57eb8dc9500a61c60a39fadb63d9be6973ba96ae337fd24453d4d15c343"},
          {:preprod, 68_774_372,
           "36f5b4a370c22fd4a5c870248f26ac72c0ac0ecc34a42e28ced1a4e15136efa4"},
          {:preview, 55_814_394,
           "bdd4baa2c81d0500a695f836332193ea06c2ce364e585057142220fc0782144c"}
        ] do
      test "returns the last babbage block on #{network} as intersection target" do
        assert {:ok, %IntersectionTarget{} = target} =
                 Ledger.conway_boundary_target(unquote(network))

        assert target.slot == unquote(slot)
        assert target.block_hash == unquote(hash)
        assert target.block_bytes == Base.decode16!(target.block_hash, case: :lower)
        assert byte_size(target.block_bytes) == 32
      end
    end

    test "returns error for networks without a known boundary" do
      assert {:error, {:unsupported_network, :sanchonet}} =
               Ledger.conway_boundary_target(:sanchonet)

      assert {:error, {:unsupported_network, :yaci_devkit}} =
               Ledger.conway_boundary_target(:yaci_devkit)
    end

    test "lists supported networks" do
      assert Enum.sort(Ledger.conway_supported_networks()) == [:mainnet, :preprod, :preview]
    end
  end

  describe "babbage_boundary_target/1" do
    for {network, slot, hash} <- [
          {:mainnet, 72_316_796,
           "c58a24ba8203e7629422a24d9dc68ce2ed495420bf40d9dab124373655161a20"},
          {:preview, 259_180, "0ad91d3bbe350b1cfa05b13dba5263c47c5eca4f97b3a3105eba96416785a487"}
        ] do
      test "returns the last alonzo block on #{network} as intersection target" do
        assert {:ok, %IntersectionTarget{} = target} =
                 Ledger.babbage_boundary_target(unquote(network))

        assert target.slot == unquote(slot)
        assert target.block_hash == unquote(hash)
        assert target.block_bytes == Base.decode16!(target.block_hash, case: :lower)
        assert byte_size(target.block_bytes) == 32
      end
    end

    test "returns error for networks without a known boundary" do
      assert {:error, {:unsupported_network, :sanchonet}} =
               Ledger.babbage_boundary_target(:sanchonet)

      assert {:error, {:unsupported_network, :preprod}} =
               Ledger.babbage_boundary_target(:preprod)
    end

    test "lists supported networks" do
      assert Enum.sort(Ledger.babbage_supported_networks()) == [:mainnet, :preview]
    end
  end

  describe "alonzo_boundary_target/1" do
    test "returns the last mary block on mainnet as intersection target" do
      assert {:ok, %IntersectionTarget{} = target} = Ledger.alonzo_boundary_target(:mainnet)

      assert target.slot == 39_916_796

      assert target.block_hash ==
               "e72579ff89dc9ed325b723a33624b596c08141c7bd573ecfff56a1f7229e4d09"

      assert target.block_bytes == Base.decode16!(target.block_hash, case: :lower)
      assert byte_size(target.block_bytes) == 32
    end

    test "returns the genesis target on preview, which starts in the alonzo era" do
      assert {:ok, target} = Ledger.alonzo_boundary_target(:preview)
      assert target == Ledger.genesis_target()
    end

    test "returns error for networks without a known boundary" do
      assert {:error, {:unsupported_network, :sanchonet}} =
               Ledger.alonzo_boundary_target(:sanchonet)

      assert {:error, {:unsupported_network, :preprod}} =
               Ledger.alonzo_boundary_target(:preprod)
    end

    test "lists supported networks" do
      assert Enum.sort(Ledger.alonzo_supported_networks()) == [:mainnet, :preview]
    end
  end

  describe "custom_point_target/2" do
    test "creates intersection target with given slot and hash" do
      slot = 100_000
      hash = "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890"

      target = Ledger.custom_point_target(slot, hash)

      assert %IntersectionTarget{} = target
      assert target.slot == slot
      assert target.block_hash == hash
    end

    test "decodes block_hash to block_bytes" do
      slot = 50_000
      hash = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

      target = Ledger.custom_point_target(slot, hash)

      expected_bytes = Base.decode16!(hash, case: :lower)
      assert target.block_bytes == expected_bytes
    end

    test "requires lowercase hex hash" do
      slot = 75_000
      uppercase_hash = "ABCDEF1234567890ABCDEF1234567890ABCDEF1234567890ABCDEF1234567890"

      # Function uses case: :lower, so uppercase will raise
      assert_raise ArgumentError, fn ->
        Ledger.custom_point_target(slot, uppercase_hash)
      end
    end
  end

  describe "genesis_target/0" do
    test "returns intersection target with all nil values" do
      target = Ledger.genesis_target()

      assert %IntersectionTarget{} = target
      assert target.slot == nil
      assert target.block_hash == nil
      assert target.block_bytes == nil
    end

    test "represents the origin/genesis point" do
      target = Ledger.genesis_target()

      assert target == %IntersectionTarget{slot: nil, block_hash: nil, block_bytes: nil}
    end
  end
end

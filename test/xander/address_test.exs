defmodule Xander.AddressTest do
  use ExUnit.Case, async: true
  doctest Xander.Address

  alias Xander.Address

  # Test vectors from CIP-19.
  @payment_key_hash "9493315cd92eb5d8c4304e67b7e16ae36d61d34502694657811a2c8e"
  @stake_key_hash "337b62cfff6403a06a3acbc34f8c46003c69fe79a3628cefa9c47251"

  defp encode_hex(hex), do: hex |> Base.decode16!(case: :lower) |> Address.encode()

  describe "encode/1" do
    test "encodes a mainnet base address" do
      assert encode_hex("01" <> @payment_key_hash <> @stake_key_hash) ==
               "addr1qx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzer3n0d3vllmyqwsx5wktcd8cc3sq835lu7drv2xwl2wywfgse35a3x"
    end

    test "encodes a testnet base address" do
      assert encode_hex("00" <> @payment_key_hash <> @stake_key_hash) ==
               "addr_test1qz2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzer3n0d3vllmyqwsx5wktcd8cc3sq835lu7drv2xwl2wywfgs68faae"
    end

    test "encodes enterprise addresses" do
      assert encode_hex("61" <> @payment_key_hash) ==
               "addr1vx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzers66hrl8"

      assert encode_hex("60" <> @payment_key_hash) ==
               "addr_test1vz2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzerspjrlsz"
    end

    test "encodes reward addresses with the stake prefix" do
      assert encode_hex("e1" <> @stake_key_hash) ==
               "stake1uyehkck0lajq8gr28t9uxnuvgcqrc6070x3k9r8048z8y5gh6ffgw"

      assert encode_hex("e0" <> @stake_key_hash) ==
               "stake_test1uqehkck0lajq8gr28t9uxnuvgcqrc6070x3k9r8048z8y5gssrtvn"
    end

    test "encodes byron addresses as base58" do
      assert encode_hex(
               "82d818582183581cba970ad36654d8dd8f74274b733452ddeab9a62a397746be3c42ccdda0001a9026da5b"
             ) == "Ae2tdPwUPEZFRbyhz3cpfC2CumGzNkFBN2L42rcUc2yjQpEkxDbkPodpMAi"
    end
  end

  describe "base58_encode/1" do
    test "keeps leading zero bytes as ones" do
      assert Address.base58_encode(<<0, 0, 0>>) == "111"
      assert Address.base58_encode(<<0, 57>>) == "1z"
      assert Address.base58_encode(<<58>>) == "21"
    end
  end
end

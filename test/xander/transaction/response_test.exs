defmodule Xander.Transaction.ResponseTest do
  use ExUnit.Case

  alias Xander.CBOR
  alias Xander.Transaction.Response

  doctest Xander.Transaction.Response

  defp bytes(value), do: %CBOR.Tag{tag: :bytes, value: value}

  describe "decode_payload/1" do
    test "returns that each part of a response is incomplete" do
      for response <- [[1], [2, [6, bytes(<<1::256>>), %{1 => "text"}]], [2, []]] do
        payload = CBOR.encode(response)

        for size <- 0..(byte_size(payload) - 1) do
          assert Response.decode_payload(binary_part(payload, 0, size)) ==
                   {:error, :incomplete_cbor_data}
        end

        assert {:ok, _response, "rest"} = Response.decode_payload(payload <> "rest")
      end
    end

    test "returns an error when more bytes can't complete the response" do
      for {payload, reason} <- [
            {<<0xFF>>, {:invalid_cbor, :unexpected_break}},
            {<<0x1C>>, {:invalid_cbor, :reserved_additional_information}},
            {<<0x82, 0x02, 0xFF>>, {:invalid_cbor, :unexpected_break}},
            {CBOR.encode([3]), :disconnected},
            {CBOR.encode([1, 2]), :unknown_response},
            {CBOR.encode([2]), :unknown_response},
            {CBOR.encode([2, 1, 2]), :unknown_response},
            {CBOR.encode("text"), :unknown_response}
          ] do
        assert Response.decode_payload(payload) == {:error, reason}
      end
    end

    # Fixed bytes and explicit terms, so that this does not depend on the encoder.
    # A rejection is 82 02 (array(2), 2) and then the reason. `===` tells 1 from 1.0.
    test "returns the reason of a rejection as Xander.CBOR decodes it" do
      for {reason_hex, expected} <- [
            # Byte strings and text.
            {"4a696e76616c6964207478", bytes("invalid tx")},
            {"40", bytes("")},
            {"6a696e76616c6964207478", "invalid tx"},
            # [h'01', [h'02'], "text", 1, -1, null, true, 1.5]
            {"88 4101 814102 6474657874 01 20 f6 f5 f93e00",
             [bytes(<<1>>), [bytes(<<2>>)], "text", 1, -1, nil, true, 1.5]},
            # Indefinite-length list: [_ [0, h'0708'], []]
            {"9f 8200420708 80 ff", [[0, bytes(<<7, 8>>)], []]},
            # {h'6b6579': h'76616c7565', 1: [{2: h'6e6573746564'}]}
            {"a2 436b6579 4576616c7565 01 81 a1 02 466e6573746564",
             %{bytes("key") => bytes("value"), 1 => [%{2 => bytes("nested")}]}},
            # Tag 24, and tag 258 (a set) of tag 30 (a rational).
            {"d818 420102", %CBOR.Tag{tag: 24, value: bytes(<<1, 2>>)}},
            {"d90102 81 d81e 820102",
             %CBOR.Tag{tag: 258, value: [%CBOR.Tag{tag: 30, value: [1, 2]}]}},
            # Floats in 2, 4 and 8 bytes.
            {"f93e00", 1.5},
            {"fa3fc00000", 1.5},
            {"fb3ff199999999999a", 1.1},
            {"f97c00", %CBOR.Tag{tag: :float, value: :inf}},
            {"fa7f800000", %CBOR.Tag{tag: :float, value: :inf}},
            {"fb7ff0000000000000", %CBOR.Tag{tag: :float, value: :inf}},
            {"f9fc00", %CBOR.Tag{tag: :float, value: :"-inf"}},
            {"f97e00", %CBOR.Tag{tag: :float, value: :nan}},
            # Tag 0 of the text "2026-12-01T10:00:00Z" (20 = 0x14 bytes).
            {"c0 74 323032362d31322d30315431303a30303a30305a", ~U[2026-12-01 10:00:00Z]},
            # Integers, and bignums: 2^64 and -1 - 2^64.
            {"1903e8", 1000},
            {"3903e7", -1000},
            {"c2 49 010000000000000000", 18_446_744_073_709_551_616},
            {"c3 49 010000000000000000", -18_446_744_073_709_551_617},
            # Empty list and map, null and booleans.
            {"80", []},
            {"a0", %{}},
            {"f6", nil},
            {"f4", false},
            {"f5", true}
          ] do
        payload = Base.decode16!("8202" <> String.replace(reason_hex, " ", ""), case: :lower)

        assert {:ok, {:rejected, reason}, ""} = Response.decode_payload(payload)
        assert reason === expected
      end
    end
  end

  test "parse_response/1 returns an error for bytes after the response" do
    response = Xander.Util.plex_encode(CBOR.encode([1]) <> CBOR.encode([1]))
    assert Response.parse_response(response) == {:error, :trailing_bytes}
  end
end

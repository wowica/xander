defmodule Xander.Transaction.ResponseTest do
  use ExUnit.Case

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

    # The clients match on %CBOR.Tag{}.
    test "returns the reason of a rejection as the cbor package decodes it" do
      for reason <- [
            bytes("invalid tx"),
            [bytes(<<1>>), [bytes(<<2>>)], "text", 1, -1, nil, true, 1.5],
            %{bytes("key") => bytes("value"), 1 => [%{2 => bytes("nested")}]},
            %CBOR.Tag{tag: 24, value: bytes(<<1, 2>>)},
            %CBOR.Tag{tag: 258, value: [%CBOR.Tag{tag: 30, value: [1, 2]}]},
            %CBOR.Tag{tag: :float, value: :inf},
            ~U[2026-12-01 10:00:00Z],
            0x1_0000_0000_0000_0000,
            []
          ] do
        payload = CBOR.encode([2, reason])
        {:ok, [2, expected], ""} = CBOR.decode(payload)
        assert Response.decode_payload(payload) == {:ok, {:rejected, expected}, ""}
      end
    end
  end

  test "parse_response/1 returns an error for bytes after the response" do
    response = Xander.Util.plex_encode(CBOR.encode([1]) <> CBOR.encode([1]))
    assert Response.parse_response(response) == {:error, :trailing_bytes}
  end
end

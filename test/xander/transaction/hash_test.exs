defmodule Xander.Transaction.HashTest do
  use ExUnit.Case

  alias Xander.CBOR
  alias Xander.Transaction.Hash

  doctest Xander.Transaction.Hash

  # A transaction is [body, witness_set, is_valid, auxiliary_data].
  @rest_of_transaction <<0xA0, 0xF5, 0xF6>>

  defp transaction_id(transaction),
    do: transaction |> Base.encode16(case: :lower) |> Hash.get_id()

  defp hash(bytes), do: bytes |> Xander.Blake2b.hash256() |> Base.encode16(case: :lower)

  describe "get_id/1" do
    test "hashes the bytes of the body as they are in the transaction" do
      many_keys = for key <- 0..40, into: <<>>, do: CBOR.encode(key) <> CBOR.encode(0)

      for {name, body} <- [
            {"shortest encoding", <<0xA1, 0x02, 0x18, 0x64>>},
            {"argument longer than needed", <<0xA1, 0x02, 0x1A, 0x64::32>>},
            {"array of indefinite length", <<0xA1, 0x01, 0x9F, 0x00, 0xFF>>},
            {"map of indefinite length", <<0xBF, 0x02, 0x00, 0xFF>>},
            {"byte string of indefinite length", <<0xA1, 0x07, 0x5F, 0x41, 0xAA, 0xFF>>},
            {"keys in another order", <<0xA2, 0x02, 0x00, 0x01, 0x00>>},
            {"more than 32 keys", <<0xB8, 41>> <> many_keys},
            {"empty body", <<0xA0>>}
          ] do
        transaction = <<0x84>> <> body <> @rest_of_transaction
        assert transaction_id(transaction) == hash(body), name
      end
    end

    test "accepts each encoding of the array around the body" do
      body = <<0xA1, 0x02, 0x00>>

      for {head, tail} <- [
            {<<0x84>>, <<>>},
            {<<0x98, 4>>, <<>>},
            {<<0x99, 4::16>>, <<>>},
            {<<0x9A, 4::32>>, <<>>},
            {<<0x9B, 4::64>>, <<>>},
            {<<0x9F>>, <<0xFF>>}
          ] do
        assert transaction_id(head <> body <> @rest_of_transaction <> tail) == hash(body)
      end
    end

    test "returns nil for what is not a transaction" do
      for bytes <- [
            <<>>,
            <<0x80>>,
            <<0x9F, 0xFF>>,
            <<0xA0>>,
            <<0x84, 0xA0>>,
            <<0xFF>>,
            <<0x84, 0xA0>> <> @rest_of_transaction <> <<0x00>>
          ] do
        assert transaction_id(bytes) == nil
      end

      assert Hash.get_id("not hex") == nil
    end
  end
end

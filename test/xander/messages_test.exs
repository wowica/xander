defmodule Xander.MessagesTest do
  use ExUnit.Case

  alias Xander.CBOR
  alias Xander.Messages

  doctest Xander.Messages

  # The payload size of a multiplexer segment has 16 bits.
  test "splits a payload that does not fit in one multiplexer segment" do
    # Each point has 36 bytes or more.
    for count <- [1, 1_000, 1_800, 4_000, 8_000] do
      points = for slot <- count..1//-1, do: {slot, <<slot::256>>}
      segments = points |> Messages.find_intersection() |> segments()

      assert Enum.all?(segments, fn {protocol, payload} ->
               protocol == 5 and byte_size(payload) in 1..65_535
             end)

      payload = Enum.map_join(segments, &elem(&1, 1))
      assert length(segments) == ceil(byte_size(payload) / 65_535)
      assert {:ok, [4, decoded], ""} = CBOR.decode(payload)
      assert Enum.map(decoded, fn [slot, tag] -> {slot, tag.value} end) == points
    end
  end

  # Fixed bytes, so that this does not depend on the CBOR decoder.
  test "builds the exact bytes of a transaction submission" do
    <<_timestamp::32, 0, 6, size::16, payload::binary>> = Messages.transaction("84A0a0f5f6")

    assert Base.encode16(payload, case: :lower) == "82008206d8184584a0a0f5f6"
    assert size == byte_size(payload)
  end

  defp segments(
         <<_::32, 0::1, protocol::15, size::16, payload::binary-size(size), rest::binary>>
       ),
       do: [{protocol, payload} | segments(rest)]

  defp segments(<<>>), do: []
end

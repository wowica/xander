defmodule Xander.MessagesTest do
  use ExUnit.Case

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

  defp segments(
         <<_::32, 0::1, protocol::15, size::16, payload::binary-size(size), rest::binary>>
       ),
       do: [{protocol, payload} | segments(rest)]

  defp segments(<<>>), do: []
end

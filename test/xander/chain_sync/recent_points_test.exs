defmodule Xander.ChainSync.RecentPointsTest do
  use ExUnit.Case, async: true

  alias Xander.ChainSync.RecentPoints
  alias Xander.Messages

  defp point(n), do: {n * 20, String.duplicate(Integer.to_string(rem(n, 10)), 64)}

  # Recent points of blocks 0..n, newest first.
  defp points_up_to(n),
    do: Enum.reduce(0..n, RecentPoints.new(), &RecentPoints.push(&2, point(&1)))

  # The points that intersect_points/1 returns after count points are added,
  # as offsets from the newest point.
  defp sent_offsets(count) do
    for {slot, _hash} <- RecentPoints.intersect_points(points_up_to(count - 1)),
        do: count - 1 - div(slot, 20)
  end

  test "keeps the points newest first" do
    recent = points_up_to(3)
    assert RecentPoints.newest(recent) == point(3)
    assert recent.points == Enum.map(3..0//-1, &point/1)
  end

  test "has no newest point when empty" do
    assert RecentPoints.empty?(RecentPoints.new())
    assert RecentPoints.newest(RecentPoints.new()) == nil
  end

  test "keeps a bounded number of points" do
    recent = points_up_to(10_000)
    assert length(recent.points) <= 2 * 2161
    assert recent.size == length(recent.points)

    # The point of the block k = 2160 blocks before the newest is kept.
    assert point(10_000 - 2160) in RecentPoints.intersect_points(recent)
  end

  describe "rollback/2" do
    test "drops the points newer than the rollback point" do
      recent = points_up_to(5) |> RecentPoints.rollback(point(3))
      assert recent.points == Enum.map(3..0//-1, &point/1)
      assert recent.size == 4
    end

    test "makes the rollback point the newest one when it is not known" do
      recent = points_up_to(5) |> RecentPoints.rollback({50, String.duplicate("f", 64)})
      assert recent.points == [{50, String.duplicate("f", 64)} | Enum.map(2..0//-1, &point/1)]
    end

    test "drops all points on a rollback to origin" do
      recent = points_up_to(5) |> RecentPoints.rollback(:origin)
      assert recent.points == [:origin]
    end
  end

  describe "intersect_points/1" do
    test "returns all points when there are few" do
      for count <- 1..20 do
        assert RecentPoints.intersect_points(points_up_to(count - 1)) ==
                 Enum.map((count - 1)..0//-1, &point/1)
      end
    end

    test "returns the newest 20 points, then 10 points for each doubling of the offset" do
      spaced = [0..19, 20..38//2, 40..76//4, 80..152//8, 160..304//16, 320..608//32]

      assert sent_offsets(1_001) == Enum.concat(spaced ++ [640..960//64, [1_000]])

      # From 2161 points on, the last offset is k = 2160.
      up_to_k = Enum.concat(spaced ++ [640..1_216//64, 1_280..2_048//128, [2_160]])
      assert sent_offsets(2_161) == up_to_k
      assert sent_offsets(4_322) == up_to_k
      assert sent_offsets(4_400) == up_to_k
    end

    # The node rolls back to the newest sent point that is on its chain. When
    # the newest point that both chains have is d points back, that is the
    # first sent point at an offset of d or more.
    test "rolls back at most 10% deeper than necessary, for each fork depth" do
      for count <- [1, 5, 40, 500, 2_160, 2_161, 4_400] do
        offsets = sent_offsets(count)

        for depth <- 0..min(count - 1, 2_160) do
          offset = Enum.find(offsets, &(&1 >= depth))

          assert offset, "#{count} points: no point at a depth of #{depth} or more was sent"

          assert offset * 10 <= depth * 11,
                 "#{count} points: a fork #{depth} deep is rolled back #{offset} deep"
        end
      end
    end

    test "returns each point one time, newest first, back to the oldest one" do
      for count <- [1, 2, 20, 21, 22, 40, 500, 2_160, 2_161, 2_162, 4_322, 4_323, 4_400] do
        offsets = sent_offsets(count)

        assert hd(offsets) == 0
        assert offsets == offsets |> Enum.uniq() |> Enum.sort()
        assert List.last(offsets) == min(count - 1, 2_160)
      end
    end

    # The size of a multiplexer segment is a 16-bit field, so a larger
    # message would be corrupted.
    test "returns few enough points for one multiplexer segment" do
      max_slot = 0xFFFFFFFFFFFFFFFF

      points =
        for n <- 0..4_321,
            do: {max_slot - n, Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)}

      sent = points |> RecentPoints.new() |> RecentPoints.intersect_points()
      assert length(sent) <= 110

      message =
        sent
        |> Enum.map(fn {slot, hash} -> {slot, Base.decode16!(hash, case: :lower)} end)
        |> Messages.find_intersection()

      assert <<_timestamp::32, _protocol::16, size::16, payload::binary>> = message
      assert byte_size(payload) == size
      assert size < div(0xFFFF, 10)

      assert {:ok, [4, decoded], ""} = CBOR.decode(payload)

      decoded =
        for [slot, %{value: hash}] <- decoded, do: {slot, Base.encode16(hash, case: :lower)}

      assert decoded == sent
    end

    # A rollback is at most k = 2160 blocks deep, so the point that syncing
    # started from is only needed for the first k blocks.
    test "includes the first point until it is more than k = 2160 blocks back" do
      assert point(0) in RecentPoints.intersect_points(points_up_to(2160))
      refute point(0) in RecentPoints.intersect_points(points_up_to(2161))
    end

    test "returns no point when empty" do
      assert RecentPoints.intersect_points(RecentPoints.new()) == []
    end
  end
end

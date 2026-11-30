defmodule Xander.ChainSync.RecentPointsTest do
  use ExUnit.Case, async: true

  alias Xander.ChainSync.RecentPoints

  defp point(n), do: {n * 20, String.duplicate(Integer.to_string(rem(n, 10)), 64)}

  # Recent points of blocks 0..n, newest first.
  defp points_up_to(n),
    do: Enum.reduce(0..n, RecentPoints.new(), &RecentPoints.push(&2, point(&1)))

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
      assert RecentPoints.intersect_points(points_up_to(4)) == Enum.map(4..0//-1, &point/1)
    end

    test "returns the last 10 points, then exponentially spaced ones" do
      points = RecentPoints.intersect_points(points_up_to(1_000))
      offsets = Enum.map(points, fn {slot, _hash} -> 1_000 - div(slot, 20) end)

      assert offsets == Enum.to_list(0..9) ++ [16, 32, 64, 128, 256, 512, 1000]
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

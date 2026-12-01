defmodule Xander.ChainSync.RecentPoints do
  @moduledoc """
  Keeps the points of the last blocks passed to the ChainSync client, so
  that a new connection can resume from the last of them.

  A point is `{slot_number, block_hash}`, with the block hash hex encoded,
  or `:origin` for the start of the chain. Points are kept newest first. The
  newest point is the one the client's state is at: the last block passed to
  `c:Xander.ChainSync.handle_block/2`, or the point of the last rollback.

  Rollbacks on Cardano are at most k = 2160 blocks deep, so only the newest
  2161 points are used. Older points are not removed immediately: up to 4322
  points are kept.

  Before the first block or rollback, the points are the ones that syncing
  starts from. They can be of any blocks, for example of one block for each
  epoch, or of several forks. So all the given points are kept until then, and
  `start_points/1` gives the ones to send to the node.
  """

  # The newest point and the k = 2160 points before it.
  @max_size 2161

  # The offsets, from the newest point, of the points sent in
  # msgFindIntersect: 0 to 19, then 10 offsets for each doubling (20, 22 .. 38,
  # 40, 44 .. 76, 80, 88 ..). intersect_points/1 adds the last one: 2160, or
  # the oldest point if there are fewer points.
  #
  # From 20 on, each offset is at most 10% larger than the one before it, so
  # the rollback is at most 10% deeper than necessary, counted in points.
  # These are at most 88 points, so msgFindIntersect has less than 4,000
  # bytes. It fits in one multiplexer segment (65,535 bytes).
  @intersect_offsets Enum.to_list(0..9) ++
                       for(doubling <- 0..7, n <- 10..19, do: Bitwise.bsl(n, doubling))

  # The points sent in msgFindIntersect before the first block or rollback. A
  # point has at most 44 bytes (a 64-bit slot and a 32-byte hash), so 1,000
  # points have at most 44,005 bytes. These fit in one multiplexer segment
  # (65,535 bytes), and one third of it is free.
  @newest_start_points 900
  @older_start_points 100

  defstruct points: [], size: 0

  @type point :: {non_neg_integer(), String.t()} | :origin

  @type t :: %__MODULE__{points: [point()], size: non_neg_integer()}

  @doc """
  Returns the recent points made of the given points, newest first. All of them
  are kept until the first `push/2` or `rollback/2`.
  """
  @spec new([point()]) :: t()
  def new(points \\ []), do: %__MODULE__{points: points, size: length(points)}

  @doc """
  Returns true when no point is known.
  """
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{size: size}), do: size == 0

  @doc """
  Returns the newest point, or nil when no point is known.
  """
  @spec newest(t()) :: point() | nil
  def newest(%__MODULE__{points: [point | _]}), do: point
  def newest(%__MODULE__{points: []}), do: nil

  @doc """
  Adds the point of a block that follows the newest one.
  """
  @spec push(t(), point()) :: t()
  def push(%__MODULE__{points: points, size: size}, point) do
    trim(%__MODULE__{points: [point | points], size: size + 1})
  end

  @doc """
  Drops the points that are newer than the rollback point, and the other points
  in its slot, which are of other forks. The rollback point becomes the newest
  point.

  The older points are kept, also those that were given at the start and can be
  of other forks. Which of them are ancestors of the rollback point is not
  known, and without them a deeper rollback could not be resumed from.
  """
  @spec rollback(t(), point()) :: t()
  def rollback(%__MODULE__{points: points}, point) do
    rollback_slot = slot(point)

    older = Enum.drop_while(points, &(slot(&1) >= rollback_slot))
    [point | older] |> new() |> trim()
  end

  @doc """
  Returns the points to send in msgFindIntersect before the first block or
  rollback, newest first.

  These are all the points, up to 1,000. Of more points, these are the newest
  900 and at most 100 of the older ones, equally spaced, back to the oldest one.
  """
  @spec start_points(t()) :: [point()]
  def start_points(%__MODULE__{points: points}) do
    {newest, older} = Enum.split(points, @newest_start_points)
    spacing = ceil(length(older) / @older_start_points)
    newest ++ (older |> Enum.reverse() |> Enum.take_every(spacing) |> Enum.reverse())
  end

  @doc """
  Returns the points to send in msgFindIntersect after the first block or
  rollback, newest first.

  These are the newest 20 points, then 10 points for each doubling of the
  offset from the newest point, back to offset 2160, or to the oldest point
  if there are fewer points.

  The newest point that is also on the node's chain is not always one of
  them. In that case, the node finds the next older one that is sent. Its
  offset is at most 10% larger.
  """
  @spec intersect_points(t()) :: [point()]
  def intersect_points(%__MODULE__{points: points, size: size}) do
    size = min(size, @max_size)

    offsets =
      @intersect_offsets
      |> Enum.filter(&(&1 < size))
      |> Kernel.++([size - 1])
      |> MapSet.new()

    for {point, offset} <- points |> Enum.take(size) |> Enum.with_index(),
        offset in offsets,
        do: point
  end

  # Only trims once the list holds twice the points to keep, so that adding
  # a point doesn't copy the list each time.
  defp trim(%__MODULE__{size: size} = recent) when size <= 2 * @max_size, do: recent

  defp trim(%__MODULE__{points: points}) do
    %__MODULE__{points: Enum.take(points, @max_size), size: @max_size}
  end

  defp slot(:origin), do: -1
  defp slot({slot, _hash}), do: slot
end

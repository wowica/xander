defmodule Xander.ChainSync.Intersection do
  alias Xander.Messages
  alias Xander.MessageBuffer
  alias Xander.Transport
  alias Xander.ChainSync.Response
  alias Xander.ChainSync.Response.IntersectFound
  alias Xander.ChainSync.Response.IntersectNotFound
  alias Xander.ChainSync.Ledger

  require Logger

  @recv_timeout 10_000

  # A point that is on no chain: no block has the hash 0.
  @unknown_point {1, <<0::256>>}

  # Targets that are known up front don't need the node's tip, so no message
  # is sent before msgFindIntersect. Sending msgRequestNext first is valid per
  # the protocol, but some nodes (e.g. Dingo) then ignore the read pointer set
  # by the following msgFindIntersect and only serve blocks from the tip.
  #
  # A reply of the node that is larger than max_message_size gives the error
  # {:invalid_message, :message_too_large}, here and in the functions below.
  def find_target(
        transport,
        socket,
        sync_from,
        network \\ :mainnet,
        max_message_size \\ :infinity
      )

  def find_target(_transport, _socket, :conway, network, _max_message_size),
    do: Ledger.conway_boundary_target(network)

  def find_target(_transport, _socket, :babbage, network, _max_message_size),
    do: Ledger.babbage_boundary_target(network)

  def find_target(_transport, _socket, :alonzo, network, _max_message_size),
    do: Ledger.alonzo_boundary_target(network)

  def find_target(_transport, _socket, :origin, _network, _max_message_size),
    do: {:ok, Ledger.genesis_target()}

  def find_target(_transport, _socket, {slot_number, block_hash}, _network, _max_message_size)
      when is_integer(slot_number) and is_binary(block_hash),
      do: {:ok, Ledger.custom_point_target(slot_number, String.downcase(block_hash))}

  # Any other value syncs from the node's current tip. It is read from the
  # msgIntersectNotFound reply to a msgFindIntersect with a point that does not
  # exist, because that reply has the tip and sets no read pointer.
  #
  # The origin can't be used to read the tip. Dingo keeps the read pointer of the
  # first msgFindIntersect that finds a point, and ignores the read pointer of
  # the next ones, although it replies msgIntersectFound to them.
  def find_target(transport, socket, _sync_from, _network, max_message_size) do
    with :ok <- Transport.send(transport, socket, Messages.find_intersection([@unknown_point])),
         {:ok, %IntersectNotFound{tip: tip}} <-
           recv_message(transport, socket, MessageBuffer.new(max_message_size), deadline()) do
      {:ok, tip_target(tip)}
    else
      {:error, {:invalid_message, :message_too_large}} = error ->
        error

      error ->
        reason =
          case error do
            {:ok, message} -> {:unexpected_message, message}
            {:error, reason} -> reason
          end

        Logger.error("Error finding initial intersection: #{inspect(reason)}")
        {:error, :error_finding_initial_intersection}
    end
  end

  defp tip_target(%{slot_number: slot, hash: hash}), do: Ledger.custom_point_target(slot, hash)
  # The node has no blocks.
  defp tip_target(_origin), do: Ledger.genesis_target()

  def find_intersection(transport, socket, tslot, tbytes) do
    point = if tbytes == nil, do: :origin, else: {tslot, tbytes}
    find_intersection(transport, socket, [point])
  end

  @doc """
  Sends msgFindIntersect with the given points, newest first, and returns
  the node's msgIntersectFound reply.

  Each point is `{slot_number, block_hash_bytes}`, or `:origin` for the
  start of the chain. The node replies with the newest of the points that
  is on its chain.

  Returns `{:error, :intersection_not_found}` only when the node replies
  with msgIntersectNotFound, that is, when none of the points is on its
  chain. A reply that is incomplete, can't be decoded or is not expected
  gives a different error, because it says nothing about the points. This
  includes a msgIntersectFound with a point that was not sent.
  """
  def find_intersection(transport, socket, points) when is_list(points) do
    find_intersection_before(transport, socket, points, deadline())
  end

  # The deadline of find_intersection/3 and find_target/5.
  @doc false
  def deadline, do: System.monotonic_time(:millisecond) + @recv_timeout

  # The same as find_intersection/3, with a deadline (the tests can't wait until
  # the one of find_intersection/3 passes) and a limit on the size of the reply.
  @doc false
  def find_intersection_before(
        transport,
        socket,
        points,
        deadline,
        max_message_size \\ :infinity
      ) do
    buffer = MessageBuffer.new(max_message_size)

    with :ok <- Transport.send(transport, socket, Messages.find_intersection(points)),
         {:ok, message} <- recv_message(transport, socket, buffer, deadline) do
      case message do
        %IntersectFound{point: point} = intersect ->
          if wire_point(point) in points do
            log_start(point)
            {:ok, intersect}
          else
            {:error, {:unexpected_point, point}}
          end

        %IntersectNotFound{} ->
          {:error, :intersection_not_found}

        message ->
          {:error, {:unexpected_message, message}}
      end
    end
  end

  defp log_start(%{slot_number: slot, hash: hash}),
    do: Logger.debug("Syncing from slot: #{slot}, block hash: #{hash}")

  defp log_start(_origin), do: Logger.debug("Syncing from origin")

  defp wire_point(%{slot_number: slot, bytes: bytes}), do: {slot, bytes}
  defp wire_point(_origin), do: :origin

  # Reads from the socket until a complete message arrives. All the reads
  # share the same deadline.
  defp recv_message(transport, socket, buffer, deadline) do
    case MessageBuffer.next_message(buffer, &Response.decode_message/1) do
      {:ok, message, _buffer} ->
        {:ok, message}

      {:incomplete, buffer} ->
        with {:ok, bytes} <- recv_bytes(transport, socket, deadline) do
          recv_message(transport, socket, MessageBuffer.append(buffer, bytes), deadline)
        end

      {:error, reason} ->
        {:error, {:invalid_message, reason}}
    end
  end

  defp recv_bytes(transport, socket, deadline) do
    timeout = deadline - System.monotonic_time(:millisecond)

    result =
      if timeout > 0, do: Transport.recv(transport, socket, 0, timeout), else: {:error, :timeout}

    with {:error, reason} <- result do
      Logger.error("Find intersection response failed: #{inspect(reason)}")
      {:error, reason}
    end
  end
end

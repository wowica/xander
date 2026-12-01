defmodule Xander.ChainSync.Intersection do
  alias Xander.Messages
  alias Xander.MessageBuffer
  alias Xander.ChainSync.Response
  alias Xander.Transport
  alias Xander.ChainSync.Response.RollBackward
  alias Xander.ChainSync.Response.IntersectFound
  alias Xander.ChainSync.Ledger

  require Logger

  @recv_timeout 10_000

  # Targets that are known up front don't need the node's tip, so no message
  # is sent before msgFindIntersect. Sending msgRequestNext first is valid per
  # the protocol, but some nodes (e.g. Dingo) then ignore the read pointer set
  # by the following msgFindIntersect and only serve blocks from the tip.
  def find_target(transport, socket, sync_from, network \\ :mainnet)

  def find_target(_transport, _socket, :conway, network),
    do: Ledger.conway_boundary_target(network)

  def find_target(_transport, _socket, :babbage, network),
    do: Ledger.babbage_boundary_target(network)

  def find_target(_transport, _socket, :alonzo, network),
    do: Ledger.alonzo_boundary_target(network)

  def find_target(_transport, _socket, :origin, _network), do: {:ok, Ledger.genesis_target()}

  def find_target(_transport, _socket, {slot_number, block_hash}, _network)
      when is_integer(slot_number) and is_binary(block_hash),
      do: {:ok, Ledger.custom_point_target(slot_number, block_hash)}

  # Any other value syncs from the node's current tip, which is read from the
  # msgRollBackward reply to an initial msgRequestNext.
  def find_target(transport, socket, _sync_from, _network) do
    with :ok <- Transport.send(transport, socket, Messages.next_request()),
         {:ok, intersection_response} <- Transport.recv(transport, socket, 0, @recv_timeout),
         {:ok, %RollBackward{tip: tip}} <- Response.parse_response(intersection_response) do
      {:ok, Ledger.custom_point_target(tip.slot_number, tip.hash)}
    else
      {:error, reason} ->
        Logger.error("Error finding initial intersection: #{inspect(reason)}")
        {:error, :error_finding_initial_intersection}
    end
  end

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
  gives a different error, because it says nothing about the points.
  """
  def find_intersection(transport, socket, points) when is_list(points) do
    deadline = System.monotonic_time(:millisecond) + @recv_timeout
    find_intersection_before(transport, socket, points, deadline)
  end

  # Public only for the tests, which can't wait until the deadline of
  # find_intersection/3 passes.
  @doc false
  def find_intersection_before(transport, socket, points, deadline) do
    with :ok <- Transport.send(transport, socket, Messages.find_intersection(points)),
         {:ok, message} <- recv_message(transport, socket, MessageBuffer.new(), deadline) do
      Logger.debug("Find intersection response successful")

      case message do
        %IntersectFound{point: %{slot_number: slot, hash: hash}} = intersect ->
          Logger.debug("Syncing from slot: #{slot}, block hash: #{hash}")
          {:ok, intersect}

        %IntersectFound{} = intersect ->
          Logger.debug("Syncing from origin")
          {:ok, intersect}

        message ->
          {:error, {:unexpected_message, message}}
      end
    end
  end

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

      {:error, :intersection_not_found} ->
        {:error, :intersection_not_found}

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

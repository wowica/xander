defmodule Xander.ChainSync do
  @behaviour :gen_statem

  @active_n2c_versions [9, 10, 11, 12, 13, 14, 15, 16]
  @recv_timeout 5_000
  @retry_connect_interval 5_000
  @connect_timeout 10_000

  # How long the process waits for more bytes when it has only a part of a
  # message. It waits without a limit when it has no part of a message, because
  # at the tip it is normal that the node sends nothing until the next block.
  @partial_message_timeout 30_000

  # The number of msgIntersectNotFound replies in a row, to the points to resume
  # from, after which the process stops. It connects again after each of the
  # others, so this takes about 5 minutes. The time in which the node can't be
  # reached does not count, because it says nothing about the points.
  @max_not_found_replies 60

  # Number of msgRequestNext sent to the node without waiting for their
  # replies. Pipelining the requests can hide the network round trip to a
  # remote node while catching up. It is off by default.
  @default_max_in_flight 1

  # The largest message of the node that is accepted, in bytes: 1 MiB. The
  # Constitution of Cardano limits the body and the header of a block to 127,880
  # bytes, so this is about 8 times the largest block.
  @default_max_message_size 1_048_576

  @doc """
  Invoked when a new block is emitted. This callback is required.

  Receives block information as argument and the current state of the handler.
  The block is a map with the following keys:

    * `:era` - the era of the block, one of `:alonzo`, `:babbage` or `:conway`
    * `:block_number` - the block number (height)
    * `:slot_number` - the slot of the block
    * `:block_hash` - the hash of the block, hex encoded. Together with
      `:slot_number` it is the point of the block on the chain, which can be
      stored as a checkpoint and given back in `sync_from: {:points, points}`
      to resume from it after a restart.
    * `:size` - the size of the block body in bytes
    * `:transactions` - the transactions of the block, as a list of
      `Xander.ChainSync.Transaction` structs, in block order. Only decoded
      for Conway blocks; `nil` for the other eras. Each transaction has its
      hash, its validity, the inputs it spends, its outputs (address and
      value), its collateral inputs and its collateral return output. See
      `Xander.ChainSync.Transaction` for how to use them to track balances.

  Returning `{:ok, :next_block, new_state}` will request the next block once
  it's made available.

  Returning `{:close, new_state}` will close the connection to the node.
  """
  @callback handle_block(block :: map(), state) ::
              {:ok, :next_block, new_state}
              | {:close, new_state}
            when state: term(), new_state: term()

  @doc """
  Invoked when a rollback event is emitted. This callback is optional.

  Receives as argument a point and the state of the handler. The point is a
  map with the keys `:slot_number` and `:block_hash` (both `nil` for a
  rollback to the start of the chain). The handler must undo what it did for
  all the blocks after this point that were passed to `c:handle_block/2`. The
  blocks of the node's chain after this point are then passed to
  `c:handle_block/2`.

  Rollbacks also happen after a reconnect. Syncing resumes from the last
  block passed to `c:handle_block/2`. When the node's chain does not have
  that block (for example, because it was rolled back while disconnected),
  this callback is invoked with a point that both chains have. This point
  can be older than the newest point that both chains have, because only
  some of the points are sent to the node. The blocks of the node's chain
  after this point are then passed to `c:handle_block/2`, also those that
  were passed to it before and are still on the chain.

  The default implementation does nothing. A client that does not implement
  this callback keeps what it did for blocks that are no longer on the
  chain, and can receive the same block more than one time.

  Returning `{:ok, :next_block, new_state}` will request the next block once
  it's made available.

  Returning `{:ok, :stop}` will close the connection to the node.
  """
  @callback handle_rollback(point :: map(), state) ::
              {:ok, :next_block, new_state}
              | {:ok, :stop}
            when state: term(), new_state: term()

  alias Xander.ChainSync.Intersection
  alias Xander.ChainSync.Ledger
  alias Xander.ChainSync.Ledger.IntersectionTarget
  alias Xander.ChainSync.RecentPoints
  alias Xander.ChainSync.Response
  alias Xander.ChainSync.Response.AwaitReply
  alias Xander.ChainSync.Response.IntersectFound
  alias Xander.ChainSync.Response.RollBackward
  alias Xander.ChainSync.Response.RollForward
  alias Xander.MessageBuffer
  alias Xander.Transport

  # Investigate possibly extracting Handshake into a separate state machine.
  alias Xander.Handshake
  alias Xander.Handshake.Proposal
  alias Xander.Messages

  require Logger

  defstruct [
    :client_module,
    :sync_from,
    :transport,
    :socket,
    :network,
    buffer: MessageBuffer.new(@default_max_message_size),
    # Points of the last blocks passed to the client, newest first. The
    # oldest one is the point that syncing started from, until enough blocks
    # follow it.
    recent_points: RecentPoints.new(),
    # True after the client got its first block or rollback. Not reset by a
    # reconnect.
    event_passed?: false,
    # True after the node found one of the points sent to it. Not reset by a
    # reconnect.
    intersection_found?: false,
    # msgRequestNext sent that the node has not replied to yet.
    in_flight: 0,
    max_in_flight: @default_max_in_flight,
    max_message_size: @default_max_message_size,
    # Why msgRequestNext could not be sent. The process first handles the
    # complete messages that are in the buffer, and then connects again.
    send_error: nil,
    # True until the first reply after the intersection is handled. That
    # reply rolls back to the intersection point.
    intersecting?: false,
    # The msgIntersectNotFound replies in a row to the points to resume from.
    not_found_replies: 0,
    # Identifies the current timeout for the rest of a message, if there is one.
    # A timeout with a different reference is of an earlier message.
    partial_message_ref: nil,
    state: []
  ]

  @doc """
  Starts a new chain sync process.

  ## Options

    * `:network`, `:path`, `:port` and `:type` - the node to connect to, as
      returned by `Xander.Config.default_config!/2`.
    * `:sync_from` - where to start syncing from:
      * `:conway`, `:babbage` or `:alonzo` - the start of that era, on the
        networks for which the era boundary is known.
      * `:origin` - the start of the chain (only on `:yaci_devkit`).
      * `{slot, block_hash}` - the block after the given point. When the point
        is not valid, an error is logged and `:ignore` is returned.
      * `{:points, [{slot, block_hash}, ...]}` - the block after the newest
        of the given points that is on the node's chain. The points can be
        in any order. Use it to resume from a checkpoint stored by the
        client, for example the last blocks passed to `c:handle_block/2`.
        When the newest point is not on the chain, `c:handle_rollback/2` is
        invoked with the newest one that is. When none of them is, the
        process stops with `{:shutdown, :intersection_not_found}`.

        The state of the client must be at the newest of the points. Give at
        most 1,000 points. Of a longer list, only the newest 900 points and at
        most 100 of the older ones are sent to the node. These are equally
        spaced, back to the oldest one. The node then can roll back to an
        older point than the newest given one that is on its chain. If the
        points of a longer list are of several forks, the process can also
        stop although one of the points is on the node's chain.
      * anything else - the node's current tip.
    * `:max_in_flight` - the number of msgRequestNext sent without waiting
      for their replies (pipelining). Defaults to #{@default_max_in_flight}.
      A higher value can speed up syncing from a remote node. For each value,
      the process handles the system messages and calls that are in its
      mailbox before it handles the next reply.
    * `:max_message_size` - the size in bytes of the largest message (for example
      a block) that is accepted from the node after the handshake, or
      `:infinity`. Defaults to #{@default_max_message_size} (1 MiB). A message of more bytes is not
      passed to the client, and the process stops with
      `{:invalid_message, :message_too_large}`.

      The Constitution of Cardano limits the body and the header of a block to
      127,880 bytes together, so the default is larger than each block of a public
      network. A private network with larger blocks needs a higher value.

      This is not a hard limit on memory. While a message is decoded, the memory
      can reach several hundred times the size of a message that was made to use
      much memory.

  The remaining options are the initial state of the client module.

  When the connection to the node is lost, the process connects again and
  resumes from the last block passed to `c:handle_block/2`, or from the point
  of the last `c:handle_rollback/2` after it. Before the first of these calls,
  it resumes from the point that it started from. With
  `sync_from: {:points, points}`, it sends the given points again.

  The node can reply that none of the points to resume from is on its chain.
  What the process then does depends on `:sync_from` and on the client:

    * After the first call of `c:handle_block/2` or `c:handle_rollback/2`, the
      process logs a warning, connects again after 5 seconds and sends the same
      points, because a node that is behind for a short time gives the same
      reply. After #{@max_not_found_replies} of these replies in a row (about 5 minutes), the process
      stops with `{:shutdown, :intersection_not_found}`. It does not sync again
      from `:sync_from`, because that would pass blocks to `c:handle_block/2` a
      second time.
    * With `sync_from: {:points, points}`, the process does the same after the
      node found one of the points, also before the first call. Until then, it
      stops with `{:shutdown, :intersection_not_found}` at the first of these
      replies, because the points or the network can be wrong. The points are
      the checkpoint of the client, so it does not sync from another point.
    * In all other cases, the process logs an error, connects again after 5
      seconds and uses `:sync_from` again, until the node has that point. To
      sync from the tip, it reads the tip of the node again. The blocks up to
      that tip are not passed to `c:handle_block/2`.
  """
  def start_link(
        client_module,
        opts
      ) do
    {network, opts} = Keyword.pop(opts, :network)
    {path, opts} = Keyword.pop(opts, :path)
    {port, opts} = Keyword.pop(opts, :port)
    {type, opts} = Keyword.pop(opts, :type)
    {max_in_flight, opts} = Keyword.pop(opts, :max_in_flight, @default_max_in_flight)

    {max_message_size, opts} =
      Keyword.pop(opts, :max_message_size, @default_max_message_size)

    # After removing all the options, the remaining options are the initial state
    # optionally given by the client of this module
    {sync_from, state} = Keyword.pop(opts, :sync_from, nil)

    transport = Transport.new(path: path, port: port, type: type)

    data = %__MODULE__{
      client_module: client_module,
      sync_from: sync_from,
      transport: transport,
      network: network,
      socket: nil,
      max_in_flight: max_in_flight,
      max_message_size: max_message_size,
      state: state
    }

    cond do
      sync_from == :origin && network != :yaci_devkit ->
        Logger.error(
          "Syncing from origin is only supported on the yaci_devkit network when create-node is used with the --era conway flag."
        )

        :ignore

      sync_from == :conway && network not in Ledger.conway_supported_networks() ->
        Logger.error(
          "Syncing from conway is only supported on the following networks: #{inspect(Ledger.conway_supported_networks())}"
        )

        :ignore

      sync_from == :babbage && network not in Ledger.babbage_supported_networks() ->
        Logger.error(
          "Syncing from babbage is only supported on the following networks: #{inspect(Ledger.babbage_supported_networks())}"
        )

        :ignore

      sync_from == :alonzo && network not in Ledger.alonzo_supported_networks() ->
        Logger.error(
          "Syncing from alonzo is only supported on the following networks: #{inspect(Ledger.alonzo_supported_networks())}"
        )

        :ignore

      not (is_integer(max_in_flight) and max_in_flight > 0) ->
        Logger.error("max_in_flight must be a positive integer, got: #{inspect(max_in_flight)}")
        :ignore

      not (max_message_size == :infinity or
               (is_integer(max_message_size) and max_message_size > 0)) ->
        Logger.error(
          "max_message_size must be a positive integer or :infinity, got: " <>
            inspect(max_message_size)
        )

        :ignore

      match?({:points, _}, sync_from) ->
        {:points, points} = sync_from

        case parse_points(points) do
          {:ok, points} ->
            # The points are in recent_points, which keeps all of them until the
            # first event. sync_from would keep them for the life of the process.
            data = %__MODULE__{
              data
              | sync_from: {:points, []},
                recent_points: RecentPoints.new(points)
            }

            :gen_statem.start_link({:local, __MODULE__}, __MODULE__, data, [])

          :error ->
            Logger.error(
              "sync_from: {:points, points} expects a non-empty list of {slot, block_hash} " <>
                "points, got: #{inspect(points)}"
            )

            :ignore
        end

      match?({_slot, _block_hash}, sync_from) ->
        case parse_point(sync_from) do
          {:ok, point} ->
            data = %__MODULE__{data | sync_from: point}
            :gen_statem.start_link({:local, __MODULE__}, __MODULE__, data, [])

          :error ->
            Logger.error(
              "sync_from: {slot, block_hash} expects a slot number and a hex encoded hash of " <>
                "32 bytes, got: #{inspect(sync_from)}"
            )

            :ignore
        end

      true ->
        :gen_statem.start_link({:local, __MODULE__}, __MODULE__, data, [])
    end
  end

  # Returns the points newest first, whatever the order they are given in.
  # The newest point is taken as the last block that the client handled, so a
  # wrong order would pass a rollback to a newer block to the client.
  defp parse_points([_ | _] = points) do
    case parse_points(points, []) do
      {:ok, points} -> {:ok, points |> Enum.uniq() |> Enum.sort_by(&elem(&1, 0), :desc)}
      :error -> :error
    end
  end

  defp parse_points(_points), do: :error

  defp parse_points([point | points], acc) do
    with {:ok, point} <- parse_point(point), do: parse_points(points, [point | acc])
  end

  defp parse_points([], acc), do: {:ok, acc}
  defp parse_points(_improper_tail, _acc), do: :error

  # A slot has 64 bits. The size of a larger number in CBOR has no limit, so the
  # points could be too large for one multiplexer segment.
  @max_slot 0xFFFFFFFFFFFFFFFF

  defp parse_point({slot, block_hash})
       when is_integer(slot) and slot >= 0 and slot <= @max_slot and is_binary(block_hash) do
    case Base.decode16(block_hash, case: :mixed) do
      {:ok, <<_::binary-size(32)>> = bytes} -> {:ok, {slot, Base.encode16(bytes, case: :lower)}}
      _ -> :error
    end
  end

  defp parse_point(_point), do: :error

  @impl true
  def callback_mode, do: :state_functions

  @impl true
  def init(data) do
    actions = [{:next_event, :internal, :connect}]
    {:ok, :disconnected, data, actions}
  end

  @doc """
  Emits events when in the `disconnected` state.
  """
  def disconnected(
        :internal,
        :connect,
        %__MODULE__{transport: transport} = data
      ) do
    Logger.debug("Connecting...")

    case Transport.connect(transport, @connect_timeout) do
      {:ok, socket} ->
        Logger.debug("Connected")
        data = %__MODULE__{data | socket: socket, buffer: new_buffer(data)}
        actions = [{:next_event, :internal, :establish}]
        {:next_state, :connected, data, actions}

      {:error, reason} ->
        Logger.error("Error reaching socket #{inspect(reason)}")
        {:keep_state, data, [retry_connect_action()]}
    end
  end

  def disconnected(:state_timeout, :retry_connect, data) do
    Logger.debug("Retrying connection...")
    {:keep_state, data, [{:next_event, :internal, :connect}]}
  end

  def disconnected({:call, from}, _command, data) do
    actions = [{:reply, from, {:error, :disconnected}}]
    {:keep_state, data, actions}
  end

  # Messages from a connection that was already closed.
  def disconnected(:info, _message, _data), do: :keep_state_and_data

  def disconnected(type, event, _data), do: ignore_event(:disconnected, type, event)

  def connected(
        :internal,
        :establish,
        %__MODULE__{
          transport: transport,
          socket: socket,
          network: network
        } = data
      ) do
    Logger.debug("Establishing handshake...")

    version_message = Proposal.version_message(@active_n2c_versions, network)

    case Handshake.propose(transport, socket, version_message, @recv_timeout) do
      {:ok, _handshake_response} ->
        Logger.debug("Handshake successful")
        actions = [{:next_event, :internal, :find_intersection}]
        {:next_state, :catching_up, data, actions}

      {failure, reason} when failure in [:refused, :error] ->
        Logger.error("Error establishing handshake: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  def connected({:call, from}, _command, _data), do: not_supported(from)

  # A message that the process sent to itself on a previous connection.
  def connected(:info, {:next_message, _socket}, _data), do: :keep_state_and_data

  def connected(type, event, _data), do: ignore_event(:connected, type, event)

  # The API of this module sends no casts, but other code can send any event to
  # the process. A call needs a reply, so calls are not handled here.
  defp ignore_event(state, type, event) do
    Logger.debug("Ignoring an event in #{state}: #{inspect({type, event})}")
    :keep_state_and_data
  end

  # The catching_up state finds the intersection with the node's chain,
  # reading the node's replies synchronously, then starts requesting blocks
  # and moves to syncing.
  #
  # The first connection finds the intersection with the sync_from target.
  # After a reconnect, the intersection is found with the points of the last
  # blocks passed to the client, so that syncing resumes from the last of
  # them. Before the first event, the recent points are the target of the first
  # connection, or the points of sync_from: {:points, points}. A new target
  # would skip blocks when it is the tip.
  def catching_up(:internal, :find_intersection, %__MODULE__{} = data) do
    resuming? = not RecentPoints.empty?(data.recent_points)

    case find_intersection(data) do
      {:ok, %IntersectFound{point: point}, %__MODULE__{} = data} ->
        %__MODULE__{data | not_found_replies: 0, intersection_found?: true}
        |> pass_intersection(point)
        |> start_sync()

      {:error, :intersection_not_found} when resuming? ->
        resume_points_not_found(data)

      {:error, {:invalid_message, :message_too_large} = error} ->
        transition({:error, error, data})

      {:error, reason} ->
        Logger.error("Find intersection failed: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  def catching_up({:call, from}, _command, _data), do: not_supported(from)

  # The socket is only in active mode in the syncing state. Handle socket
  # messages as syncing does in case one is delivered before the transition.
  def catching_up(:info, message, data), do: syncing(:info, message, data)

  def catching_up(type, event, _data), do: ignore_event(:catching_up, type, event)

  # The client must undo the blocks after the intersection point, if there are
  # any. This does not wait for the msgRollBackward to that point, because not
  # all nodes send it. If it follows, it is to the newest point, and is not
  # passed to the client.
  defp pass_intersection(%__MODULE__{} = data, point) do
    rollback_point = rollback_point(point)

    if rollback_point == RecentPoints.newest(data.recent_points),
      do: {:ok, data},
      else: rollback(data, point, rollback_point)
  end

  # What the process does depends on what the client and the node did before:
  #
  #   * A client that got no event has no state that depends on the recent
  #     points. Dropping them makes the next connection use sync_from again. The
  #     points of sync_from: {:points, points} are the checkpoint of the client,
  #     so they are not dropped.
  #   * If the node never found one of these points, they can be of another
  #     network or have an incorrect hash. More replies do not change that, so
  #     the process stops.
  #   * The others connect again and send the same points, because a node that is
  #     behind for a short time (a restart, a load balancer, a resync) gives the
  #     same reply. They stop after @max_not_found_replies of these replies.
  defp resume_points_not_found(%__MODULE__{} = data) do
    checkpoint? = match?({:points, _}, data.sync_from)

    cond do
      not data.event_passed? and not checkpoint? -> retry_from_sync_from(data)
      not data.intersection_found? -> stop_at_points_not_found(data)
      data.not_found_replies + 1 < @max_not_found_replies -> retry_resume_points(data)
      true -> stop_at_points_not_found(data)
    end
  end

  defp retry_from_sync_from(%__MODULE__{} = data) do
    Logger.error(
      "Could not find the start point of chain sync on the node's chain. " <>
        "The client got no event yet: connecting again to sync from sync_from. Point: " <>
        inspect(RecentPoints.newest(data.recent_points))
    )

    disconnect_and_retry(%__MODULE__{data | recent_points: RecentPoints.new()})
  end

  defp retry_resume_points(%__MODULE__{} = data) do
    data = %__MODULE__{data | not_found_replies: data.not_found_replies + 1}

    Logger.warning(
      points_not_found_message(data) <>
        ". Connecting again, reply #{data.not_found_replies} of #{@max_not_found_replies}"
    )

    disconnect_and_retry(data)
  end

  defp stop_at_points_not_found(%__MODULE__{} = data) do
    Logger.error(points_not_found_message(data))
    _ = Transport.close(data.transport, data.socket)
    {:stop, {:shutdown, :intersection_not_found}, %__MODULE__{data | socket: nil}}
  end

  # There can be 1,000 points, so only the newest and the oldest are logged.
  defp points_not_found_message(data) do
    points = resume_points(data)

    "Could not resume chain sync: none of the points sent to the node is on its chain. " <>
      "Number of points: #{length(points)}, newest: #{inspect(hd(points))}, " <>
      "oldest: #{inspect(List.last(points))}"
  end

  defp find_intersection(%__MODULE__{transport: transport, socket: socket} = data) do
    if RecentPoints.empty?(data.recent_points) do
      with {:ok, %IntersectionTarget{} = target} <-
             Intersection.find_target(
               transport,
               socket,
               data.sync_from,
               data.network,
               data.max_message_size
             ),
           point = target_point(target),
           {:ok, intersect} <- intersect(data, [point]) do
        {:ok, intersect, %__MODULE__{data | recent_points: RecentPoints.new([point])}}
      end
    else
      points = resume_points(data)

      Logger.debug("Resuming chain sync from #{inspect(RecentPoints.newest(data.recent_points))}")

      with {:ok, intersect} <- intersect(data, points), do: {:ok, intersect, data}
    end
  end

  defp intersect(%__MODULE__{transport: transport, socket: socket} = data, points) do
    Intersection.find_intersection_before(
      transport,
      socket,
      Enum.map(points, &wire_point/1),
      Intersection.deadline(),
      data.max_message_size
    )
  end

  # Before the first event, the recent points can be far apart or of several
  # forks (sync_from: {:points, points}), so all of them are sent, up to 1,000.
  defp resume_points(%__MODULE__{event_passed?: false} = data),
    do: RecentPoints.start_points(data.recent_points)

  defp resume_points(%__MODULE__{} = data), do: RecentPoints.intersect_points(data.recent_points)

  defp target_point(%IntersectionTarget{block_bytes: nil}), do: :origin

  defp target_point(%IntersectionTarget{slot: slot, block_bytes: bytes}),
    do: {slot, Base.encode16(bytes, case: :lower)}

  defp wire_point(:origin), do: :origin
  defp wire_point({slot, hash}), do: {slot, Base.decode16!(hash, case: :lower)}

  # The client closed the connection at the intersection.
  defp start_sync({:close, data}), do: transition({:close, data})

  defp start_sync({:ok, %__MODULE__{} = data}) do
    Logger.debug("starting chainsync")

    %__MODULE__{data | in_flight: 0, intersecting?: true, buffer: new_buffer(data)}
    |> request_next()
    |> transition()
  end

  # The syncing state handles the node's replies to msgRequestNext. Up to
  # max_in_flight requests are kept in flight, and a new one is sent for each
  # reply.
  #
  # One event handles at most one complete message, so that the process
  # handles its mailbox (system messages, calls) between the replies. One read
  # from the socket can hold several messages. The process then sends itself
  # {:next_message, socket} to handle the next one, and sets the socket to
  # active mode only when the buffer holds no more complete message.
  #
  # The node sends msgAwaitReply when it has no block ready yet, which
  # happens at the tip of the chain but also while it is still syncing. The
  # msgRollForward or msgRollBackward that follows answers the same request.
  def syncing(:info, {tcp_or_ssl, socket, bytes}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl in [:tcp, :ssl] do
    handle_next_message(%__MODULE__{data | buffer: MessageBuffer.append(data.buffer, bytes)})
  end

  def syncing(:info, {:next_message, socket}, %__MODULE__{socket: socket} = data),
    do: handle_next_message(data)

  def syncing(:info, {tcp_or_ssl_closed, socket}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl_closed in [:tcp_closed, :ssl_closed] do
    Logger.warning("Connection to the node was closed")
    disconnect_and_retry(data)
  end

  def syncing(:info, {tcp_or_ssl_error, socket, reason}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl_error in [:tcp_error, :ssl_error] do
    Logger.error("Socket error: #{inspect(reason)}")
    disconnect_and_retry(data)
  end

  # Messages from a connection that was already closed.
  def syncing(:info, _message, _data), do: :keep_state_and_data

  def syncing({:call, from}, _command, _data), do: not_supported(from)

  def syncing({:timeout, :partial_message}, ref, %__MODULE__{partial_message_ref: ref} = data) do
    Logger.error(
      "The node did not send the rest of a message in #{@partial_message_timeout} ms, " <>
        "connecting again"
    )

    disconnect_and_retry(data)
  end

  def syncing(type, event, _data), do: ignore_event(:syncing, type, event)

  defp not_supported(from), do: {:keep_state_and_data, [{:reply, from, {:error, :not_supported}}]}

  defp handle_next_message(%__MODULE__{} = data) do
    data
    |> handle_buffered_message()
    |> request_next()
    |> transition()
  end

  # Handles the first message in the buffer, if it is complete. Returns
  # {:incomplete, data} if it is not, or the result of handle_message/2.
  defp handle_buffered_message(%__MODULE__{} = data) do
    case MessageBuffer.next_message(data.buffer, &Response.decode_message/1) do
      {:incomplete, buffer} -> {:incomplete, %__MODULE__{data | buffer: buffer}}
      {:ok, message, buffer} -> handle_message(message, %__MODULE__{data | buffer: buffer})
      {:error, reason} -> {:error, {:invalid_message, reason}, data}
    end
  end

  # Handles a reply to a msgRequestNext. Returns:
  #
  #   * {:ok, data} when syncing goes on
  #   * {:close, data} when the client asked to close the connection
  #   * {:error, reason, data} when the message was not expected
  defp handle_message(message, %__MODULE__{in_flight: 0} = data),
    do: {:error, {:unexpected_message, message}, data}

  defp handle_message(%AwaitReply{}, data) do
    Logger.debug("Awaiting reply")
    {:ok, data}
  end

  defp handle_message(%RollForward{header: header}, %__MODULE__{} = data) do
    data = data |> answered() |> event_passed()
    recent_points = RecentPoints.push(data.recent_points, {header.slot_number, header.hash})

    case data.client_module.handle_block(block_info(header), data.state) do
      {:ok, :next_block, state} ->
        {:ok, %__MODULE__{data | state: state, recent_points: recent_points}}

      {:close, state} ->
        {:close, %__MODULE__{data | state: state, recent_points: recent_points}}
    end
  end

  defp handle_message(%RollBackward{point: point}, %__MODULE__{} = data) do
    rollback_point = rollback_point(point)
    intersecting? = data.intersecting?
    data = answered(data)

    # The first reply after the intersection is found rolls back to the
    # intersection point. When that is the last point passed to the client,
    # there is nothing to undo, so it is not passed to the client.
    if intersecting? and rollback_point == RecentPoints.newest(data.recent_points) do
      {:ok, data}
    else
      rollback(data, point, rollback_point)
    end
  end

  defp handle_message(message, data), do: {:error, {:unexpected_message, message}, data}

  defp rollback(%__MODULE__{} = data, point, rollback_point) do
    Logger.debug("Calling client_module.handle_rollback with #{inspect(point)}")

    data = event_passed(data)
    rollback = %{slot_number: Map.get(point, :slot_number), block_hash: Map.get(point, :hash)}
    recent_points = RecentPoints.rollback(data.recent_points, rollback_point)

    case data.client_module.handle_rollback(rollback, data.state) do
      {:ok, :next_block, state} ->
        {:ok, %__MODULE__{data | state: state, recent_points: recent_points}}

      {:ok, :stop} ->
        {:close, %__MODULE__{data | recent_points: recent_points}}
    end
  end

  defp answered(%__MODULE__{in_flight: in_flight} = data),
    do: %__MODULE__{data | in_flight: in_flight - 1, intersecting?: false}

  # A block or a rollback is passed to the client. This is set before the call
  # of the callback, because the data is lost when the callback raises.
  defp event_passed(%__MODULE__{} = data), do: %__MODULE__{data | event_passed?: true}

  defp rollback_point(%{slot_number: slot, hash: hash}), do: {slot, hash}
  defp rollback_point(_origin), do: :origin

  # Sends msgRequestNext until max_in_flight requests are in flight. Sends
  # nothing more after an error.
  defp request_next(
         {:ok, %__MODULE__{send_error: nil, in_flight: in_flight, max_in_flight: max} = data}
       )
       when in_flight < max do
    messages = :binary.copy(Messages.next_request(), max - in_flight)

    case Transport.send(data.transport, data.socket, messages) do
      :ok -> {:ok, %__MODULE__{data | in_flight: max}}
      {:error, reason} -> {:ok, %__MODULE__{data | send_error: reason}}
    end
  end

  defp request_next(%__MODULE__{} = data), do: request_next({:ok, data})
  defp request_next(result), do: result

  # Moves to the state that follows the handling of the node's replies.
  #
  # While syncing, exactly one thing wakes the process up: the socket in
  # active mode, or one {:next_message, socket} message. That message goes to
  # the end of the mailbox, so the messages that are already there are handled
  # before the next reply. An inserted event or a zero timeout can't replace
  # it: gen_statem handles those before it receives from the mailbox.
  defp transition({:ok, %__MODULE__{buffer: %MessageBuffer{payload: payload}} = data})
       when payload != <<>> do
    send(self(), {:next_message, data.socket})
    {:next_state, :syncing, %__MODULE__{data | partial_message_ref: nil}}
  end

  defp transition(
         {result, %__MODULE__{transport: transport, socket: socket, send_error: nil} = data}
       )
       when result in [:ok, :incomplete] do
    case Transport.setopts(transport, socket, active: :once) do
      :ok ->
        wait_for_bytes(data)

      {:error, reason} ->
        Logger.error("Could not set the socket to active mode: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  defp transition({:close, %__MODULE__{transport: transport, socket: socket} = data}) do
    Logger.debug("Disconnecting from node")
    :ok = Transport.close(transport, socket)
    {:next_state, :disconnected, reset_connection(data)}
  end

  # The node sent a message that can't be decoded or isn't valid at this
  # point of the protocol. Syncing again would fail at the same message, so
  # the process stops.
  defp transition({:error, {reason, _details} = error, %__MODULE__{} = data})
       when reason in [:invalid_message, :unexpected_message] do
    Logger.error(
      "Stopping chain sync, could not handle message: #{inspect(error)}" <>
        size_limit(error, data)
    )

    _ = Transport.close(data.transport, data.socket)
    {:stop, error, %__MODULE__{data | socket: nil}}
  end

  # msgRequestNext could not be sent, and the buffer holds no more complete
  # message.
  defp transition({result, %__MODULE__{send_error: reason} = data})
       when result in [:ok, :incomplete] do
    Logger.error("Chain sync failed: #{inspect(reason)}")
    disconnect_and_retry(data)
  end

  defp size_limit({:invalid_message, :message_too_large}, data),
    do: ". The limit set by :max_message_size is #{data.max_message_size} bytes"

  defp size_limit(_error, _data), do: ""

  # A part of a message that never becomes complete can be of a connection that
  # is half open, or of a node that sends a wrong length. The named timeout is
  # not cancelled by a change of state, so a new one replaces it, or its
  # reference is dropped.
  defp wait_for_bytes(%__MODULE__{} = data) do
    if MessageBuffer.pending?(data.buffer) do
      ref = make_ref()

      {:next_state, :syncing, %__MODULE__{data | partial_message_ref: ref},
       [{{:timeout, :partial_message}, @partial_message_timeout, ref}]}
    else
      {:next_state, :syncing, %__MODULE__{data | partial_message_ref: nil}}
    end
  end

  defp block_info(header) do
    %{
      era: header.era,
      block_number: header.block_number,
      slot_number: header.slot_number,
      block_hash: header.hash,
      size: header.block_body_size,
      transactions: header.transactions
    }
  end

  # The retry opens a new connection, with a new handshake and intersection,
  # and resumes from the last block passed to the client.
  defp disconnect_and_retry(%__MODULE__{transport: transport, socket: socket} = data) do
    _ = Transport.close(transport, socket)
    {:next_state, :disconnected, reset_connection(data), [retry_connect_action()]}
  end

  defp reset_connection(%__MODULE__{} = data) do
    %__MODULE__{
      data
      | socket: nil,
        buffer: new_buffer(data),
        in_flight: 0,
        send_error: nil,
        partial_message_ref: nil
    }
  end

  defp new_buffer(%__MODULE__{max_message_size: max_size}), do: MessageBuffer.new(max_size)

  defp retry_connect_action, do: {:state_timeout, @retry_connect_interval, :retry_connect}

  defmacro __using__(_opts) do
    quote do
      @behaviour Xander.ChainSync

      def handle_rollback(_point, state), do: {:ok, :next_block, state}
      defoverridable handle_rollback: 2

      def child_spec(opts) do
        %{
          id: __MODULE__,
          start: {__MODULE__, :start_link, [opts]},
          type: :worker,
          restart: :temporary,
          shutdown: 5_000
        }
      end
    end
  end
end

defmodule Xander.ChainSync do
  @behaviour :gen_statem

  @active_n2c_versions [9, 10, 11, 12, 13, 14, 15, 16]
  @recv_timeout 5_000
  @retry_connect_interval 5_000

  @doc """
  Invoked when a new block is emitted. This callback is required.

  Receives block information as argument and the current state of the handler.
  The block is a map with the following keys:

    * `:era` - the era of the block, one of `:alonzo`, `:babbage` or `:conway`
    * `:block_number` - the block number (height)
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
  map with keys for `id` (block id) and a `slot`. This information can then
  be used by the handler module to perform the necessary corrections.
  For example, resetting all current known state past this point and then
  rewriting it from future invokations of `c:handle_block/2`

  Returning `{:ok, :next_block, new_state}` will request the next block once
  it's made available. This is the only valid return value.
  """
  @callback handle_rollback(point :: map(), state) ::
              {:ok, :next_block, new_state}
            when state: term(), new_state: term()

  alias Xander.ChainSync.Intersection
  alias Xander.ChainSync.Ledger
  alias Xander.ChainSync.Ledger.IntersectionTarget
  alias Xander.ChainSync.MessageBuffer
  alias Xander.ChainSync.Response.AwaitReply
  alias Xander.ChainSync.Response.IntersectFound
  alias Xander.ChainSync.Response.RollBackward
  alias Xander.ChainSync.Response.RollForward
  alias Xander.Transport

  # Investigate possibly extracting Handshake into a separate state machine.
  alias Xander.Handshake.Proposal
  alias Xander.Handshake.Response, as: HSResponse
  alias Xander.Messages

  require Logger

  defstruct [
    :client_module,
    :sync_from,
    :transport,
    :socket,
    :network,
    buffer: MessageBuffer.new(),
    queue: :queue.new(),
    state: []
  ]

  @doc """
  Starts a new query process.
  """
  def start_link(
        client_module,
        opts
      ) do
    {network, opts} = Keyword.pop(opts, :network)
    {path, opts} = Keyword.pop(opts, :path)
    {port, opts} = Keyword.pop(opts, :port)
    {type, opts} = Keyword.pop(opts, :type)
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

      true ->
        :gen_statem.start_link({:local, __MODULE__}, __MODULE__, data, [])
    end
  end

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

    case Transport.connect(transport) do
      {:ok, socket} ->
        Logger.debug("Connected")
        data = %__MODULE__{data | socket: socket, buffer: MessageBuffer.new()}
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

  # Messages from a socket that was already closed.
  def disconnected(:info, _message, _data), do: :keep_state_and_data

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

    case propose_handshake(transport, socket, version_message) do
      {:ok, _handshake_response} ->
        Logger.debug("Handshake successful")
        actions = [{:next_event, :internal, :find_intersection}]
        {:next_state, :catching_up, data, actions}

      {:error, reason} ->
        Logger.error("Error establishing handshake: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  defp propose_handshake(transport, socket, version_message) do
    with :ok <- Transport.send(transport, socket, version_message),
         {:ok, full_response} <- Transport.recv(transport, socket, 0, @recv_timeout),
         {:ok, handshake_response} <- HSResponse.validate(full_response) do
      {:ok, handshake_response}
    else
      {:refused, response} ->
        {:error, response}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The catching_up state reads blocks synchronously, which is the fastest
  # way to receive them while the node has blocks ready. It finds the
  # intersection, then requests and reads blocks until the node replies with
  # msgAwaitReply (or does not reply in time), and moves to new_blocks.
  def catching_up(
        :internal,
        :find_intersection,
        %__MODULE__{
          transport: transport,
          socket: socket,
          sync_from: sync_from,
          network: network
        } = data
      ) do
    with {:ok, %IntersectionTarget{slot: slot, block_bytes: block_bytes}} <-
           Intersection.find_target(transport, socket, sync_from, network),
         {:ok, %IntersectFound{}} <-
           Intersection.find_intersection(transport, socket, slot, block_bytes) do
      # Start the actual chainsync messages
      actions = [{:next_event, :internal, :start_chain_sync}]
      {:keep_state, data, actions}
    else
      {:error, reason} ->
        Logger.error("Find intersection failed: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  def catching_up(:internal, :start_chain_sync, %__MODULE__{} = data) do
    Logger.debug("starting chainsync")

    result =
      with :ok <- request_next(data),
           {:ok, message, data} <- recv_message(data) do
        case message do
          # The first reply after the intersection is found rolls back to the
          # intersection point. There is nothing to undo, so it is not passed
          # to the client.
          %RollBackward{} -> sync(data)
          message -> message |> handle_message(data) |> continue_sync()
        end
      end

    transition(result)
  end

  # Socket messages only arrive once the socket is in active mode, which is
  # set when moving to new_blocks. Handle them as new_blocks does in case one
  # is delivered before the transition.
  def catching_up(:info, message, data), do: new_blocks(:info, message, data)

  # The new_blocks state waits for the node to send the reply to the last
  # msgRequestNext, with the socket in active mode. The node sends
  # msgAwaitReply when it has no block ready yet, which happens at the tip of
  # the chain but also while it is still syncing, so the reply can be either a
  # new block at the tip or the next block of a chain still being caught up
  # with. Once a block arrives, blocks are read synchronously again.
  def new_blocks(:info, {tcp_or_ssl, socket, bytes}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl in [:tcp, :ssl] do
    Logger.debug("handling socket data")

    data = %__MODULE__{data | buffer: MessageBuffer.append(data.buffer, bytes)}

    data
    |> handle_buffered_messages()
    |> transition()
  end

  def new_blocks(:info, {tcp_or_ssl_closed, socket}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl_closed in [:tcp_closed, :ssl_closed] do
    Logger.warning("Connection to the node was closed")
    disconnect_and_retry(data)
  end

  def new_blocks(:info, {tcp_or_ssl_error, socket, reason}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl_error in [:tcp_error, :ssl_error] do
    Logger.error("Socket error: #{inspect(reason)}")
    disconnect_and_retry(data)
  end

  # Messages from a socket that was already closed.
  def new_blocks(:info, _message, _data), do: :keep_state_and_data

  # Handles the messages already in the buffer. Returns :wait when the reply
  # to the last msgRequestNext has not fully arrived yet.
  defp handle_buffered_messages(%__MODULE__{} = data) do
    case MessageBuffer.next_message(data.buffer) do
      {:incomplete, buffer} ->
        {:wait, %__MODULE__{data | buffer: buffer}}

      {:ok, %AwaitReply{}, buffer} ->
        # The reply to the request comes in a later message.
        handle_buffered_messages(%__MODULE__{data | buffer: buffer})

      {:ok, message, buffer} ->
        message
        |> handle_message(%__MODULE__{data | buffer: buffer})
        |> continue_sync()

      {:error, reason} ->
        {:error, {:invalid_message, reason}, data}
    end
  end

  # Requests the next block and handles the replies until the node has no
  # block ready.
  defp sync(data) do
    with :ok <- request_next(data),
         {:ok, message, data} <- recv_message(data) do
      message
      |> handle_message(data)
      |> continue_sync()
    end
  end

  defp continue_sync({:next_block, data}), do: sync(data)
  defp continue_sync(result), do: result

  # Handles the reply to a msgRequestNext. Returns:
  #
  #   * {:next_block, data} when the client asked for the next block
  #   * {:wait, data} when the node has no block ready yet
  #   * {:close, data} when the client asked to close the connection
  #   * {:error, reason, data} when the message was not expected
  defp handle_message(%AwaitReply{}, data) do
    Logger.debug("Awaiting reply")
    {:wait, data}
  end

  defp handle_message(%RollForward{header: header}, %__MODULE__{} = data) do
    case data.client_module.handle_block(block_info(header), data.state) do
      {:ok, :next_block, state} -> {:next_block, %__MODULE__{data | state: state}}
      {:close, state} -> {:close, %__MODULE__{data | state: state}}
    end
  end

  defp handle_message(%RollBackward{point: point}, %__MODULE__{} = data) do
    Logger.debug("Calling client_module.handle_rollback with #{inspect(point)}")

    rollback = %{slot_number: Map.get(point, :slot_number), block_hash: Map.get(point, :hash)}

    case data.client_module.handle_rollback(rollback, data.state) do
      {:ok, :next_block, state} -> {:next_block, %__MODULE__{data | state: state}}
      {:ok, :stop} -> {:close, data}
    end
  end

  defp handle_message(message, data), do: {:error, {:unexpected_message, message}, data}

  defp request_next(%__MODULE__{transport: transport, socket: socket} = data) do
    case Transport.send(transport, socket, Messages.next_request()) do
      :ok -> :ok
      {:error, reason} -> {:error, reason, data}
    end
  end

  # Reads from the socket until the buffer holds a complete message.
  defp recv_message(%__MODULE__{transport: transport, socket: socket, buffer: buffer} = data) do
    case MessageBuffer.next_message(buffer) do
      {:ok, message, buffer} ->
        {:ok, message, %__MODULE__{data | buffer: buffer}}

      {:incomplete, buffer} ->
        case Transport.recv(transport, socket, 0, @recv_timeout) do
          {:ok, bytes} ->
            recv_message(%__MODULE__{data | buffer: MessageBuffer.append(buffer, bytes)})

          {:error, reason} ->
            {:error, reason, data}
        end

      {:error, reason} ->
        {:error, {:invalid_message, reason}, data}
    end
  end

  # Moves to the state that follows the handling of the node's replies.
  defp transition({:wait, data}), do: wait_for_reply(data)

  # The node did not reply in time. The request is still pending, so its
  # reply is waited for with the socket in active mode.
  defp transition({:error, :timeout, data}) do
    Logger.debug("No reply from the node yet, waiting for it")
    wait_for_reply(data)
  end

  defp transition({:close, %__MODULE__{transport: transport, socket: socket} = data}) do
    Logger.debug("Disconnecting from node")
    :ok = Transport.close(transport, socket)
    {:next_state, :disconnected, %__MODULE__{data | socket: nil, buffer: MessageBuffer.new()}}
  end

  # The node sent a message that can't be decoded or isn't valid at this
  # point of the protocol. Syncing again would fail at the same message, so
  # the process stops.
  defp transition({:error, {reason, _details} = error, %__MODULE__{} = data})
       when reason in [:invalid_message, :unexpected_message] do
    Logger.error("Stopping chain sync, could not handle message: #{inspect(error)}")
    _ = Transport.close(data.transport, data.socket)
    {:stop, error, %__MODULE__{data | socket: nil}}
  end

  defp transition({:error, reason, data}) do
    Logger.error("Chain sync failed: #{inspect(reason)}")
    disconnect_and_retry(data)
  end

  defp wait_for_reply(%__MODULE__{transport: transport, socket: socket} = data) do
    case Transport.setopts(transport, socket, active: :once) do
      :ok ->
        {:next_state, :new_blocks, data}

      {:error, reason} ->
        Logger.error("Could not set the socket to active mode: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  defp block_info(header) do
    %{
      era: header.era,
      block_number: header.block_number,
      size: header.block_body_size,
      transactions: header.transactions
    }
  end

  # The retry opens a new connection, with a new handshake and intersection.
  defp disconnect_and_retry(%__MODULE__{transport: transport, socket: socket} = data) do
    _ = Transport.close(transport, socket)

    {:next_state, :disconnected, %__MODULE__{data | socket: nil, buffer: MessageBuffer.new()},
     [retry_connect_action()]}
  end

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

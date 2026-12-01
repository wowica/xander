defmodule Xander.Transaction do
  @moduledoc """
  Submits transactions to a Cardano node using the Node-to-Client (n2c) protocol.
  """

  @behaviour :gen_statem

  alias Xander.Handshake
  alias Xander.MessageBuffer
  alias Xander.Messages
  alias Xander.Transaction.Hash
  alias Xander.Transaction.Response
  alias Xander.Transport

  require Logger

  @active_n2c_versions [9, 10, 11, 12, 13, 14, 15, 16, 17]
  @retry_connect_interval 5_000

  # How long the process waits for more bytes when it has only a part of a reply.
  @partial_reply_timeout 30_000

  defstruct [
    :transport,
    :socket,
    :network,
    queue: :queue.new(),
    # The bytes of a reply that is not complete yet.
    buffer: MessageBuffer.new()
  ]

  @typedoc """
  Type defining the Transaction struct.
  """
  @type t :: %__MODULE__{
          transport: Transport.t(),
          socket: any(),
          network: any(),
          queue: :queue.queue(),
          buffer: MessageBuffer.t()
        }
  @type tx_id :: binary()

  ##############
  # Public API #
  ##############

  @doc """
  Sends a transaction to the connected Cardano node.

  For example:

  ```elixir
  Xander.Transaction.send(tx_hash)
  ```

  Returns `{:error, :disconnected}` when there is no connection to the node, or
  when it is lost before the node replies. In the second case, the node can have
  received the transaction. It is not sent again after the process connects
  again.

  Returns `{:error, :parse_failed}` when the reply of the node is not valid. The
  process then connects again.
  """
  @spec send(atom() | pid(), binary()) ::
          {:accepted, tx_id()} | {:rejected, any()} | {:error, :disconnected | :parse_failed}
  def send(pid \\ __MODULE__, tx_hash) do
    :gen_statem.call(pid, {:request, :send_tx, tx_hash})
  end

  @doc """
  Starts a new transaction process.
  """
  @spec start_link(Keyword.t()) :: GenServer.on_start()
  def start_link(network: network, path: path, port: port, type: type) do
    transport = Transport.new(path: path, port: port, type: type)

    data = %__MODULE__{
      transport: transport,
      network: network,
      socket: nil
    }

    :gen_statem.start_link({:local, __MODULE__}, __MODULE__, data, [])
  end

  #############
  # Callbacks #
  #############

  @doc """
  Returns a child specification for the process. This determines the
  configuration of the OTP process when it is started by its parent.
  """
  @spec child_spec(Keyword.t()) :: %{
          :id => atom(),
          :start => {atom(), atom(), Keyword.t()},
          :type => atom(),
          :restart => atom(),
          :shutdown => integer()
        }
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @impl true
  def callback_mode, do: :state_functions

  @impl true
  @spec init(Keyword.t()) ::
          {:ok, :disconnected, Keyword.t(), [{:next_event, :internal, :connect}]}
  def init(data) do
    actions = [{:next_event, :internal, :connect}]
    {:ok, :disconnected, data, actions}
  end

  @doc """
  Emits events when in the `disconnected` state.
  """
  @spec disconnected(:info | :internal | :state_timeout | {:call, any()}, any(), t()) ::
          {:next_state, :connected, t(), [{:next_event, :internal, :establish}]}
          | {:keep_state, t(),
             [
               {:reply, any(), {:error, :disconnected}}
               | {:next_event, :internal, :connect}
               | {:state_timeout, pos_integer(), :retry_connect}
             ]}
          | :keep_state_and_data
  def disconnected(
        :internal,
        :connect,
        %__MODULE__{transport: transport} = data
      ) do
    Logger.info("Connecting to node...")

    case Transport.connect(transport) do
      {:ok, socket} ->
        data = %__MODULE__{data | socket: socket}
        actions = [{:next_event, :internal, :establish}]
        {:next_state, :connected, data, actions}

      {:error, reason} ->
        Logger.error("Error reaching socket #{inspect(reason)}")
        {:keep_state, data, [retry_connect_action()]}
    end
  end

  def disconnected(:state_timeout, :retry_connect, data) do
    {:keep_state, data, [{:next_event, :internal, :connect}]}
  end

  def disconnected({:call, from}, _command, data) do
    actions = [{:reply, from, {:error, :disconnected}}]
    {:keep_state, data, actions}
  end

  # Messages from a connection that was already closed.
  def disconnected(:info, _message, _data), do: :keep_state_and_data

  @doc """
  Emits events when in the `connected` state. Must transition to the
  `idle` state prior to sending queries to the node.
  """
  @spec connected(:info | :internal, :establish | any(), t()) ::
          {:next_state, :disconnected | :idle, t(), [:gen_statem.action()]}
  def connected(
        :internal,
        :establish,
        %__MODULE__{transport: transport, socket: socket, network: network} = data
      ) do
    Logger.info("Establishing handshake...")

    version_message = Handshake.Proposal.version_message(@active_n2c_versions, network)

    case Handshake.propose(transport, socket, version_message, _timeout = 5_000) do
      {:ok, _handshake_response} ->
        # Simply ignoring the handshake response for now.
        # We might want to look into it later.
        Logger.info("Handshake successful")

        # When handshake is successful, we transition to the idle state and
        # wait for clients to send transactions.
        wait_in_idle(data, [])

      {:refused, response} ->
        Logger.error("Handshake refused by node. Response: #{inspect(response)}")
        disconnect_and_retry(data)

      {:error, reason} ->
        Logger.error("Error establishing connection #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  @doc """
  Emits events when in the `busy` state. The process waits for the reply of the
  node to the first transaction in the queue.
  """
  @spec busy(
          :info | :internal | :state_timeout | {:call, any()},
          {:request, atom(), atom()} | :send_tx | :partial_reply | any(),
          t()
        ) ::
          {:next_state, :disconnected | :idle | :busy, t(), [:gen_statem.action()]}
          | {:keep_state, t()}
          | {:keep_state, t(), [:gen_statem.action()]}
          | :keep_state_and_data
  def busy(_event_type, _event_content, _data)

  # Handle new transaction requests while busy
  def busy(
        {:call, from},
        {:request, :send_tx, tx_hash},
        %__MODULE__{queue: queue} = data
      ) do
    # Add new request to queue so that it can be processed
    # after the current transaction is complete.
    new_queue = :queue.in({from, tx_hash}, queue)
    new_data = %__MODULE__{data | queue: new_queue}
    {:keep_state, new_data}
  end

  def busy(
        :internal,
        :send_tx,
        %__MODULE__{transport: transport, socket: socket, queue: queue} = data
      ) do
    {:value, {_from, tx_hash}} = :queue.peek(queue)

    with :ok <- Transport.setopts(transport, socket, active: :once),
         :ok <- Transport.send(transport, socket, Messages.transaction(tx_hash)) do
      {:keep_state, data}
    else
      {:error, reason} ->
        Logger.error("Could not send the transaction: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  def busy(:info, {closed, socket}, %__MODULE__{socket: socket} = data)
      when closed in [:tcp_closed, :ssl_closed] do
    Logger.error("Connection closed while in busy")
    disconnect_and_retry(data)
  end

  def busy(:info, {error, socket, reason}, %__MODULE__{socket: socket} = data)
      when error in [:tcp_error, :ssl_error] do
    Logger.error("Connection error while in busy: #{inspect(reason)}")
    disconnect_and_retry(data)
  end

  # Handle response from node. One read from the socket can hold only a part of
  # it, so the bytes are kept until it is complete. Only one transaction at a
  # time is sent to the node, so nothing can follow the response.
  def busy(
        :info,
        {tcp_or_ssl, socket, bytes},
        %__MODULE__{socket: socket} = data
      )
      when tcp_or_ssl in [:tcp, :ssl] do
    buffer = MessageBuffer.append(data.buffer, bytes)

    case MessageBuffer.next_message(buffer, &Response.decode_payload/1) do
      {:incomplete, buffer} ->
        wait_for_rest_of_reply(%__MODULE__{data | buffer: buffer})

      {:error, reason} ->
        Logger.error("Failed to parse response: #{inspect(reason)}")
        reply_and_disconnect(data, {:error, :parse_failed})

      {:ok, response, buffer} ->
        if MessageBuffer.pending?(buffer) do
          Logger.error("The node sent more data than one reply")
          reply_and_disconnect(data, response)
        else
          process_queue_item(%__MODULE__{data | buffer: buffer}, response)
        end
    end
  end

  def busy(:state_timeout, :partial_reply, %__MODULE__{} = data) do
    Logger.error(
      "The node did not send the rest of a reply in #{@partial_reply_timeout} ms, " <>
        "connecting again"
    )

    disconnect_and_retry(data)
  end

  # Messages from a connection that was already closed.
  def busy(:info, _message, _data), do: :keep_state_and_data

  @doc """
  Emits events when in the `idle` state.
  This maps to the StIdle state in the Cardano Local State Query protocol.
  This is the state where the process waits for a query to be made and the
  queue is empty.

  The socket is in active mode, so that the process knows at once when the
  connection is closed.
  """
  @spec idle(
          :info | :internal | {:call, any()},
          {:request, atom(), atom()} | any(),
          t()
        ) ::
          {:next_state, :disconnected | :busy, t(), [:gen_statem.action()]}
          | :keep_state_and_data
  def idle(_event_type, _event_content, _data)

  # Handle call from dependent process to send a transaction
  def idle(
        {:call, from},
        {:request, :send_tx, tx_hash},
        %__MODULE__{} = data
      ) do
    # Track the caller and transaction in our queue. A queue is kept to handle
    # transactions that are sent from the dependent process while the current
    # transaction is being processed.

    data = update_in(data.queue, &:queue.in({from, tx_hash}, &1))

    {:next_state, :busy, data, [{:next_event, :internal, :send_tx}]}
  end

  # Handle socket closure in idle state
  def idle(:info, {closed, socket}, %__MODULE__{socket: socket} = data)
      when closed in [:tcp_closed, :ssl_closed] do
    Logger.error("Connection closed while in idle")
    disconnect_and_retry(data)
  end

  def idle(:info, {error, socket, reason}, %__MODULE__{socket: socket} = data)
      when error in [:tcp_error, :ssl_error] do
    Logger.error("Connection error while in idle: #{inspect(reason)}")
    disconnect_and_retry(data)
  end

  # The node has nothing to reply to. These bytes must not become the reply to the
  # next transaction.
  def idle(:info, {tcp_or_ssl, socket, _bytes}, %__MODULE__{socket: socket} = data)
      when tcp_or_ssl in [:tcp, :ssl] do
    Logger.error("The node sent data that was not requested, connecting again")
    disconnect_and_retry(data)
  end

  # Messages from a connection that was already closed.
  def idle(:info, _message, _data), do: :keep_state_and_data

  defp process_queue_item(%__MODULE__{} = data, response) do
    {reply_action, new_data} = take_queue_item(data, response)

    # Check if there are more items in the queue.
    # These are from calls that came in while the current transaction was being processed.
    case :queue.is_empty(new_data.queue) do
      true ->
        wait_in_idle(new_data, [reply_action])

      false ->
        # The state does not change, so the timeout for the rest of the reply is
        # not cancelled automatically.
        actions = [
          reply_action,
          {:state_timeout, :cancel},
          {:next_event, :internal, :send_tx}
        ]

        {:next_state, :busy, new_data, actions}
    end
  end

  # The bytes that follow on this connection could become the reply to a different
  # transaction, so only the first caller gets the result.
  defp reply_and_disconnect(%__MODULE__{} = data, result) do
    {reply_action, new_data} = take_queue_item(data, result)
    {:next_state, :disconnected, new_data, actions} = disconnect_and_retry(new_data)
    {:next_state, :disconnected, new_data, [reply_action | actions]}
  end

  defp take_queue_item(%__MODULE__{} = data, result) do
    {{:value, {caller, tx_hash}}, new_data} =
      get_and_update_in(data.queue, &:queue.out/1)

    submission_result =
      case result do
        # If transaction was accepted, then include the tx id
        # in the result tuple for the client
        {:ok, :accepted} -> {:accepted, Hash.get_id(tx_hash)}
        # If not accepted, then return the result as is
        _ -> result
      end

    {{:reply, caller, submission_result}, new_data}
  end

  defp wait_for_rest_of_reply(%__MODULE__{transport: transport, socket: socket} = data) do
    case Transport.setopts(transport, socket, active: :once) do
      :ok ->
        {:keep_state, data, [{:state_timeout, @partial_reply_timeout, :partial_reply}]}

      {:error, reason} ->
        Logger.error("Could not set the socket to active mode: #{inspect(reason)}")
        disconnect_and_retry(data)
    end
  end

  defp wait_in_idle(%__MODULE__{transport: transport, socket: socket} = data, actions) do
    case Transport.setopts(transport, socket, active: :once) do
      :ok ->
        {:next_state, :idle, data, actions}

      {:error, reason} ->
        Logger.error("Could not set the socket to active mode: #{inspect(reason)}")
        {:next_state, :disconnected, data, retry_actions} = disconnect_and_retry(data)
        {:next_state, :disconnected, data, actions ++ retry_actions}
    end
  end

  # The callers that wait get a reply. Their transactions are not sent on the
  # next connection, because the node can have received the first of them.
  defp disconnect_and_retry(%__MODULE__{transport: transport, socket: socket} = data) do
    _ = Transport.close(transport, socket)

    replies =
      for {from, _tx_hash} <- :queue.to_list(data.queue),
          do: {:reply, from, {:error, :disconnected}}

    data = %__MODULE__{data | socket: nil, queue: :queue.new(), buffer: MessageBuffer.new()}
    {:next_state, :disconnected, data, replies ++ [retry_connect_action()]}
  end

  defp retry_connect_action, do: {:state_timeout, @retry_connect_interval, :retry_connect}
end

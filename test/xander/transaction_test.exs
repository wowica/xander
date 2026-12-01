defmodule Xander.TransactionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Xander.CBOR
  alias Xander.MessageBuffer
  alias Xander.Transaction
  alias Xander.Transport

  # A node that gives the next one of :replies for each connection. A connection
  # of :refuse can't be opened. The socket is the reply.
  defmodule FakeNode do
    def connect(_path, _port, _opts, _timeout) do
      [reply | replies] = Process.get(:replies)
      Process.put(:replies, replies)
      Kernel.send(self(), {:connect, reply})

      if reply == :refuse, do: {:error, :econnrefused}, else: {:ok, reply}
    end

    def send(_socket, _data), do: Process.get(:send_result, :ok)

    def setopts(socket, opts) do
      Kernel.send(self(), {:setopts, socket, opts})
      Process.get(:setopts_result, :ok)
    end

    def recv(reply, _length, _timeout), do: {:ok, reply}

    def close(reply) do
      Kernel.send(self(), {:close, reply})
      :ok
    end
  end

  # Runs the process from its start, and fires the retry timeout at once, as long
  # as the node has replies. Returns the last state, data and actions.
  defp run(replies) do
    Process.put(:replies, replies)

    data = %Transaction{
      transport: %Transport{
        type: :socket,
        client: FakeNode,
        setopts_module: FakeNode,
        path: {:local, "/tmp/test.socket"},
        port: 0,
        connect_opts: []
      },
      network: :preview
    }

    {:ok, state, data, actions} = Transaction.init(data)
    run(state, data, actions)
  end

  defp run(state, data, [{:next_event, :internal, event}]),
    do: handle_event(state, :internal, event, data)

  defp run(state, data, [{:state_timeout, 5_000, event}] = actions) do
    if Process.get(:replies) == [],
      do: {state, data, actions},
      else: handle_event(state, :state_timeout, event, data)
  end

  defp run(state, data, []), do: {state, data, []}

  defp handle_event(state, type, event, data) do
    case apply(Transaction, state, [type, event, data]) do
      {:next_state, state, data} -> run(state, data, [])
      {:next_state, state, data, actions} -> run(state, data, actions)
      {:keep_state, data, actions} -> run(state, data, actions)
    end
  end

  defp segment(payload), do: <<0::32, 1::1, 0::15, byte_size(payload)::16, payload::binary>>

  test "connects again after a handshake that fails and a node that can't be reached" do
    capture_log(fn ->
      accept = CBOR.encode([1, 32784, [2, false]])
      good = segment(accept)
      bad = segment(accept <> <<0>>)

      assert {:idle, %Transaction{socket: ^good}, []} = run([:refuse, bad, :refuse, bad, good])

      for reply <- [:refuse, bad, :refuse, bad, good] do
        assert_received {:connect, received}
        assert received == reply
      end

      assert_received {:close, ^bad}
      assert_received {:close, ^bad}
      refute_received {:close, _}
    end)
  end

  test "replies to calls while it waits for the next connection" do
    capture_log(fn ->
      assert {:disconnected, data, [{:state_timeout, 5_000, :retry_connect}]} = run([:refuse])
      from = {self(), make_ref()}

      # The state does not change, so the retry timeout is not cancelled.
      assert Transaction.disconnected({:call, from}, {:request, :send_tx, "00"}, data) ==
               {:keep_state, data, [{:reply, from, {:error, :disconnected}}]}
    end)
  end

  # Not a valid transaction, but it has an ID.
  @tx Base.encode16(CBOR.encode([%{0 => 1}, %{}, true, nil]), case: :lower)
  @accepted CBOR.encode([1])
  @lost {:error, :disconnected}
  @retry {:state_timeout, 5_000, :retry_connect}

  # The data of a process in the idle state, or in the busy state with one caller
  # for each of the given names.
  defp data(callers \\ []) do
    socket = make_ref()
    queue = :queue.from_list(for caller <- callers, do: {caller, @tx})

    %Transaction{
      transport: %Transport{client: FakeNode, setopts_module: FakeNode},
      socket: socket,
      queue: queue
    }
  end

  defp handle(state, type, event, data) do
    {result, _log} = with_log(fn -> apply(Transaction, state, [type, event, data]) end)
    result
  end

  # The socket is closed, each caller gets a reply, and the retry is scheduled.
  defp assert_disconnected(result, %Transaction{socket: socket}, replies) do
    assert {:next_state, :disconnected, %Transaction{socket: nil} = data, actions} = result
    assert :queue.is_empty(data.queue)
    assert actions == for({from, reply} <- replies, do: {:reply, from, reply}) ++ [@retry]
    assert_received {:close, ^socket}
  end

  defp connection_lost_messages(socket) do
    for {closed, error} <- [tcp_closed: :tcp_error, ssl_closed: :ssl_error],
        message <- [{closed, socket}, {error, socket, :etimedout}],
        do: message
  end

  describe "a connection that is lost" do
    test "in idle, connects again" do
      data = data()

      for message <- connection_lost_messages(data.socket),
          do: :idle |> handle(:info, message, data) |> assert_disconnected(data, [])
    end

    test "in busy, replies to all the callers and connects again" do
      data = data([:first, :second, :third])
      replies = [first: @lost, second: @lost, third: @lost]

      for message <- connection_lost_messages(data.socket),
          do: :busy |> handle(:info, message, data) |> assert_disconnected(data, replies)
    end

    test "before the transaction is sent, replies to all the callers and connects again" do
      data = data([:first, :second])
      replies = [first: @lost, second: @lost]

      for key <- [:send_result, :setopts_result] do
        Process.put(key, {:error, :closed})
        :busy |> handle(:internal, :send_tx, data) |> assert_disconnected(data, replies)
        Process.delete(key)
      end
    end

    test "after the last reply, gives the reply to the caller and connects again" do
      Process.put(:setopts_result, {:error, :einval})
      data = data([:only])
      result = handle(:busy, :info, {:tcp, data.socket, segment(@accepted)}, data)
      assert_disconnected(result, data, only: {:accepted, Transaction.Hash.get_id(@tx)})
    end

    test "after the handshake, connects again" do
      Process.put(:setopts_result, {:error, :einval})
      good = segment(CBOR.encode([1, 32784, [2, false]]))

      capture_log(fn ->
        assert {:disconnected, %Transaction{socket: nil}, [@retry]} = run([good])
      end)

      assert_received {:close, ^good}
    end
  end

  describe "the socket" do
    test "is in active mode in idle, after the handshake and after a reply" do
      good = segment(CBOR.encode([1, 32784, [2, false]]))
      capture_log(fn -> assert {:idle, _data, []} = run([good]) end)
      assert_received {:setopts, ^good, active: :once}

      %Transaction{socket: socket} = data = data([:only])

      for tcp_or_ssl <- [:tcp, :ssl] do
        result = handle(:busy, :info, {tcp_or_ssl, socket, segment(@accepted)}, data)
        id = Transaction.Hash.get_id(@tx)

        assert {:next_state, :idle, %Transaction{}, [{:reply, :only, {:accepted, ^id}}]} = result
        assert_received {:setopts, ^socket, active: :once}
      end
    end

    test "is in active mode while the process waits for the reply" do
      %Transaction{socket: socket} = data = data([:only])
      assert handle(:busy, :internal, :send_tx, data) == {:keep_state, data}
      assert_received {:setopts, ^socket, active: :once}
    end
  end

  @reason [[6, %CBOR.Tag{tag: :bytes, value: <<7::256>>}], "invalid"]
  @rejected CBOR.encode([2, @reason])
  @partial_timeout {:state_timeout, 30_000, :partial_reply}

  # Reads the given bytes in the busy state.
  defp read(%Transaction{socket: socket} = data, bytes, tcp_or_ssl \\ :tcp),
    do: handle(:busy, :info, {tcp_or_ssl, socket, bytes}, data)

  # Reads a part of a reply. The process waits for the rest of it.
  defp read_part(%Transaction{socket: socket} = data, bytes, tcp_or_ssl \\ :tcp) do
    assert {:keep_state, %Transaction{} = data, [@partial_timeout]} =
             read(data, bytes, tcp_or_ssl)

    assert_received {:setopts, ^socket, active: :once}
    data
  end

  defp split_at(binary, position) do
    <<first::binary-size(^position), rest::binary>> = binary
    {first, rest}
  end

  describe "a reply that is split" do
    test "at any position is read until it is complete" do
      accepted = {:accepted, Transaction.Hash.get_id(@tx)}

      for {payload, reply} <- [{@accepted, accepted}, {@rejected, {:rejected, @reason}}],
          tcp_or_ssl <- [:tcp, :ssl],
          message = segment(payload),
          position <- 1..(byte_size(message) - 1) do
        {first, rest} = split_at(message, position)
        data = read_part(data([:only]), first, tcp_or_ssl)

        assert {:next_state, :idle, %Transaction{} = data, [{:reply, :only, ^reply}]} =
                 read(data, rest, tcp_or_ssl)

        refute MessageBuffer.pending?(data.buffer)
      end

      refute_received {:close, _}
    end

    test "into single bytes is read until it is complete" do
      {part, last} = split_at(segment(@rejected), byte_size(segment(@rejected)) - 1)

      data = for <<byte <- part>>, reduce: data([:only]), do: (data -> read_part(data, <<byte>>))

      assert {:next_state, :idle, _data, [{:reply, :only, {:rejected, @reason}}]} =
               read(data, last)
    end

    test "into several segments is read until it is complete, in one read or more" do
      for position <- 0..byte_size(@rejected) do
        {first, rest} = split_at(@rejected, position)

        assert {:next_state, :idle, _data, [{:reply, :only, {:rejected, @reason}}]} =
                 read(data([:only]), segment(first) <> segment(rest))
      end

      {first, rest} = split_at(@rejected, 5)
      data = read_part(data([:only]), segment(first))

      assert {:next_state, :idle, _data, [{:reply, :only, {:rejected, @reason}}]} =
               read(data, segment(rest))
    end

    # The rest of a reply was taken as the reply to the next transaction.
    test "does not change the replies to the other callers" do
      accepted = {:accepted, Transaction.Hash.get_id(@tx)}
      {first, rest} = split_at(segment(@rejected), 20)

      # A state_timeout is not cancelled when the state stays the same.
      next = [{:state_timeout, :cancel}, {:next_event, :internal, :send_tx}]

      data = read_part(data([:a, :b, :c]), first)

      assert {:next_state, :busy, data, [{:reply, :a, {:rejected, @reason}} | ^next]} =
               read(data, rest)

      assert {:next_state, :busy, data, [{:reply, :b, ^accepted} | ^next]} =
               read(data, segment(@accepted))

      data = read_part(data, first)

      assert {:next_state, :idle, data, [{:reply, :c, {:rejected, @reason}}]} = read(data, rest)
      assert :queue.is_empty(data.queue)
    end

    test "adds the calls that arrive in the meantime to the queue" do
      {first, rest} = split_at(segment(@accepted), 9)
      data = read_part(data([:a]), first)

      # The state does not change, so the timeout is not cancelled.
      assert {:keep_state, data} = handle(:busy, {:call, :b}, {:request, :send_tx, @tx}, data)

      assert {:next_state, :busy, data, [{:reply, :a, {:accepted, _id}} | _]} = read(data, rest)
      assert :queue.to_list(data.queue) == [{:b, @tx}]
    end

    test "and that never becomes complete closes the connection" do
      data = read_part(data([:a, :b]), binary_part(segment(@rejected), 0, 20))
      result = handle(:busy, :state_timeout, :partial_reply, data)
      assert_disconnected(result, data, a: @lost, b: @lost)
      assert {:next_state, :disconnected, %Transaction{} = data, _actions} = result
      refute MessageBuffer.pending?(data.buffer)
    end

    test "closes the connection when the socket can't be set to active mode" do
      Process.put(:setopts_result, {:error, :einval})
      data = data([:a, :b])
      result = read(data, binary_part(segment(@rejected), 0, 20))
      assert_disconnected(result, data, a: @lost, b: @lost)
    end

    test "is dropped when the connection is lost" do
      for part <- [binary_part(segment(@rejected), 0, 5), segment(<<0x82, 0x02>>)] do
        %Transaction{socket: socket} = data = read_part(data([:a]), part)
        result = handle(:busy, :info, {:tcp_closed, socket}, data)
        assert_disconnected(result, data, a: @lost)
        assert {:next_state, :disconnected, %Transaction{} = data, _actions} = result
        refute MessageBuffer.pending?(data.buffer)
      end
    end
  end

  # The bytes that follow on the connection could become the reply to a different
  # transaction.
  describe "a reply that is not valid" do
    test "gives an error to its caller and closes the connection" do
      for payload <- [<<0xFF>>, <<0x1C>>, CBOR.encode([3]), CBOR.encode([9]), CBOR.encode("a")] do
        data = data([:a, :b])
        result = read(data, segment(payload))
        assert_disconnected(result, data, a: {:error, :parse_failed}, b: @lost)
      end
    end

    test "is not valid either when it is split" do
      data = read_part(data([:a, :b]), segment(<<0x82, 0x02>>))
      result = read(data, segment(<<0xFF>>))
      assert_disconnected(result, data, a: {:error, :parse_failed}, b: @lost)
      assert {:next_state, :disconnected, %Transaction{} = data, _actions} = result
      refute MessageBuffer.pending?(data.buffer)
    end
  end

  test "bytes after a complete reply close the connection" do
    accepted = {:accepted, Transaction.Hash.get_id(@tx)}

    for extra <- [
          # A second reply, in its own segment, or a part of it.
          segment(@accepted),
          binary_part(segment(@accepted), 0, 3),
          segment(<<0x82, 0x02>>),
          segment(<<0xFF>>)
        ] do
      data = data([:a, :b])
      result = read(data, segment(@accepted) <> extra)
      assert_disconnected(result, data, a: accepted, b: @lost)
      assert {:next_state, :disconnected, %Transaction{} = data, _actions} = result
      refute MessageBuffer.pending?(data.buffer)
    end

    # In the same segment.
    data = data([:a, :b])
    result = read(data, segment(@rejected <> @accepted))
    assert_disconnected(result, data, a: {:rejected, @reason}, b: @lost)
  end

  # The next transaction would get it as its reply.
  test "data from the node in idle closes the connection" do
    data = data()

    for tcp_or_ssl <- [:tcp, :ssl] do
      message = {tcp_or_ssl, data.socket, segment(@accepted)}
      :idle |> handle(:info, message, data) |> assert_disconnected(data, [])
    end
  end

  test "messages from a previous connection are ignored in each state" do
    old = make_ref()
    data = data([:only])

    for state <- [:disconnected, :idle, :busy],
        message <-
          [{:tcp, old, segment(@accepted)}, {:ssl, old, segment(@accepted)}] ++
            connection_lost_messages(old) do
      assert handle(state, :info, message, data) == :keep_state_and_data
    end

    refute_received {:close, _}
  end

  # With a real socket, because it sends no message when it is in passive mode.
  describe "a running process" do
    test "sees at once that the node closes the connection in idle" do
      log =
        capture_running_process(fn pid, node ->
          :ok = :gen_tcp.close(node)
          assert %Transaction{socket: nil} = wait_for(pid, :disconnected)
          assert Transaction.send(pid, @tx) == @lost
        end)

      assert log =~ "Connection closed while in idle"
    end

    test "sees that the node closes the connection after a reply" do
      log =
        capture_running_process(fn pid, node ->
          task = Task.async(fn -> Transaction.send(pid, @tx) end)
          {:ok, _transaction} = :gen_tcp.recv(node, 0, 2_000)
          :ok = :gen_tcp.send(node, segment(@accepted))
          assert Task.await(task, 2_000) == {:accepted, Transaction.Hash.get_id(@tx)}

          :ok = :gen_tcp.close(node)
          wait_for(pid, :disconnected)
        end)

      assert log =~ "Connection closed while in idle"
    end

    test "gives each caller its reply when the replies are split" do
      # More than one multiplexer segment.
      big = for n <- 1..10_000, do: %CBOR.Tag{tag: :bytes, value: <<n::64>>}
      {part1, part2} = split_at(CBOR.encode([2, big]), 60_000)

      capture_running_process(fn pid, node ->
        for {message, position, reply} <- [
              {segment(@accepted), 4, {:accepted, Transaction.Hash.get_id(@tx)}},
              {segment(part1) <> segment(part2), 60_003, {:rejected, big}},
              {segment(@rejected), 20, {:rejected, @reason}}
            ] do
          {first, rest} = split_at(message, position)
          task = Task.async(fn -> Transaction.send(pid, @tx) end)
          {:ok, _transaction} = :gen_tcp.recv(node, 0, 2_000)
          :ok = :gen_tcp.send(node, first)

          # The process has read the first part.
          wait_for_buffer(pid)
          :ok = :gen_tcp.send(node, rest)
          assert Task.await(task, 2_000) == reply
          wait_for(pid, :idle)
        end
      end)
    end

    test "replies to all the callers when the node closes the connection in busy" do
      log =
        capture_running_process(fn pid, node ->
          tasks = for _ <- 1..3, do: Task.async(fn -> Transaction.send(pid, @tx) end)
          wait_for_queue(pid, 3)
          :ok = :gen_tcp.close(node)
          assert Task.await_many(tasks, 2_000) == [@lost, @lost, @lost]
          wait_for(pid, :disconnected)
        end)

      assert log =~ "Connection closed while in busy"
    end

    # Runs the function with a process that is in idle, and the socket of the node
    # that it is connected to. Returns the log.
    #
    # The process is stopped before the capture ends. The socket of the node is
    # closed when the test process exits, and a process that is still running then
    # logs this after the capture, in the output of the tests.
    defp capture_running_process(fun) do
      path = Xander.TestSocket.path("xander_tx_#{System.unique_integer([:positive])}.sock")
      on_exit(fn -> File.rm(path) end)

      capture_log(fn ->
        {pid, node} = start_with_node(path)

        try do
          fun.(pid, node)
        after
          _ = stop_supervised(Transaction)
        end
      end)
    end

    defp start_with_node(path) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])

      data = %Transaction{
        transport: Transport.new(path: path, port: 0, type: :socket),
        network: :preview
      }

      pid =
        start_supervised!(%{
          id: Transaction,
          start: {:gen_statem, :start_link, [Transaction, data, []]}
        })

      {:ok, node} = :gen_tcp.accept(listener, 2_000)
      {:ok, _proposal} = :gen_tcp.recv(node, 0, 2_000)
      :ok = :gen_tcp.send(node, segment(CBOR.encode([1, 32784, [2, false]])))
      wait_for(pid, :idle)

      {pid, node}
    end

    defp wait_for(pid, state, tries \\ 200) do
      case :sys.get_state(pid) do
        {^state, %Transaction{} = data} ->
          data

        _ when tries > 0 ->
          Process.sleep(10)
          wait_for(pid, state, tries - 1)
      end
    end

    defp wait_for_buffer(pid) do
      %Transaction{buffer: buffer} = wait_for(pid, :busy)

      if not MessageBuffer.pending?(buffer) do
        Process.sleep(10)
        wait_for_buffer(pid)
      end
    end

    defp wait_for_queue(pid, size) do
      %Transaction{queue: queue} = wait_for(pid, :busy)

      if :queue.len(queue) != size do
        Process.sleep(10)
        wait_for_queue(pid, size)
      end
    end
  end
end

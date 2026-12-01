defmodule Xander.QueryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Xander.Query
  alias Xander.Transport

  # A node for the tests that call the callbacks. A connection takes the next one
  # of :connects. The reply to the handshake is the next one of :recvs.
  defmodule FakeNode do
    def connect(_path, _port, _opts, _timeout), do: next(:connects)
    def recv(_socket, _length, _timeout), do: next(:recvs)
    def setopts(_socket, _opts), do: :ok

    def send(socket, data) do
      Kernel.send(self(), {:sent, socket, data})
      :ok
    end

    def close(socket) do
      Kernel.send(self(), {:close, socket})
      :ok
    end

    defp next(key) do
      [value | rest] = Process.get(key)
      Process.put(key, rest)
      value
    end
  end

  # Fixed bytes of the messages of the node and of the client.
  @acquired <<0x81, 0x01>>
  @acquire <<0x81, 0x08>>
  @release <<0x81, 0x05>>
  @era_query <<0x82, 0x03, 0x82, 0x00, 0x82, 0x02, 0x81, 0x01>>
  @height_query <<0x82, 0x03, 0x81, 0x02>>
  @epoch_query <<0x82, 0x03, 0x82, 0x00, 0x82, 0x00, 0x82, 0x06, 0x81, 0x01>>
  @tip_query <<0x82, 0x03, 0x81, 0x03>>
  @epoch_reply <<0x82, 0x04, 0x81, 0x19, 0x02, 0x00>>
  @height_reply <<0x82, 0x04, 0x82, 0x01, 0x1A, 0x00, 0xAB, 0x41, 0x30>>
  # A reply to each query: [4, [234]]
  @stray_reply <<0x82, 0x04, 0x81, 0x18, 0xEA>>
  # [1, 32784, [2, false]]
  @accept <<0x83, 0x01, 0x19, 0x80, 0x10, 0x82, 0x02, 0xF4>>
  @accept_segment <<0::32, 1::1, 0::15, byte_size(@accept)::16, @accept::binary>>

  @parse_failed {:error, :parse_failed}
  @disconnected {:error, :disconnected}

  # Replies after which it is not known where the next reply starts.
  @malformed [
    empty: <<0::32, 1::1, 7::15, 0::16>>,
    incomplete: <<0::32, 1::1, 7::15, 4::16, 0x82, 0x04, 0x19, 0x02>>,
    break: <<0::32, 1::1, 7::15, 1::16, 0xFF>>,
    reserved: <<0::32, 1::1, 7::15, 1::16, 0x1C>>,
    trailing_byte: <<0::32, 1::1, 7::15, 4::16, 0x82, 0x04, 0x06, 0x00>>,
    invalid_tag_and_trailing_byte: <<0::32, 1::1, 7::15, 5::16, 0x82, 0x04, 0xC0, 0xF5, 0x00>>,
    second_segment:
      <<0::32, 1::1, 7::15, 3::16, 0x82, 0x04, 0x06, 0::32, 1::1, 7::15, 3::16, 0x82, 0x04, 0x07>>,
    no_header: <<0, 0, 0, 0>>
  ]

  # Complete messages that are not a result: MsgAcquired, MsgFailure and text.
  @not_a_result [
    acquired: <<0x81, 0x01>>,
    failure: <<0x82, 0x02, 0x00>>,
    text: <<0x62, 0x68, 0x69>>
  ]

  defp segment(payload), do: <<0::32, 1::1, 7::15, byte_size(payload)::16, payload::binary>>

  for {name, reply} <- @malformed do
    describe "after a malformed reply (#{name})" do
      test "the next query is answered on a new connection" do
        run_with_node(fn pid, node, listener ->
          first = call(pid, :get_current_era)
          expect_query(node, @era_query)
          :ok = :gen_tcp.send(node, unquote(reply))
          assert Task.await(first, 2_000) == @parse_failed
          assert_closed(node)

          node = accept(listener)
          second = call(pid, :get_current_block_height)
          expect_query(node, @height_query)
          :ok = :gen_tcp.send(node, segment(@height_reply))
          assert Task.await(second, 2_000) == {:ok, 11_223_344}
          assert recv(node) == @release
          assert Process.alive?(pid)
        end)
      end

      test "the callers that wait are told that the connection is lost" do
        run_with_node(fn pid, node, listener ->
          [first, second, third] = queue_queries(pid, node)
          :ok = :gen_tcp.send(node, unquote(reply))
          assert Task.await(first, 2_000) == @parse_failed
          assert Task.await(second, 2_000) == @disconnected
          assert Task.await(third, 2_000) == @disconnected
          assert_closed(node)

          node = accept(listener)
          assert %Query{} = data = wait_for(pid, :established_no_agency)
          assert :queue.is_empty(data.queue)

          # The queries of the old connection are not sent on the new one.
          task = call(pid, :get_epoch_number)
          expect_query(node, @epoch_query)
          :ok = :gen_tcp.send(node, segment(@epoch_reply))
          assert Task.await(task, 2_000) == {:ok, 512}
          assert recv(node) == @release
        end)
      end

      test "no caller gets the bytes that follow it" do
        run_with_node(fn pid, node, listener ->
          tasks = queue_queries(pid, node)
          :ok = :gen_tcp.send(node, unquote(reply))
          # The connection can be closed already.
          _ = :gen_tcp.send(node, segment(@stray_reply))
          assert Task.await_many(tasks, 2_000) == [@parse_failed, @disconnected, @disconnected]

          node = accept(listener)
          task = call(pid, :get_epoch_number)
          expect_query(node, @epoch_query)
          :ok = :gen_tcp.send(node, segment(@epoch_reply))
          assert Task.await(task, 2_000) == {:ok, 512}
        end)
      end
    end
  end

  for {name, payload} <- @not_a_result do
    test "keeps the connection after a message that is not a result: #{name}" do
      run_with_node(fn pid, node, listener ->
        %Query{socket: socket} = wait_for(pid, :established_no_agency)
        [first, second, third] = queue_queries(pid, node)
        :ok = :gen_tcp.send(node, segment(unquote(payload)))
        assert Task.await(first, 2_000) == @parse_failed

        assert recv(node) == @epoch_query
        :ok = :gen_tcp.send(node, segment(@epoch_reply))
        assert Task.await(second, 2_000) == {:ok, 512}

        assert recv(node) == @height_query
        :ok = :gen_tcp.send(node, segment(unquote(payload)))
        assert Task.await(third, 2_000) == @parse_failed
        assert recv(node) == @release

        assert %Query{socket: ^socket} = wait_for(pid, :established_no_agency)
        task = call(pid, :get_current_era)
        expect_query(node, @era_query)
        :ok = :gen_tcp.send(node, segment(<<0x82, 0x04, 0x06>>))
        assert Task.await(task, 2_000) == {:ok, 6}
        assert {:error, :timeout} = :gen_tcp.accept(listener, 0)
      end)
    end
  end

  test "answers each query" do
    hash = :binary.copy(<<0xA1>>, 32)

    run_with_node(fn pid, node, _listener ->
      for {query, message, reply, result} <- [
            {:get_current_era, @era_query, <<0x82, 0x04, 0x06>>, {:ok, 6}},
            {:get_current_block_height, @height_query, @height_reply, {:ok, 11_223_344}},
            {:get_epoch_number, @epoch_query, @epoch_reply, {:ok, 512}},
            {:get_current_tip, @tip_query,
             <<0x82, 0x04, 0x82, 0x1A, 0x07, 0x5B, 0xCD, 0x15, 0x58, 0x20, hash::binary>>,
             {:ok, {123_456_789, String.duplicate("a1", 32)}}}
          ] do
        task = call(pid, query)
        expect_query(node, message)
        :ok = :gen_tcp.send(node, segment(reply))
        assert Task.await(task, 2_000) == result
        assert recv(node) == @release
      end
    end)
  end

  describe "the new connection" do
    test "is made at once, and a query that comes before it is ready is answered on it" do
      run_with_node(fn pid, node, listener ->
        first = call(pid, :get_current_era)
        expect_query(node, @era_query)
        :ok = :gen_tcp.send(node, <<0, 0, 0, 0>>)
        # The reply comes before the handshake, which waits for the node.
        assert Task.await(first, 2_000) == @parse_failed
        {:ok, node} = :gen_tcp.accept(listener, 2_000)
        {:ok, _proposal} = :gen_tcp.recv(node, 0, 2_000)

        second = call(pid, :get_epoch_number)
        :ok = :gen_tcp.send(node, @accept_segment)
        expect_query(node, @epoch_query)
        :ok = :gen_tcp.send(node, segment(@epoch_reply))
        assert Task.await(second, 2_000) == {:ok, 512}
      end)
    end

    test "can fail, and the process stays alive and answers calls" do
      log =
        run_with_node(fn pid, node, listener ->
          tasks = queue_queries(pid, node)
          {:ok, {:local, path}} = :inet.sockname(listener)
          :ok = :gen_tcp.close(listener)
          _ = File.rm(path)

          :ok = :gen_tcp.send(node, segment(<<0xFF>>))
          assert Task.await_many(tasks, 2_000) == [@parse_failed, @disconnected, @disconnected]

          assert %Query{socket: nil} = wait_for(pid, :disconnected)
          assert Query.run(pid, :get_current_era) == @disconnected
        end)

      assert log =~ "Error connecting to node"
    end

    # With the callbacks, because the timeout is 5 seconds.
    test "is tried again after 5 seconds when the connect or the handshake fails" do
      for {connects, recvs} <- [
            {[{:error, :econnrefused}, {:ok, :new}], [{:ok, @accept_segment}]},
            {[{:ok, :refused}, {:ok, :new}], [{:error, :closed}, {:ok, @accept_segment}]}
          ] do
        Process.put(:connects, connects)
        Process.put(:recvs, recvs)

        capture_log(fn ->
          {:next_state, :disconnected, data, actions} =
            Query.established_has_agency(:info, {:tcp, :old, segment(<<0xFF>>)}, data(:old, [:a]))

          assert actions == [
                   {:reply, :a, @parse_failed},
                   {:next_event, :internal, :connect}
                 ]

          assert_received {:close, :old}
          assert {:disconnected, data} = connect(data)
          assert {:established_no_agency, %Query{socket: :new}} = retry(data)
        end)
      end
    end

    test "is made when no caller waits too" do
      capture_log(fn ->
        assert {:next_state, :disconnected, %Query{socket: nil}, actions} =
                 Query.established_has_agency(:info, {:tcp, :old, <<>>}, data(:old, []))

        assert actions == [{:next_event, :internal, :connect}]
      end)

      assert_received {:close, :old}
      refute_received {:sent, _socket, _data}
    end

    test "is made before the new query, also after a socket error" do
      capture_log(fn ->
        for message <- [{:tcp_error, :old, :etimedout}, {:ssl, :old, segment(<<0xFF>>)}] do
          assert {:next_state, :disconnected, %Query{socket: nil, queue: queue}, actions} =
                   Query.established_has_agency(:info, message, data(:old, [:a, :b, :c]))

          assert :queue.is_empty(queue)

          assert actions == [
                   {:reply, :a, @parse_failed},
                   {:reply, :b, @disconnected},
                   {:reply, :c, @disconnected},
                   {:next_event, :internal, :connect}
                 ]
        end
      end)
    end
  end

  describe "a message of a socket that is closed" do
    @states [:disconnected, :connected, :established_no_agency, :established_has_agency]

    test "is ignored in each state" do
      for state <- @states, message <- socket_messages(:old), queue <- [[], [:a, :b]] do
        assert apply(Query, state, [:info, message, data(:new, queue)]) == :keep_state_and_data
      end

      refute_received {:close, _socket}
      refute_received {:sent, _socket, _data}
    end

    test "is ignored in disconnected, also from the last socket" do
      for socket <- [nil, :old], message <- socket_messages(:old) do
        assert Query.disconnected(:info, message, data(socket, [])) == :keep_state_and_data
      end
    end

    test "is not read as a reply, and does not stop a running process" do
      run_with_node(fn pid, node, listener ->
        %Query{socket: old} = wait_for(pid, :established_no_agency)
        first = call(pid, :get_current_era)
        expect_query(node, @era_query)
        :ok = :gen_tcp.send(node, segment(<<0xFF>>))
        assert Task.await(first, 2_000) == @parse_failed

        # The process waits for the reply to the handshake, so these are in the
        # mailbox when the new connection is ready.
        {:ok, node} = :gen_tcp.accept(listener, 2_000)
        {:ok, _proposal} = :gen_tcp.recv(node, 0, 2_000)
        send_all(pid, socket_messages(old))
        :ok = :gen_tcp.send(node, @accept_segment)

        # In established_no_agency.
        %Query{socket: new} = wait_for(pid, :established_no_agency)
        assert new != old
        send_all(pid, socket_messages(old))

        # In established_has_agency, with another caller that waits.
        [second, third, fourth] = queue_queries(pid, node)
        send_all(pid, socket_messages(old))
        :ok = :gen_tcp.send(node, segment(<<0x82, 0x04, 0x06>>))
        assert Task.await(second, 2_000) == {:ok, 6}
        assert recv(node) == @epoch_query
        send_all(pid, socket_messages(old))
        :ok = :gen_tcp.send(node, segment(@epoch_reply))
        assert Task.await(third, 2_000) == {:ok, 512}
        assert recv(node) == @height_query
        :ok = :gen_tcp.send(node, segment(@height_reply))
        assert Task.await(fourth, 2_000) == {:ok, 11_223_344}
        assert recv(node) == @release
        assert %Query{socket: ^new} = wait_for(pid, :established_no_agency)
      end)
    end

    test "is ignored while the process waits to connect again" do
      run_with_node(fn pid, node, listener ->
        %Query{socket: old} = wait_for(pid, :established_no_agency)
        first = call(pid, :get_current_era)
        expect_query(node, @era_query)
        {:ok, {:local, path}} = :inet.sockname(listener)
        :ok = :gen_tcp.close(listener)
        _ = File.rm(path)
        :ok = :gen_tcp.send(node, segment(<<0xFF>>))
        assert Task.await(first, 2_000) == @parse_failed

        wait_for(pid, :disconnected)
        send_all(pid, socket_messages(old))
        assert Query.run(pid, :get_current_era) == @disconnected
      end)
    end
  end

  describe "a message of the current socket" do
    test "that the connection is closed is not ignored" do
      capture_log(fn ->
        for state <- [:established_no_agency, :established_has_agency] do
          message = {:tcp_closed, :new}

          assert {:next_state, :disconnected, %Query{socket: nil},
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   apply(Query, state, [:info, message, data(:new, [])])
        end
      end)
    end

    # The process stops, and the supervisor makes a new connection.
    test "that a state does not expect is not ignored" do
      for {state, messages} <- [
            connected: socket_messages(:new),
            established_no_agency: socket_messages(:new) -- [{:tcp_closed, :new}],
            established_has_agency: [{:ssl_closed, :new}]
          ],
          message <- messages do
        assert_raise FunctionClauseError, fn ->
          apply(Query, state, [:info, message, data(:new, [:a])])
        end
      end
    end
  end

  test "a message that is not from a socket is not ignored" do
    for state <- @states,
        message <- [:tcp, {:tcp}, {:other, :old}, {:other, :old, 1}, {:tcp, :old, 1, 2}] do
      assert_raise FunctionClauseError, fn ->
        apply(Query, state, [:info, message, data(:new, [:a])])
      end
    end
  end

  defp socket_messages(socket) do
    # The reply is a valid one, so that a process that reads it gives a wrong result.
    [
      {:tcp, socket, segment(@stray_reply)},
      {:ssl, socket, segment(@stray_reply)},
      {:tcp, socket, <<>>},
      {:tcp_error, socket, :etimedout},
      {:ssl_error, socket, :etimedout},
      {:tcp_closed, socket},
      {:ssl_closed, socket}
    ]
  end

  defp send_all(pid, messages), do: for(message <- messages, do: send(pid, message))

  # The data of a process, for the tests that call the callbacks.
  defp data(socket, callers) do
    %Query{
      transport: %Transport{client: FakeNode, setopts_module: FakeNode},
      network: :preview,
      socket: socket,
      queue: :queue.from_list(for caller <- callers, do: {caller, :get_current_era})
    }
  end

  # Runs the connect of a process that is disconnected. It fails, and the process
  # waits 5 seconds.
  defp connect(data) do
    case Query.disconnected(:internal, :connect, data) do
      {:keep_state, data, [{:state_timeout, 5_000, :retry_connect}]} -> {:disconnected, data}
      {:next_state, :connected, data, [{:next_event, :internal, :establish}]} -> establish(data)
    end
  end

  defp establish(data) do
    case Query.connected(:internal, :establish, data) do
      {:next_state, :disconnected, data, [{:state_timeout, 5_000, :retry_connect}]} ->
        {:disconnected, data}

      {:next_state, :established_no_agency, data} ->
        {:established_no_agency, data}
    end
  end

  defp retry(data) do
    {:keep_state, data, [{:next_event, :internal, :connect}]} =
      Query.disconnected(:state_timeout, :retry_connect, data)

    connect(data)
  end

  defp call(pid, query), do: Task.async(fn -> Query.run(pid, query) end)

  # Queues an era, an epoch and a height query, in this order. The node gets the
  # era query.
  defp queue_queries(pid, node) do
    first = call(pid, :get_current_era)
    expect_query(node, @era_query)
    second = call(pid, :get_epoch_number)
    wait_for_queue(pid, 2)
    third = call(pid, :get_current_block_height)
    wait_for_queue(pid, 3)
    [first, second, third]
  end

  defp expect_query(node, query) do
    assert recv(node) == @acquire
    :ok = :gen_tcp.send(node, segment(@acquired))
    assert recv(node) == query
  end

  # Returns the payload of the next message of the client. Messages can arrive
  # together, so this reads exactly one segment.
  defp recv(node) do
    {:ok, <<_timestamp::32, 0::1, 7::15, size::16>>} = :gen_tcp.recv(node, 8, 2_000)
    {:ok, payload} = :gen_tcp.recv(node, size, 2_000)
    payload
  end

  # The client sends nothing more, also no release.
  defp assert_closed(node), do: assert({:error, :closed} = :gen_tcp.recv(node, 0, 2_000))

  # Runs the function with a query process that waits for queries, the socket of
  # the node that it is connected to, and the listener for the next connections.
  # The process does not restart, so a crash fails the test. It is stopped before
  # the capture of the log ends. Returns the log.
  defp run_with_node(fun) do
    path = Xander.TestSocket.path("xander_query_#{System.unique_integer([:positive])}.sock")
    on_exit(fn -> File.rm(path) end)

    capture_log(fn ->
      {pid, node, listener} = start_with_node(path)

      try do
        fun.(pid, node, listener)
        assert Process.alive?(pid)
      after
        _ = stop_supervised(Query)
      end
    end)
  end

  defp start_with_node(path) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])

    data = %Query{
      transport: Transport.new(path: path, port: 0, type: :socket),
      network: :preview
    }

    pid =
      start_supervised!(%{
        id: Query,
        start: {:gen_statem, :start_link, [Query, data, []]},
        restart: :temporary
      })

    node = accept(listener)
    wait_for(pid, :established_no_agency)

    {pid, node, listener}
  end

  defp accept(listener) do
    {:ok, node} = :gen_tcp.accept(listener, 2_000)
    {:ok, _proposal} = :gen_tcp.recv(node, 0, 2_000)
    :ok = :gen_tcp.send(node, @accept_segment)
    node
  end

  defp wait_for_queue(pid, size, tries \\ 200) do
    %Query{queue: queue} = wait_for(pid, :established_has_agency)

    if :queue.len(queue) != size do
      assert tries > 0
      Process.sleep(10)
      wait_for_queue(pid, size, tries - 1)
    end
  end

  defp wait_for(pid, state, tries \\ 200) do
    case :sys.get_state(pid) do
      {^state, %Query{} = data} ->
        data

      _ when tries > 0 ->
        Process.sleep(10)
        wait_for(pid, state, tries - 1)
    end
  end
end

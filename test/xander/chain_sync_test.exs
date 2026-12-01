defmodule Xander.ChainSyncTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Xander.CBOR
  alias Xander.ChainSync
  alias Xander.ChainSync.RecentPoints
  alias Xander.ChainSync.Response.RollForward
  alias Xander.MessageBuffer
  alias Xander.Transport

  @encoded_cbor_data_tag 24

  defmodule TestClient do
    def connect(_address, _port, _opts, _timeout) do
      {:ok, make_ref()}
    end

    def send(_socket, _data), do: :ok

    def recv(socket, _length, _timeout) do
      case socket do
        {:test_response, response} -> {:ok, response}
        {:test_error, reason} -> {:error, reason}
        {:test_sequence, responses} when is_list(responses) -> get_next_response(responses)
        _ -> {:ok, <<>>}
      end
    end

    def close(_socket), do: :ok

    defp get_next_response([response | _rest]) do
      case response do
        {:ok, data} -> {:ok, data}
        {:error, reason} -> {:error, reason}
      end
    end

    defp get_next_response([]), do: {:error, :no_more_responses}
  end

  defmodule TestSetoptsModule do
    def setopts(_socket, _opts), do: :ok
  end

  defmodule TestHandler do
    use Xander.ChainSync

    def start_link(opts) do
      Xander.ChainSync.start_link(__MODULE__, opts)
    end

    @impl Xander.ChainSync
    def handle_block(block, state) do
      send(state[:test_pid], {:block_received, block})
      {:ok, :next_block, state}
    end

    @impl Xander.ChainSync
    def handle_rollback(point, state) do
      send(state[:test_pid], {:rollback_received, point})
      {:ok, :next_block, state}
    end
  end

  defmodule CloseAfterBlockHandler do
    use Xander.ChainSync

    def start_link(opts) do
      Xander.ChainSync.start_link(__MODULE__, opts)
    end

    @impl Xander.ChainSync
    def handle_block(block, state) do
      send(state[:test_pid], {:block_received, block})
      {:close, state}
    end
  end

  defmodule DefaultRollbackHandler do
    use Xander.ChainSync

    def start_link(opts) do
      Xander.ChainSync.start_link(__MODULE__, opts)
    end

    @impl Xander.ChainSync
    def handle_block(_block, state) do
      {:ok, :next_block, state}
    end

    # Does NOT override handle_rollback - uses the default from __using__ macro
  end

  defp test_transport do
    %Transport{
      type: :socket,
      client: TestClient,
      setopts_module: TestSetoptsModule,
      path: {:local, "/tmp/test.socket"},
      port: 0,
      connect_opts: []
    }
  end

  defp build_handshake_accept_response(version \\ 32784, network_magic \\ 764_824_073) do
    cbor_payload = CBOR.encode([1, version, [network_magic, %{"query" => true}]])
    wrap_in_multiplexer(cbor_payload, 0)
  end

  defp build_await_reply_response do
    cbor_payload = CBOR.encode([1])
    wrap_in_multiplexer(cbor_payload, 5)
  end

  # The slot of the test block with the given number.
  defp block_slot(block_number), do: block_number * 20

  defp block_header(block_number, block_body_size) do
    [[block_number, block_slot(block_number), 2, 3, 4, 5, block_body_size, 7, 8, 9], []]
  end

  # The point of the test block built by build_roll_forward_response/2.
  defp block_point(block_number, block_body_size \\ 4) do
    hash =
      block_number
      |> block_header(block_body_size)
      |> CBOR.encode()
      |> Xander.Blake2b.hash256()
      |> Base.encode16(case: :lower)

    {block_slot(block_number), hash}
  end

  defp build_roll_forward_response(block_number, block_body_size, tip_slot \\ 150_000_000) do
    header_content = [
      7,
      [block_header(block_number, block_body_size), [], [], %{}, []]
    ]

    header_bytes = CBOR.encode(header_content)

    header = %CBOR.Tag{
      tag: @encoded_cbor_data_tag,
      value: %CBOR.Tag{
        tag: :bytes,
        value: header_bytes
      }
    }

    tip_block_bytes = :crypto.strong_rand_bytes(32)

    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      100
    ]

    cbor_payload = CBOR.encode([2, header, tip])
    wrap_in_multiplexer(cbor_payload, 5)
  end

  defp build_roll_backward_response(slot_number, block_bytes \\ nil, tip_slot \\ 150_000_000) do
    block_bytes = block_bytes || :crypto.strong_rand_bytes(32)

    point = [
      slot_number,
      %CBOR.Tag{tag: :bytes, value: block_bytes}
    ]

    tip_block_bytes = :crypto.strong_rand_bytes(32)

    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      100
    ]

    cbor_payload = CBOR.encode([3, point, tip])
    wrap_in_multiplexer(cbor_payload, 5)
  end

  defp build_roll_backward_origin_response(tip_slot \\ 150_000_000) do
    # Empty point represents origin
    point = []
    tip_block_bytes = :crypto.strong_rand_bytes(32)

    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      100
    ]

    cbor_payload = CBOR.encode([3, point, tip])
    wrap_in_multiplexer(cbor_payload, 5)
  end

  defp build_intersect_found_response(
         point_slot,
         point_block_bytes,
         tip_slot \\ 150_000_000
       ) do
    point = [
      point_slot,
      %CBOR.Tag{tag: :bytes, value: point_block_bytes}
    ]

    tip_block_bytes = :crypto.strong_rand_bytes(32)

    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      200
    ]

    cbor_payload = CBOR.encode([5, point, tip])
    wrap_in_multiplexer(cbor_payload, 5)
  end

  defp build_intersect_not_found_response(tip_slot \\ 150_000_000) do
    tip = [[tip_slot, %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}], 200]
    cbor_payload = CBOR.encode([6, tip])
    wrap_in_multiplexer(cbor_payload, 5)
  end

  defmodule RecordingCloseClient do
    defdelegate send(socket, data), to: Xander.ChainSyncTest.TestClient
    defdelegate recv(socket, length, timeout), to: Xander.ChainSyncTest.TestClient

    def close(socket) do
      Kernel.send(self(), {:closed, socket})
      :ok
    end
  end

  defp wrap_in_multiplexer(cbor_payload, protocol_id) do
    timestamp = <<0, 0, 0, 0>>
    mode_and_protocol = <<0::1, protocol_id::15>>
    size = <<byte_size(cbor_payload)::big-16>>
    timestamp <> mode_and_protocol <> size <> cbor_payload
  end

  describe "__using__/1 macro" do
    test "provides default handle_rollback implementation" do
      # The default implementation just returns {:ok, :next_block, state}
      # Using DefaultRollbackHandler which doesn't override handle_rollback
      state = %{some: :state}
      point = %{slot_number: 12345, block_hash: "abc123"}

      assert {:ok, :next_block, ^state} = DefaultRollbackHandler.handle_rollback(point, state)
    end

    test "generates child_spec/1" do
      opts = [network: :mainnet, path: "/tmp/test.socket", type: :socket]
      spec = TestHandler.child_spec(opts)

      assert %{
               id: TestHandler,
               start: {TestHandler, :start_link, [^opts]},
               type: :worker,
               restart: :temporary,
               shutdown: 5_000
             } = spec
    end
  end

  describe "callback_mode/0" do
    test "returns :state_functions" do
      assert ChainSync.callback_mode() == :state_functions
    end
  end

  describe "init/1" do
    test "initializes to disconnected state with connect action" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        network: :mainnet
      }

      assert {:ok, :disconnected, ^data, actions} = ChainSync.init(data)
      assert [{:next_event, :internal, :connect}] = actions
    end
  end

  describe "disconnected/3" do
    test "transitions to connected state on successful connection" do
      transport = test_transport()

      data = %ChainSync{
        client_module: TestHandler,
        transport: transport,
        network: :mainnet,
        socket: nil
      }

      result = ChainSync.disconnected(:internal, :connect, data)

      assert {:next_state, :connected, updated_data, actions} = result
      assert updated_data.socket != nil
      assert [{:next_event, :internal, :establish}] = actions
    end

    test "schedules a connection retry on connection error" do
      defmodule FailingClient do
        def connect(_address, _port, _opts, _timeout) do
          {:error, :econnrefused}
        end
      end

      transport = %Transport{
        type: :socket,
        client: FailingClient,
        setopts_module: TestSetoptsModule,
        path: {:local, "/tmp/test.socket"},
        port: 0,
        connect_opts: []
      }

      data = %ChainSync{
        client_module: TestHandler,
        transport: transport,
        network: :mainnet
      }

      log =
        capture_log(fn ->
          result = ChainSync.disconnected(:internal, :connect, data)
          assert {:keep_state, ^data, [{:state_timeout, 5_000, :retry_connect}]} = result
        end)

      assert log =~ "Error reaching socket"
    end

    test "connects again when the retry timeout fires" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        network: :mainnet
      }

      assert {:keep_state, ^data, [{:next_event, :internal, :connect}]} =
               ChainSync.disconnected(:state_timeout, :retry_connect, data)
    end

    test "returns error when called with call event" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        network: :mainnet
      }

      from = {self(), make_ref()}
      result = ChainSync.disconnected({:call, from}, :some_command, data)

      assert {:keep_state, ^data, actions} = result
      assert [{:reply, ^from, {:error, :disconnected}}] = actions
    end
  end

  describe "start_link/2" do
    test "ignores start when sync_from is :origin and network is not :yaci_devkit" do
      log =
        capture_log(fn ->
          result =
            ChainSync.start_link(TestHandler,
              network: :mainnet,
              path: "/tmp/test.socket",
              port: 0,
              type: :socket,
              sync_from: :origin
            )

          assert result == :ignore
        end)

      assert log =~
               "Syncing from origin is only supported on the yaci_devkit network"
    end

    test "ignores start when sync_from is :conway on an unsupported network" do
      log =
        capture_log(fn ->
          assert :ignore ==
                   ChainSync.start_link(TestHandler,
                     network: :sanchonet,
                     path: "/tmp/test.socket",
                     port: 0,
                     type: :socket,
                     sync_from: :conway
                   )
        end)

      assert log =~ "Syncing from conway is only supported"
    end

    test "ignores start when sync_from is :babbage on an unsupported network" do
      log =
        capture_log(fn ->
          assert :ignore ==
                   ChainSync.start_link(TestHandler,
                     network: :sanchonet,
                     path: "/tmp/test.socket",
                     port: 0,
                     type: :socket,
                     sync_from: :babbage
                   )
        end)

      assert log =~ "Syncing from babbage is only supported"
    end

    test "ignores start when sync_from is :alonzo on an unsupported network" do
      log =
        capture_log(fn ->
          assert :ignore ==
                   ChainSync.start_link(TestHandler,
                     network: :preprod,
                     path: "/tmp/test.socket",
                     port: 0,
                     type: :socket,
                     sync_from: :alonzo
                   )
        end)

      assert log =~ "Syncing from alonzo is only supported"
    end

    test "ignores start when sync_from is {:points, points} with invalid points" do
      hash = String.duplicate("ab", 32)
      # The slot of a block is a 64-bit number.
      too_large = {0x10000000000000000, hash}

      for points <- [
            [],
            [{1, "not a hash"}],
            [{-1, hash}],
            [too_large],
            [{1, hash}, too_large],
            :invalid
          ] do
        log =
          capture_log(fn ->
            assert :ignore ==
                     ChainSync.start_link(TestHandler,
                       network: :preview,
                       path: "/tmp/test.socket",
                       port: 0,
                       type: :socket,
                       sync_from: {:points, points}
                     )
          end)

        assert log =~ "sync_from: {:points, points} expects a non-empty list"
      end
    end

    # The first point is taken as the last block that the client handled.
    @tag capture_log: true
    test "sorts the points of sync_from: {:points, points} newest first" do
      [oldest, middle, newest] = Enum.map(1..3, &block_point/1)
      {slot, hash} = middle

      {:ok, pid} =
        ChainSync.start_link(TestHandler,
          network: :preview,
          path: "/tmp/nonexistent.socket",
          port: 0,
          type: :socket,
          sync_from: {:points, [oldest, newest, middle, {slot, String.upcase(hash)}]}
        )

      assert {:disconnected, %ChainSync{recent_points: recent_points}} = :sys.get_state(pid)
      assert recent_points.points == [newest, middle, oldest]
      assert recent_points.size == 3
      GenServer.stop(pid)
    end

    test "ignores start when the points of sync_from are an improper list" do
      hash = String.duplicate("ab", 32)

      for points <- [[{1, hash} | {2, hash}], [{1, hash} | :invalid]] do
        {result, log} = with_log(fn -> start_syncing_from({:points, points}) end)
        assert result == :ignore
        assert log =~ "sync_from: {:points, points} expects a non-empty list"
      end
    end

    test "ignores start when sync_from: {slot, block_hash} is not a valid point" do
      hash = String.duplicate("ab", 32)

      for point <- [
            {1, "not a hash"},
            {1, String.duplicate("ab", 31)},
            {-1, hash},
            {0x10000000000000000, hash},
            {"1", hash},
            {1, nil}
          ] do
        {result, log} = with_log(fn -> start_syncing_from(point) end)
        assert result == :ignore
        assert log =~ "sync_from: {slot, block_hash} expects"
      end
    end

    @tag capture_log: true
    test "accepts an upper-case hash in sync_from: {slot, block_hash}" do
      {slot, hash} = block_point(1)
      assert {:ok, pid} = start_syncing_from({slot, String.upcase(hash)})
      assert {:disconnected, %ChainSync{sync_from: {^slot, ^hash}}} = :sys.get_state(pid)
      GenServer.stop(pid)
    end

    defp start_syncing_from(sync_from) do
      ChainSync.start_link(TestHandler,
        network: :preview,
        path: "/tmp/nonexistent.socket",
        port: 0,
        type: :socket,
        sync_from: sync_from
      )
    end

    test "ignores start when a hash of sync_from: {:points, points} does not have 32 bytes" do
      hash = String.duplicate("ab", 32)

      for size <- [0, 1, 28, 31, 33, 64] do
        points = [{2, hash}, {1, String.duplicate("ab", size)}]

        log =
          capture_log(fn ->
            assert :ignore ==
                     ChainSync.start_link(TestHandler,
                       network: :preview,
                       path: "/tmp/test.socket",
                       port: 0,
                       type: :socket,
                       sync_from: {:points, points}
                     )
          end)

        assert log =~ "sync_from: {:points, points} expects a non-empty list"
        assert log =~ inspect(points)
      end
    end

    test "ignores start when a slot of sync_from: {:points, points} is not an integer" do
      for slot <- [1.0, "1", nil] do
        points = [{slot, String.duplicate("ab", 32)}]

        log =
          capture_log(fn ->
            assert :ignore ==
                     ChainSync.start_link(TestHandler,
                       network: :preview,
                       path: "/tmp/test.socket",
                       port: 0,
                       type: :socket,
                       sync_from: {:points, points}
                     )
          end)

        assert log =~ "sync_from: {:points, points} expects a non-empty list"
      end
    end

    test "ignores start when max_in_flight is not an integer" do
      for max_in_flight <- [1.5, "2", nil] do
        log =
          capture_log(fn ->
            assert :ignore ==
                     ChainSync.start_link(TestHandler,
                       network: :preview,
                       path: "/tmp/test.socket",
                       port: 0,
                       type: :socket,
                       max_in_flight: max_in_flight
                     )
          end)

        assert log =~ "max_in_flight must be a positive integer"
      end
    end

    test "keeps the number of requests of :max_in_flight in flight" do
      {pid, node} = start_with_node(max_in_flight: 3)
      assert new_requests(pid, node) == List.duplicate(next_request(), 3)

      # A new request is sent for each reply.
      :ok = :gen_tcp.send(node, build_roll_backward_to(block_point(0)))
      assert new_requests(pid, node) == [next_request()]

      blocks = build_roll_forward_response(1, 4) <> build_roll_forward_response(2, 4)
      :ok = :gen_tcp.send(node, blocks)
      assert_receive {:block_received, %{block_number: 2}}, 5_000
      assert new_requests(pid, node) == List.duplicate(next_request(), 2)
    end

    test "keeps one request in flight when :max_in_flight is not given" do
      {pid, node} = start_with_node([])
      assert new_requests(pid, node) == [next_request()]

      :ok = :gen_tcp.send(node, build_roll_backward_to(block_point(0)))
      assert new_requests(pid, node) == [next_request()]
    end

    # Starts a process that syncs from block 0, and gives the socket of the
    # node that it connects to. The handshake and the intersection are done.
    defp start_with_node(opts) do
      {pid, node, _listener} = start_and_accept([sync_from: block_point(0)] ++ opts)
      :ok = :gen_tcp.send(node, build_handshake_accept_response())
      assert find_intersect_points(receive_message(node)) == [block_point(0)]
      :ok = :gen_tcp.send(node, build_intersect_found_at(block_point(0)))
      {pid, node}
    end

    # Starts a process, and gives the socket of the node that it connects to, which
    # received the proposal of the handshake.
    defp start_and_accept(opts) do
      # A path in the build directory can be too long for a Unix socket.
      name = "xander-#{Base.url_encode64(:crypto.strong_rand_bytes(6))}.socket"
      path = Xander.TestSocket.path(name)
      on_exit(fn -> File.rm(path) end)

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])

      opts =
        [network: :mainnet, path: path, port: 0, type: :socket] ++ opts ++ [test_pid: self()]

      pid =
        start_supervised!(%{
          id: ChainSync,
          start: {ChainSync, :start_link, [TestHandler, opts]},
          restart: :temporary
        })

      {:ok, node} = :gen_tcp.accept(listener, 5_000)
      _proposal = receive_message(node)
      {pid, node, listener}
    end

    # The payload of the next message that the node receives.
    defp receive_message(node, timeout \\ 5_000) do
      with {:ok, <<_timestamp::32, _protocol::16, size::16>>} <- :gen_tcp.recv(node, 8, timeout) do
        {:ok, payload} = :gen_tcp.recv(node, size, 5_000)
        payload
      end
    end

    # The messages that the process sent since the last call, at least one. The
    # process replies to :sys.get_state/1 after it handled the event in which it
    # sent the first one, so all the messages of that event are in the socket.
    defp new_requests(pid, node) do
      request = receive_message(node)
      assert {:syncing, _data} = :sys.get_state(pid)
      [request | messages_in_socket(node)]
    end

    defp messages_in_socket(node) do
      case receive_message(node, 0) do
        {:error, :timeout} -> []
        payload -> [payload | messages_in_socket(node)]
      end
    end

    test "ignores start when max_in_flight is not a positive integer" do
      log =
        capture_log(fn ->
          assert :ignore ==
                   ChainSync.start_link(TestHandler,
                     network: :preview,
                     path: "/tmp/test.socket",
                     port: 0,
                     type: :socket,
                     max_in_flight: 0
                   )
        end)

      assert log =~ "max_in_flight must be a positive integer"
    end

    test "ignores start when max_message_size is not a positive integer or :infinity" do
      for max_message_size <- [0, -1, 1.5, "1", nil, :foo] do
        log =
          capture_log(fn ->
            assert :ignore ==
                     ChainSync.start_link(TestHandler,
                       network: :preview,
                       path: "/tmp/test.socket",
                       port: 0,
                       type: :socket,
                       max_message_size: max_message_size
                     )
          end)

        assert log =~
                 "max_message_size must be a positive integer or :infinity, got: " <>
                   inspect(max_message_size)
      end
    end

    @tag capture_log: true
    test "does not give the options to the client" do
      for {opts, max_message_size} <- [
            {[], 1_048_576},
            {[max_message_size: 1], 1},
            {[max_message_size: 1_048_577], 1_048_577},
            {[max_message_size: :infinity], :infinity},
            {[max_message_size: 2, max_message_size: 1], 2}
          ] do
        {:ok, pid} =
          ChainSync.start_link(
            TestHandler,
            [network: :preview, path: "/tmp/nonexistent.socket", port: 0, type: :socket] ++
              opts ++ [max_in_flight: 2, sync_from: :conway, test_pid: self(), other: 1]
          )

        assert {:disconnected, %ChainSync{} = data} = :sys.get_state(pid)
        assert data.max_message_size == max_message_size
        assert data.state == [test_pid: self(), other: 1]
        GenServer.stop(pid)
      end
    end

    @tag capture_log: true
    test "allows sync_from :origin when network is :yaci_devkit" do
      # This will fail to actually connect but won't be ignored
      result =
        ChainSync.start_link(TestHandler,
          network: :yaci_devkit,
          path: "/tmp/nonexistent.socket",
          port: 0,
          type: :socket,
          sync_from: :origin
        )

      # It will either start or fail to connect, but not be ignored
      assert result != :ignore
      # Clean up if it started
      case result do
        {:ok, pid} -> GenServer.stop(pid)
        _ -> :ok
      end
    end
  end

  # Serves queued binaries in order, honoring the requested length, so that
  # header (8 bytes) and payload reads behave like a real socket.
  #
  # Set :recv_chunk_size to return at most that many bytes for each read of
  # any length (length 0), and :recv_empty_error to choose the error returned
  # once the queue is empty.
  defmodule QueuedRecvClient do
    def send(_socket, data) do
      Kernel.send(self(), {:sent, data})
      :ok
    end

    def close(_socket), do: :ok

    def recv(_socket, length, _timeout) do
      chunk_size = Process.get(:recv_chunk_size)

      case Process.get(:queued_recv, <<>>) do
        <<>> ->
          {:error, Process.get(:recv_empty_error, :no_more_responses)}

        buffer when length == 0 and is_integer(chunk_size) and byte_size(buffer) > chunk_size ->
          <<chunk::binary-size(^chunk_size), rest::binary>> = buffer
          Process.put(:queued_recv, rest)
          {:ok, chunk}

        buffer when length == 0 ->
          Process.put(:queued_recv, <<>>)
          {:ok, buffer}

        <<chunk::binary-size(^length), rest::binary>> ->
          Process.put(:queued_recv, rest)
          {:ok, chunk}
      end
    end
  end

  defmodule ClosingQueuedClient do
    defdelegate send(socket, data), to: QueuedRecvClient
    defdelegate recv(socket, length, timeout), to: QueuedRecvClient
    defdelegate close(socket), to: Xander.ChainSyncTest.RecordingCloseClient
  end

  # Acts as a node: replies to the handshake and msgFindIntersect with the
  # :responses given in the connect options, then sends one of the :replies
  # to the process, as a socket message, for each msgRequestNext.
  defmodule FakeNodeClient do
    @next_request CBOR.encode([0])

    def connect(_address, _port, opts, _timeout) do
      Process.put(:fake_responses, Keyword.fetch!(opts, :responses))
      Process.put(:fake_replies, Keyword.fetch!(opts, :replies))
      {:ok, make_ref()}
    end

    def recv(_socket, _length, _timeout) do
      case Process.get(:fake_responses) do
        [response | rest] ->
          Process.put(:fake_responses, rest)
          {:ok, response}

        [] ->
          {:error, :timeout}
      end
    end

    def send(socket, data) do
      for <<_timestamp::32, _protocol::16, size::16, payload::binary-size(size) <- data>>,
          payload == @next_request do
        case Process.get(:fake_replies) do
          [reply | rest] ->
            Process.put(:fake_replies, rest)
            Kernel.send(self(), {:tcp, socket, reply})

          [] ->
            :ok
        end
      end

      :ok
    end

    def close(_socket), do: :ok
  end

  # Acts as a node that has the points of :node_points on its chain: replies to
  # msgFindIntersect with the first of the sent points that is one of them.
  defmodule IntersectNodeClient do
    def send(_socket, data) do
      Kernel.send(self(), {:sent, data})
      <<_timestamp::32, _protocol::16, size::16, payload::binary-size(size), _::binary>> = data
      Process.put(:node_request, CBOR.decode(payload))
      :ok
    end

    def recv(_socket, 0, _timeout) do
      {:ok, [4, points], ""} = Process.get(:node_request)
      tip = [[150_000_000, %CBOR.Tag{tag: :bytes, value: <<0::256>>}], 200]

      reply =
        case Enum.find(points, &on_chain?/1) do
          nil -> CBOR.encode([6, tip])
          point -> CBOR.encode([5, point, tip])
        end

      {:ok, <<0::32, 5::16, byte_size(reply)::16, reply::binary>>}
    end

    def close(_socket), do: :ok

    defp on_chain?([slot, %CBOR.Tag{tag: :bytes, value: hash}]),
      do: {slot, Base.encode16(hash, case: :lower)} in Process.get(:node_points)
  end

  defmodule RecordingIntersectClient do
    defdelegate send(socket, data), to: IntersectNodeClient
    defdelegate recv(socket, length, timeout), to: IntersectNodeClient
    defdelegate close(socket), to: Xander.ChainSyncTest.RecordingCloseClient
  end

  defmodule RecordingSetoptsModule do
    def setopts(_socket, opts) do
      send(self(), {:setopts, opts})
      :ok
    end
  end

  describe "connected/3" do
    test "closes the socket and schedules a retry when the handshake fails" do
      socket = {:test_error, :timeout}

      data = %ChainSync{
        client_module: TestHandler,
        transport: %Transport{test_transport() | client: RecordingCloseClient},
        socket: socket,
        network: :mainnet
      }

      log =
        capture_log(fn ->
          assert {:next_state, :disconnected, %ChainSync{socket: nil},
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.connected(:internal, :establish, data)
        end)

      assert log =~ "Error establishing handshake"
      assert_received {:closed, ^socket}
    end
  end

  describe "connected/3 and the replies to the handshake" do
    defp handshake(bytes, chunk_size \\ nil) do
      Process.put(:queued_recv, bytes)
      Process.put(:recv_chunk_size, chunk_size)
      recent_points = RecentPoints.new([block_point(3), block_point(2)])

      data = %ChainSync{
        queued_data()
        | network: :mainnet,
          in_flight: 0,
          recent_points: recent_points
      }

      {result, log} = with_log(fn -> ChainSync.connected(:internal, :establish, data) end)
      {result, log, recent_points}
    end

    test "accepts a reply in one read, or split across reads and segments" do
      reply = build_handshake_accept_response()

      for bytes <- [reply, split_into_segments(reply, 3)], size <- [nil, 1, 7, 9] do
        assert {{:next_state, :catching_up, %ChainSync{}, actions}, _log, _points} =
                 handshake(bytes, size)

        assert actions == [{:next_event, :internal, :find_intersection}]
      end
    end

    test "connects again, and keeps the recent points, after each other reply" do
      payloads = [
        # Accept, with a byte that follows it, and with a version that is too old.
        CBOR.encode([1, 32784, [1, false]]) <> <<0>>,
        CBOR.encode([1, 32780, [1, false]]),
        # msgRefuse.
        CBOR.encode([2, [0, [32784]]]),
        CBOR.encode([2, [2, 32784, "refused"]]),
        CBOR.encode([2, 5]),
        # msgQueryReply.
        CBOR.encode([3, %{32784 => [2, false]}]),
        CBOR.encode([99]),
        # Invalid CBOR, text, and a part of a message.
        <<0xFF>>,
        <<0x1C>>,
        "HTTP/1.1 400 Bad Request",
        <<0x83, 0x01>>
      ]

      for payload <- payloads do
        {result, log, points} = handshake(wrap_in_multiplexer(payload, 0))

        assert {:next_state, :disconnected, %ChainSync{socket: nil, recent_points: ^points},
                [{:state_timeout, 5_000, :retry_connect}]} = result

        assert log =~ "Error establishing handshake"
      end
    end
  end

  describe "connected/3 and a reply to the handshake that is too large" do
    # A refusal that has a text of the given size.
    defp refusal(text_size),
      do: CBOR.encode([2, [2, 32784, :binary.copy("x", text_size)]])

    test "logs, closes the socket and connects again" do
      reply = refusal(65_536 - 9)
      assert byte_size(reply) > 65_536

      for size <- [nil, 9_216],
          payload <- [reply, binary_part(refusal(100_000), 0, 65_537)] do
        Process.put(:queued_recv, segments(payload))
        Process.put(:recv_chunk_size, size)
        recent_points = RecentPoints.new([block_point(3)])
        data = queued_data()

        data = %ChainSync{
          data
          | network: :mainnet,
            recent_points: recent_points,
            transport: %Transport{data.transport | client: ClosingQueuedClient}
        }

        socket = data.socket
        {result, log} = with_log(fn -> ChainSync.connected(:internal, :establish, data) end)

        assert {:next_state, :disconnected, %ChainSync{socket: nil} = data,
                [{:state_timeout, 5_000, :retry_connect}]} = result

        assert data.recent_points == recent_points
        assert log =~ "Error establishing handshake: :message_too_large"
        assert_received {:closed, ^socket}
      end
    end

    # The limit of the handshake is not the one of :max_message_size.
    test "does not depend on :max_message_size" do
      for max_message_size <- [1, :infinity] do
        data = %ChainSync{queued_data() | network: :mainnet, max_message_size: max_message_size}
        Process.put(:recv_chunk_size, nil)

        Process.put(:queued_recv, build_handshake_accept_response())

        assert {:next_state, :catching_up, _, _} =
                 ChainSync.connected(:internal, :establish, data)

        Process.put(:queued_recv, segments(refusal(65_536)))

        {result, log} = with_log(fn -> ChainSync.connected(:internal, :establish, data) end)
        assert {:next_state, :disconnected, %ChainSync{}, _actions} = result
        assert log =~ "Error establishing handshake: :message_too_large"
      end
    end
  end

  describe "an event that has no meaning for the process" do
    test "is ignored in each state" do
      data = queued_data()

      for state <- [:disconnected, :connected, :catching_up, :syncing],
          {type, event} <- [
            {:cast, :x},
            {:info, :x},
            {:timeout, :x},
            {{:timeout, :partial_message}, make_ref()},
            {:internal, :x}
          ] do
        assert apply(ChainSync, state, [type, event, data]) == :keep_state_and_data
      end
    end

    @tag capture_log: true
    test "does not stop a process that is disconnected" do
      {:ok, pid} = start_syncing_from({:points, [block_point(1)]})
      :gen_statem.cast(pid, :x)
      send(pid, :x)
      assert {:disconnected, %ChainSync{}} = :sys.get_state(pid)
      assert :gen_statem.call(pid, :x) == {:error, :disconnected}
      GenServer.stop(pid)
    end
  end

  describe "catching_up/3 :find_intersection" do
    test "closes the socket and schedules a retry when the intersection is not found" do
      socket = {:test_response, build_intersect_not_found_response()}

      data = %ChainSync{
        client_module: TestHandler,
        transport: %Transport{test_transport() | client: RecordingCloseClient},
        socket: socket,
        network: :mainnet,
        sync_from: {100_000, String.duplicate("ab", 32)}
      }

      log =
        capture_log(fn ->
          assert {:next_state, :disconnected, %ChainSync{socket: nil},
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.catching_up(:internal, :find_intersection, data)
        end)

      assert log =~ "Find intersection failed: :intersection_not_found"
      assert_received {:closed, ^socket}
    end

    test "closes the socket and schedules a retry when the node does not reply" do
      socket = {:test_error, :timeout}

      data = %ChainSync{
        client_module: TestHandler,
        transport: %Transport{test_transport() | client: RecordingCloseClient},
        socket: socket,
        network: :mainnet,
        sync_from: :conway
      }

      log =
        capture_log(fn ->
          assert {:next_state, :disconnected, %ChainSync{socket: nil},
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.catching_up(:internal, :find_intersection, data)
        end)

      assert log =~ "Find intersection failed: :timeout"
      assert_received {:closed, ^socket}
    end
  end

  describe "catching_up/3 socket message handling" do
    @tag capture_log: true
    test "reconnects on tcp_closed during state transition" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        socket: make_ref(),
        state: []
      }

      result = ChainSync.catching_up(:info, {:tcp_closed, data.socket}, data)

      assert {:next_state, :disconnected, %ChainSync{socket: nil},
              [{:state_timeout, 5_000, :retry_connect}]} = result
    end

    @tag capture_log: true
    test "reconnects on ssl_closed during state transition" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        socket: make_ref(),
        state: []
      }

      result = ChainSync.catching_up(:info, {:ssl_closed, data.socket}, data)

      assert {:next_state, :disconnected, %ChainSync{socket: nil},
              [{:state_timeout, 5_000, :retry_connect}]} = result
    end
  end

  defmodule CountingHandler do
    use Xander.ChainSync

    @impl Xander.ChainSync
    def handle_block(block, state) do
      send(state.test_pid, {:block_received, block})
      {:ok, :next_block, %{state | count: state.count + 1}}
    end

    @impl Xander.ChainSync
    def handle_rollback(point, state) do
      send(state.test_pid, {:rollback_received, point})
      {:ok, :next_block, state}
    end
  end

  defp queued_data(client_module \\ CountingHandler) do
    transport = %Transport{
      test_transport()
      | client: QueuedRecvClient,
        setopts_module: RecordingSetoptsModule
    }

    # Syncing, with a request in flight.
    %ChainSync{
      client_module: client_module,
      transport: transport,
      socket: make_ref(),
      in_flight: 1,
      state: %{test_pid: self(), count: 0}
    }
  end

  # msgRequestNext
  defp next_request, do: CBOR.encode([0])

  # Payloads of the messages sent to the node, without the multiplexer header
  # (which holds a timestamp).
  #
  # Pipelined requests sent together are kept as a single binary.
  defp sent_requests do
    receive do
      {:sent, data} -> [data |> payloads() |> IO.iodata_to_binary() | sent_requests()]
    after
      0 -> []
    end
  end

  defp payloads(
         <<_timestamp::32, _protocol::16, size::16, payload::binary-size(size), rest::binary>>
       ),
       do: [payload | payloads(rest)]

  defp payloads(<<>>), do: []

  # Splits a multiplexed message into multiplexer segments of at most
  # segment_size payload bytes.
  defp split_into_segments(message, segment_size) do
    <<_header::binary-size(8), payload::binary>> = message

    payload
    |> chunk_binary(segment_size)
    |> Enum.map_join(&wrap_in_multiplexer(&1, 5))
  end

  defp chunk_binary(binary, size) when byte_size(binary) <= size, do: [binary]

  defp chunk_binary(binary, size) do
    <<chunk::binary-size(^size), rest::binary>> = binary
    [chunk | chunk_binary(rest, size)]
  end

  defp point_bytes({_slot, hash}), do: Base.decode16!(hash, case: :lower)

  defp build_roll_backward_to({slot, _hash} = point),
    do: build_roll_backward_response(slot, point_bytes(point))

  defp build_intersect_found_at({slot, _hash} = point),
    do: build_intersect_found_response(slot, point_bytes(point))

  defp build_intersect_found_origin_response do
    tip = [[150_000_000, %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}], 200]
    wrap_in_multiplexer(CBOR.encode([5, [], tip]), 5)
  end

  # The points of a msgFindIntersect payload, newest first.
  defp find_intersect_points(payload) do
    {:ok, [4, points], ""} = CBOR.decode(payload)

    Enum.map(points, fn
      [] -> :origin
      [slot, %CBOR.Tag{tag: :bytes, value: bytes}] -> {slot, Base.encode16(bytes, case: :lower)}
    end)
  end

  defp tcp(data, bytes), do: {:tcp, data.socket, bytes}

  # The data of an event that stays in, or moves to, the syncing state. There is
  # a timeout for the rest of a message only when the process waits for it.
  defp syncing({:next_state, :syncing, %ChainSync{} = data}) do
    assert data.partial_message_ref == nil
    data
  end

  defp syncing({:next_state, :syncing, %ChainSync{} = data, actions}) do
    assert [{{:timeout, :partial_message}, 30_000, ref}] = actions
    assert is_reference(ref) and data.partial_message_ref == ref
    assert MessageBuffer.pending?(data.buffer)
    data
  end

  # Sends each message to the syncing state, as separate socket reads. Before
  # the next read, the process handles the messages of the last one.
  defp deliver(data, messages) do
    Enum.reduce(messages, data, fn bytes, data ->
      :info |> ChainSync.syncing(tcp(data, bytes), data) |> syncing() |> handle_rest_of_read()
    end)
  end

  defp handle_rest_of_read(%ChainSync{socket: socket} = data) do
    receive do
      {:next_message, ^socket} = message ->
        :info |> ChainSync.syncing(message, data) |> syncing() |> handle_rest_of_read()
    after
      0 -> data
    end
  end

  defp flush_mailbox do
    receive do
      _ -> flush_mailbox()
    after
      0 -> :ok
    end
  end

  # Connects for the first time with block 0 as the sync_from target.
  defp first_connection(%ChainSync{} = data \\ queued_data()) do
    target = block_point(0)
    Process.put(:queued_recv, build_intersect_found_at(target))
    data = %ChainSync{data | sync_from: target, in_flight: 0}

    assert {:next_state, :syncing, data} =
             ChainSync.catching_up(:internal, :find_intersection, data)

    data
  end

  # Syncs blocks 1..n from block 0, then loses the connection.
  defp sync_and_disconnect(n) do
    data = first_connection()
    data = deliver(data, [build_roll_backward_to(block_point(0))])
    data = deliver(data, Enum.map(1..n//1, &build_roll_forward_response(&1, 4)))

    capture_log(fn ->
      assert {:next_state, :disconnected, data, [{:state_timeout, 5_000, :retry_connect}]} =
               ChainSync.syncing(:info, {:tcp_closed, data.socket}, data)

      send(self(), {:disconnected, data})
    end)

    assert_received {:disconnected, %ChainSync{} = data}
    flush_mailbox()
    %ChainSync{data | socket: make_ref()}
  end

  describe "catching_up/3 :find_intersection on the first connection" do
    test "intersects with the sync_from target and starts requesting blocks" do
      data = first_connection()
      target = block_point(0)

      assert [find_intersect, request] = sent_requests()
      assert find_intersect_points(find_intersect) == [target]
      assert request == next_request()
      assert data.in_flight == 1
      assert RecentPoints.newest(data.recent_points) == target
      assert_received {:setopts, [active: :once]}
    end

    test "does not pass the first rollback, to the target, to the client" do
      data = first_connection()
      _ = sent_requests()

      data = deliver(data, [build_roll_backward_to(block_point(0))])
      refute_received {:rollback_received, _}
      assert sent_requests() == [next_request()]

      data = deliver(data, [build_roll_forward_response(1, 4)])
      assert_received {:block_received, %{block_number: 1}}
      assert data.state.count == 1
    end

    test "does not pass the first rollback to the client when syncing from origin" do
      Process.put(:queued_recv, build_intersect_found_origin_response())
      data = %ChainSync{queued_data() | sync_from: :origin, in_flight: 0}

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      assert [find_intersect, _request] = sent_requests()
      assert find_intersect_points(find_intersect) == [:origin]

      deliver(data, [build_roll_backward_origin_response()])
      refute_received {:rollback_received, _}
    end

    test "passes the point of each block to the client" do
      data = first_connection()
      deliver(data, [build_roll_backward_to(block_point(0)), build_roll_forward_response(1, 4)])

      {slot, hash} = block_point(1)
      assert_received {:block_received, %{block_number: 1, slot_number: ^slot, block_hash: ^hash}}
    end
  end

  describe "catching_up/3 :find_intersection after a reconnect" do
    test "resumes from the last block passed to the client" do
      data = sync_and_disconnect(5)
      Process.put(:queued_recv, build_intersect_found_at(block_point(5)))

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      assert [find_intersect, request] = sent_requests()
      # The recent points, newest first. Block 0 is the start point.
      assert find_intersect_points(find_intersect) == Enum.map(5..0//-1, &block_point/1)
      assert request == next_request()

      data =
        deliver(data, [build_roll_backward_to(block_point(5)), build_roll_forward_response(6, 4)])

      refute_received {:rollback_received, _}
      refute_received {:block_received, %{block_number: 5}}
      assert_received {:block_received, %{block_number: 6}}
      assert RecentPoints.newest(data.recent_points) == block_point(6)
    end

    test "passes the first rollback to the client when the intersection is older than the last block" do
      data = sync_and_disconnect(5)
      Process.put(:queued_recv, build_intersect_found_at(block_point(3)))

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      data =
        deliver(data, [build_roll_backward_to(block_point(3)), build_roll_forward_response(4, 4)])

      {slot, hash} = block_point(3)
      assert_received {:rollback_received, %{slot_number: ^slot, block_hash: ^hash}}
      assert_received {:block_received, %{block_number: 4}}
      assert data.recent_points.points == Enum.map(4..0//-1, &block_point/1)
    end

    test "stops when none of the points is on the node's chain" do
      %ChainSync{transport: %Transport{} = transport} = data = sync_and_disconnect(2)
      socket = {:test_response, build_intersect_not_found_response()}
      transport = %Transport{transport | client: RecordingCloseClient}
      data = %ChainSync{data | transport: transport, socket: socket, not_found_replies: 59}

      log =
        capture_log(fn ->
          assert {:stop, {:shutdown, :intersection_not_found}, %ChainSync{socket: nil}} =
                   ChainSync.catching_up(:internal, :find_intersection, data)
        end)

      assert log =~ "Could not resume chain sync"
      assert_received {:closed, ^socket}
    end

    # The client would get all the blocks since the start a second time.
    test "does not fall back to the start point when all the recent points are newer" do
      data = first_connection()

      %ChainSync{} =
        data =
        deliver(data, [build_roll_backward_to(block_point(0)), build_roll_forward_response(1, 4)])

      recent = Enum.reduce(2..2_161, data.recent_points, &RecentPoints.push(&2, block_point(&1)))
      flush_mailbox()

      Process.put(:queued_recv, build_intersect_not_found_response())

      log =
        capture_log(fn ->
          data = %ChainSync{data | recent_points: recent, not_found_replies: 59}

          assert {:stop, {:shutdown, :intersection_not_found}, %ChainSync{}} =
                   ChainSync.catching_up(:internal, :find_intersection, data)
        end)

      assert log =~ "Could not resume chain sync"
      assert [find_intersect] = sent_requests()
      points = find_intersect_points(find_intersect)
      assert hd(points) == block_point(2_161)
      refute block_point(0) in points
      refute_received {:rollback_received, _}
    end

    test "resumes when the node's reply is split across socket reads" do
      data = sync_and_disconnect(5)
      Process.put(:queued_recv, build_intersect_found_at(block_point(5)))
      Process.put(:recv_chunk_size, 7)

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      assert RecentPoints.newest(data.recent_points) == block_point(5)
    end

    # Only msgIntersectNotFound means that the node has none of the points.
    test "retries, and keeps the points, when the node's reply is not understood" do
      replies = [
        wrap_in_multiplexer(CBOR.encode([99]), 5),
        build_await_reply_response(),
        binary_part(build_intersect_found_at(block_point(5)), 0, 20)
      ]

      for reply <- replies do
        data = sync_and_disconnect(5)
        Process.put(:queued_recv, reply)

        log =
          capture_log(fn ->
            assert {:next_state, :disconnected, %ChainSync{socket: nil, recent_points: points},
                    [{:state_timeout, 5_000, :retry_connect}]} =
                     ChainSync.catching_up(:internal, :find_intersection, data)

            assert RecentPoints.newest(points) == block_point(5)
          end)

        assert log =~ "Find intersection failed"
        flush_mailbox()
      end
    end

    test "resumes from the points given in sync_from" do
      points = [block_point(9), block_point(8)]

      data = %ChainSync{
        queued_data()
        | sync_from: {:points, points},
          recent_points: RecentPoints.new(points),
          in_flight: 0
      }

      Process.put(:queued_recv, build_intersect_found_at(block_point(8)))

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      assert [find_intersect, _request] = sent_requests()
      assert find_intersect_points(find_intersect) == points

      # Block 9 is no longer on the chain.
      deliver(data, [build_roll_backward_to(block_point(8))])
      {slot, hash} = block_point(8)
      assert_received {:rollback_received, %{slot_number: ^slot, block_hash: ^hash}}
    end
  end

  defmodule StopAtRollbackHandler do
    use Xander.ChainSync

    @impl Xander.ChainSync
    def handle_block(block, state) do
      send(state.test_pid, {:block_received, block})
      {:ok, :next_block, state}
    end

    @impl Xander.ChainSync
    def handle_rollback(point, state) do
      send(state.test_pid, {:rollback_received, point})
      {:ok, :stop}
    end
  end

  # Connects for the first time with the tip of the node as the sync_from
  # target.
  defp first_connection_at_tip(%ChainSync{} = data, {slot, _hash} = tip) do
    wire_tip = [[slot, %CBOR.Tag{tag: :bytes, value: point_bytes(tip)}], 100]
    tip_reply = wrap_in_multiplexer(CBOR.encode([6, wire_tip]), 5)

    # One read for the reply that has the tip.
    Process.put(:queued_recv, tip_reply <> build_intersect_found_at(tip))
    Process.put(:recv_chunk_size, byte_size(tip_reply))
    data = %ChainSync{data | sync_from: nil, in_flight: 0}

    assert {:next_state, :syncing, data} =
             ChainSync.catching_up(:internal, :find_intersection, data)

    Process.delete(:recv_chunk_size)
    data
  end

  # Loses the connection, and gives the data with the socket of the next one.
  defp lose_connection(data) do
    {result, _log} =
      with_log(fn -> ChainSync.syncing(:info, {:tcp_closed, data.socket}, data) end)

    assert {:next_state, :disconnected, %ChainSync{} = data,
            [{:state_timeout, 5_000, :retry_connect}]} = result

    flush_mailbox()
    %ChainSync{data | socket: make_ref()}
  end

  # Connects again to a node that has the newest of the recent points.
  defp resume(%ChainSync{} = data) do
    data = %ChainSync{data | socket: make_ref()}
    newest = RecentPoints.newest(data.recent_points)
    Process.put(:queued_recv, build_intersect_found_at(newest))

    assert {:next_state, :syncing, data} =
             ChainSync.catching_up(:internal, :find_intersection, data)

    assert [find_intersect, _request] = sent_requests()
    assert hd(find_intersect_points(find_intersect)) == newest
    data
  end

  # Connects to a node that has none of the points that it receives.
  defp find_intersection_with_no_point(%ChainSync{transport: %Transport{} = transport} = data) do
    socket = {:test_response, build_intersect_not_found_response()}

    data = %ChainSync{
      data
      | transport: %{transport | client: RecordingCloseClient},
        socket: socket
    }

    # Without colors, so that the log is the same in a terminal: the code that ends
    # the color comes before the end of the line.
    {result, log} =
      with_log([colors: [enabled: false]], fn ->
        ChainSync.catching_up(:internal, :find_intersection, data)
      end)

    assert_received {:closed, ^socket}

    case result do
      {:next_state, :disconnected, %ChainSync{socket: nil} = data, actions} ->
        assert actions == [{:state_timeout, 5_000, :retry_connect}]
        {:retry, %ChainSync{data | transport: transport, socket: make_ref()}, log}

      {:stop, reason, %ChainSync{socket: nil}} ->
        {:stop, reason, log}
    end
  end

  # Connects to a node that never has one of the points, until the process
  # stops. It keeps the points until then.
  defp find_no_point_until_stop(%ChainSync{} = data) do
    result =
      Enum.reduce(1..59, data, fn reply, data ->
        assert {:retry, retry_data, _log} = find_intersection_with_no_point(data)
        assert retry_data.not_found_replies == reply
        assert retry_data.recent_points == data.recent_points
        retry_data
      end)

    assert {:stop, _reason, _log} = find_intersection_with_no_point(result)
  end

  describe "catching_up/3 :find_intersection after a disconnect before the first event" do
    test "retries until the node has the sync_from point" do
      data = sync_and_disconnect(0)

      assert {:retry, data, log} = find_intersection_with_no_point(data)
      assert log =~ "Could not find the start point of chain sync"
      assert log =~ inspect(block_point(0))
      refute log =~ "Could not resume chain sync"
      assert RecentPoints.empty?(data.recent_points)

      assert {:retry, data, log} = find_intersection_with_no_point(data)
      assert log =~ "Find intersection failed: :intersection_not_found"

      data = first_connection(data)
      assert [find_intersect, _request] = sent_requests()
      assert find_intersect_points(find_intersect) == [block_point(0)]

      deliver(data, [build_roll_backward_to(block_point(0)), build_roll_forward_response(1, 4)])
      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 1}}
    end

    test "reads the tip again when the first tip is no longer on the chain" do
      data = queued_data() |> first_connection_at_tip(block_point(32)) |> lose_connection()

      assert {:retry, data, log} = find_intersection_with_no_point(data)
      assert log =~ "Could not find the start point of chain sync"

      # Block 32 of a different chain.
      new_tip = block_point(32, 5)
      data = first_connection_at_tip(data, new_tip)
      assert [read_tip, find_intersect, _request] = sent_requests()
      # A point that does not exist.
      assert find_intersect_points(read_tip) == [{1, String.duplicate("00", 32)}]
      assert find_intersect_points(find_intersect) == [new_tip]

      deliver(data, [build_roll_backward_to(new_tip), build_roll_forward_response(33, 5)])
      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 33}}
    end

    # A new tip would skip the blocks made while disconnected.
    test "resumes from the first tip when it is still on the chain" do
      tip = block_point(32)
      data = queued_data() |> first_connection_at_tip(tip) |> lose_connection()

      # Lost before the first reply, and then after the rollback to the tip.
      data = data |> resume() |> lose_connection()
      data = data |> resume() |> deliver([build_roll_backward_to(tip)]) |> lose_connection()

      # Lost before the reply to msgFindIntersect.
      {result, _log} =
        with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

      assert {:next_state, :disconnected, %ChainSync{} = data, _actions} = result
      flush_mailbox()

      data = resume(data)
      assert RecentPoints.newest(data.recent_points) == tip

      deliver(data, [build_roll_backward_to(tip), build_roll_forward_response(33, 4)])
      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 33}}
    end

    test "syncs from the origin again" do
      data = %ChainSync{queued_data() | sync_from: :origin, in_flight: 0}
      Process.put(:queued_recv, build_intersect_found_origin_response())

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      data = data |> deliver([build_roll_backward_origin_response()]) |> lose_connection()
      assert {:retry, data, _log} = find_intersection_with_no_point(data)

      Process.put(:queued_recv, build_intersect_found_origin_response())

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      assert [find_intersect, _request] = sent_requests()
      assert find_intersect_points(find_intersect) == [:origin]

      data = deliver(data, [build_roll_backward_origin_response()])
      refute_received {:rollback_received, _}

      # A second rollback to the origin is an event.
      data = data |> deliver([build_roll_backward_origin_response()]) |> lose_connection()
      assert {:stop, _reason, _log} = find_no_point_until_stop(data)
    end
  end

  describe "catching_up/3 :find_intersection after the first event" do
    test "stops after a block or a rollback, also after more disconnects" do
      tip = block_point(32)

      first_events = [
        [build_roll_backward_to(tip), build_roll_forward_response(33, 4)],
        [build_roll_forward_response(33, 4)],
        # Two messages in one read.
        [build_roll_backward_to(tip) <> build_roll_forward_response(33, 4)],
        [build_roll_backward_to(tip), build_roll_backward_to(block_point(31))],
        # The chain changed after the intersection was found.
        [build_roll_backward_to(block_point(31))],
        # The second rollback to the start point is passed to the client.
        [build_roll_backward_to(tip), build_roll_backward_to(tip)]
      ]

      for messages <- first_events do
        data = %ChainSync{queued_data() | max_in_flight: 2}
        data = data |> first_connection_at_tip(tip) |> deliver(messages) |> lose_connection()

        # No event on the two connections that follow.
        data = data |> resume() |> lose_connection()
        newest = RecentPoints.newest(data.recent_points)
        data = data |> resume() |> deliver([build_roll_backward_to(newest)]) |> lose_connection()

        assert {:stop, {:shutdown, :intersection_not_found}, log} =
                 find_no_point_until_stop(data)

        assert log =~ "Could not resume chain sync"
        refute log =~ "Could not find the start point of chain sync"
      end
    end

    test "stops when the first event comes after sync_from was used again" do
      data = queued_data() |> first_connection_at_tip(block_point(32)) |> lose_connection()
      assert {:retry, data, _log} = find_intersection_with_no_point(data)

      data = first_connection_at_tip(data, block_point(40))

      data =
        data
        |> deliver([build_roll_backward_to(block_point(40)), build_roll_forward_response(41, 4)])
        |> lose_connection()

      assert {:stop, {:shutdown, :intersection_not_found}, _log} =
               find_no_point_until_stop(data)
    end

    # The client closes the connection, but it got the event.
    test "counts a block and a rollback for which the client closes the connection" do
      tip = block_point(32)

      for {client_module, message} <- [
            {CloseAfterBlockHandler, build_roll_forward_response(33, 4)},
            {StopAtRollbackHandler, build_roll_backward_to(block_point(31))}
          ] do
        data = first_connection_at_tip(queued_data(client_module), tip)
        data = %ChainSync{data | state: %{test_pid: self()}}

        assert {:next_state, :disconnected, %ChainSync{} = data} =
                 ChainSync.syncing(:info, tcp(data, message), data)

        assert {:stop, {:shutdown, :intersection_not_found}, _log} =
                 find_no_point_until_stop(data)
      end
    end
  end

  # The points are the checkpoint of the client.
  describe "catching_up/3 :find_intersection with sync_from: {:points, points}" do
    # The points or the network can be wrong, and more replies do not change that.
    test "stops at the first reply when the node never found one of the points" do
      data = started_with(given_points(3))

      # A connection that gives no reply says nothing about the points.
      {result, _log} =
        with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

      assert {:next_state, :disconnected, %ChainSync{} = no_reply, _retry} = result

      for data <- [data, no_reply] do
        assert {:stop, {:shutdown, :intersection_not_found}, log} =
                 find_intersection_with_no_point(data)

        assert log =~ "Could not resume chain sync"
        refute log =~ "Connecting again"
      end
    end

    test "keeps the points, and stops after 60 replies, when the node found one of them before" do
      points = given_points(3)
      assert {:syncing, _sent, data} = connect(started_with(points), points)

      # Lost before the first reply, and after the skipped rollback. Neither is
      # an event.
      before_reply = lose_connection(data)
      after_rollback = data |> deliver([build_roll_backward_to(hd(points))]) |> lose_connection()

      for data <- [before_reply, after_rollback] do
        refute data.event_passed?

        assert {:stop, {:shutdown, :intersection_not_found}, log} =
                 find_no_point_until_stop(data)

        assert log =~ "Could not resume chain sync"
      end
    end

    test "syncs when the node has the points again" do
      points = given_points(3)
      assert {:syncing, _sent, data} = connect(started_with(points), points)
      assert {:retry, data, _log} = data |> lose_connection() |> find_intersection_with_no_point()
      assert {:retry, data, _log} = find_intersection_with_no_point(data)
      flush_mailbox()

      assert {:syncing, ^points, data} = connect(data, points)
      assert data.not_found_replies == 0
    end

    test "finds the only given point that is on the node's chain" do
      for {count, offset} <- [{20, 12}, {40, 21}, {1_000, 777}, {1_000, 999}] do
        points = given_points(count)
        point = Enum.at(points, offset)

        data = started_with(points)
        assert {:syncing, ^points, data} = connect(data, [point])
        assert_one_rollback(data, point)
      end
    end

    # For example, one point for each epoch.
    test "finds the newest given point that is on the node's chain when the points are sparse" do
      points = given_points(600) |> Enum.take_every(3)

      for {point, offset} <- Enum.with_index(points), offset > 0 do
        data = started_with(points)
        assert {:syncing, ^points, data} = connect(data, Enum.drop(points, offset))
        assert_one_rollback(data, point)
      end
    end

    test "finds the newest given point that is on the node's chain when they are of forks" do
      # The forks have blocks in the same slots.
      forks = for fork <- 1..3, do: given_points(60, fork)

      for fork <- forks, offset <- [1, 20, 21, 37, 58] do
        data = forks |> Enum.concat() |> started_with()
        assert {:syncing, sent, data} = connect(data, Enum.drop(fork, offset))
        assert Enum.sort(sent) == forks |> Enum.concat() |> Enum.sort()
        assert_one_rollback(data, Enum.at(fork, offset))
      end
    end

    test "sends all the points, up to 1,000, on each connection before the first event" do
      for count <- [1, 2, 88, 89, 999, 1_000] do
        points = given_points(count)
        newest = hd(points)
        data = started_with(points)

        # Lost before the first reply, and then after the skipped rollback.
        assert {:syncing, ^points, data} = connect(data, points)
        assert {:syncing, ^points, data} = data |> lose_connection() |> connect(points)
        data = data |> deliver([build_roll_backward_to(newest)]) |> lose_connection()

        # Lost before the reply to msgFindIntersect.
        {result, _log} =
          with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

        {:next_state, :disconnected, %ChainSync{} = data, _actions} = result
        assert [find_intersect] = sent_requests()
        assert find_intersect_points(find_intersect) == points

        # An older point is found, so the client gets the rollback at once. Lost
        # before the msgRollBackward of the node.
        if count > 1 do
          {slot, _hash} = oldest = List.last(points)
          assert {:syncing, ^points, data} = connect(data, [oldest])
          assert_received {:rollback_received, %{slot_number: ^slot}}
          assert data.event_passed?
          assert {:syncing, [^oldest], data} = data |> lose_connection() |> connect(points)
          deliver(data, [build_roll_backward_to(oldest), build_roll_forward_response(9_999, 4)])
          refute_received {:rollback_received, _}
          assert_received {:block_received, %{block_number: 9_999}}
        end

        flush_mailbox()
      end
    end

    test "sends a selection of more than 1,000 points on each connection before the first event" do
      for count <- [1_001, 5_000] do
        points = given_points(count)
        oldest = List.last(points)

        data = started_with(points)
        assert {:syncing, sent, data} = connect(data, points)
        assert length(sent) in 901..1_000
        assert Enum.take(sent, 900) == Enum.take(points, 900)
        assert List.last(sent) == oldest
        assert sent -- points == []

        assert {:syncing, ^sent, data} = data |> lose_connection() |> connect([oldest])
        assert_one_rollback(data, oldest)
      end
    end

    test "sends the points of intersect_points/1 after the first event" do
      points = given_points(1_000)
      newest = hd(points)

      first_events = [
        [build_roll_backward_to(newest), build_roll_forward_response(1_001, 4)],
        [build_roll_forward_response(1_001, 4)],
        [build_roll_backward_to(Enum.at(points, 5))],
        # The second rollback to the newest point is passed to the client.
        [build_roll_backward_to(newest), build_roll_backward_to(newest)]
      ]

      for messages <- first_events do
        data = started_with(points)
        assert {:syncing, ^points, data} = connect(data, points)
        data = deliver(data, messages)
        assert data.event_passed?

        expected =
          data.recent_points.points |> RecentPoints.new() |> RecentPoints.intersect_points()

        assert length(expected) < 88

        node_points = data.recent_points.points

        for _ <- 1..2, reduce: data do
          data ->
            assert {:syncing, ^expected, data} = data |> lose_connection() |> connect(node_points)
            data
        end
      end
    end

    # The points before the found one must not be lost, because the node's
    # chain can change again.
    test "keeps the given points that are older than the first rollback" do
      points = given_points(5_000)
      found = Enum.at(points, 4_990)

      data = started_with(points)
      assert {:syncing, _sent, data} = connect(data, points)
      data = data |> deliver([build_roll_backward_to(found)]) |> lose_connection()

      expected = Enum.drop(points, 4_990)
      assert {:syncing, ^expected, _data} = connect(data, points)
    end

    test "accepts the largest slot" do
      point = {0xFFFFFFFFFFFFFFFF, hash_of(0, 1)}
      assert started_with([point]).recent_points.points == [point]
    end

    test "accepts slot 0" do
      point = {0, hash_of(0, 1)}
      assert started_with([point]).recent_points.points == [point]
    end

    test "uses the same memory after the first event for each number of points" do
      [size, size] =
        for count <- [5_000, 20_000] do
          data = started_with(given_points(count))
          assert data.recent_points.size == count

          %ChainSync{} = data = deliver(data, [build_roll_forward_response(9_999, 4)])
          flush_mailbox()
          :erts_debug.flat_size(%ChainSync{data | state: nil, socket: nil})
        end
    end

    test "logs how many points were sent, the newest and the oldest, when it stops" do
      assert stop_log(started_with(given_points(1))) =~ stop_message(1, 1, 1)
      assert stop_log(started_with(given_points(1_000))) =~ stop_message(1_000, 1_000, 1)
      assert stop_log(started_with(given_points(5_000))) =~ stop_message(1_000, 5_000, 1)

      # After the first event, with a sync_from that is not {:points, points}.
      data = sync_and_disconnect(30)
      assert {:stop, _reason, log} = find_no_point_until_stop(data)
      assert log =~ "Number of points: 26, newest: #{inspect(block_point(30))}, "
      assert log =~ "oldest: #{inspect(block_point(0))}\n"
    end

    # Points of blocks 1..count, newest first. Each fork has its own hashes.
    defp given_points(count, fork \\ 0),
      do: for(n <- count..1//-1, do: {block_slot(n), hash_of(fork, n)})

    defp hash_of(fork, n), do: Base.encode16(<<fork::128, n::128>>, case: :lower)

    # The data of a process that is started with the given points, in any order.
    defp started_with(points) do
      {%ChainSync{} = data, _log} =
        with_log(fn ->
          {:ok, pid} =
            ChainSync.start_link(TestHandler,
              network: :preview,
              path: "/tmp/nonexistent.socket",
              port: 0,
              type: :socket,
              sync_from: {:points, Enum.shuffle(points)}
            )

          {:disconnected, %ChainSync{} = data} = :sys.get_state(pid)
          GenServer.stop(pid)
          data
        end)

      queued = queued_data()

      %ChainSync{
        data
        | client_module: queued.client_module,
          transport: queued.transport,
          socket: queued.socket,
          state: queued.state,
          in_flight: 1
      }
    end

    # Connects to a node that has the given points on its chain. Returns the
    # points that it received.
    defp connect(%ChainSync{transport: %Transport{} = transport} = data, node_points) do
      Process.put(:node_points, MapSet.new(node_points))
      transport = %{transport | client: IntersectNodeClient}
      data = %ChainSync{data | transport: transport, socket: make_ref()}
      result = ChainSync.catching_up(:internal, :find_intersection, data)
      assert {:next_state, :syncing, %ChainSync{} = data} = result
      assert [find_intersect, requests] = sent_requests()
      assert requests == :binary.copy(next_request(), data.max_in_flight)
      data = %ChainSync{data | transport: %{transport | client: QueuedRecvClient}}
      {:syncing, find_intersect_points(find_intersect), data}
    end

    # The client gets exactly one rollback, to the given point, and then blocks.
    defp assert_one_rollback(data, {slot, hash} = point) do
      deliver(data, [
        build_roll_backward_to(point),
        build_roll_forward_response(9_998, 4),
        build_roll_forward_response(9_999, 4)
      ])

      assert_received {:rollback_received, %{slot_number: ^slot, block_hash: ^hash}}
      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 9_998}}
      assert_received {:block_received, %{block_number: 9_999}}
      flush_mailbox()
    end

    # The log of a process that never found one of its points.
    defp stop_log(data) do
      assert {:stop, {:shutdown, :intersection_not_found}, log} =
               find_intersection_with_no_point(data)

      log
    end

    defp stop_message(count, newest, oldest) do
      "none of the points sent to the node is on its chain. Number of points: #{count}, " <>
        "newest: #{inspect({block_slot(newest), hash_of(0, newest)})}, " <>
        "oldest: #{inspect({block_slot(oldest), hash_of(0, oldest)})}\n"
    end
  end

  describe "syncing/3" do
    # The node answers msgRequestNext with msgAwaitReply whenever it has no
    # block ready, not only at the tip of the chain. The block that follows
    # answers the same request.
    test "keeps syncing when the node is not at the tip after a msgAwaitReply" do
      data = deliver(queued_data(), [build_await_reply_response()])
      assert sent_requests() == []
      assert data.in_flight == 1

      data =
        deliver(data, [
          build_roll_forward_response(1, 4),
          build_await_reply_response(),
          build_roll_forward_response(2, 4),
          build_roll_forward_response(3, 4)
        ])

      for block_number <- 1..3 do
        assert_received {:block_received, %{block_number: ^block_number}}
      end

      assert data.state.count == 3
      assert data.in_flight == 1
      assert sent_requests() == List.duplicate(next_request(), 3)
      assert_received {:setopts, [active: :once]}
    end

    test "waits for the rest of a message split across socket reads" do
      message = build_roll_forward_response(7, 4)
      <<first::binary-size(5), second::binary-size(20), third::binary>> = message

      data = deliver(queued_data(), [first, second])
      refute_received {:block_received, _}
      assert sent_requests() == []

      data = deliver(data, [third])
      assert_received {:block_received, %{block_number: 7}}
      assert data.state.count == 1
      assert sent_requests() == [next_request()]
    end

    test "reads blocks split across multiplexer segments and socket reads" do
      bytes = split_into_segments(build_roll_forward_response(1, 4), 10)
      # Reads end in the middle of segment headers and payloads.
      data = deliver(queued_data(), chunk_binary(bytes, 7))

      assert_received {:block_received, %{block_number: 1}}
      assert data.state.count == 1
    end

    test "handles a msgAwaitReply and the block that follows it in the same read" do
      data =
        deliver(queued_data(), [build_await_reply_response() <> build_roll_forward_response(5, 4)])

      assert_received {:block_received, %{block_number: 5}}
      assert data.state.count == 1
      assert sent_requests() == [next_request()]
    end

    test "passes rollbacks to the client and requests the next block" do
      block_bytes = :crypto.strong_rand_bytes(32)
      deliver(queued_data(), [build_roll_backward_response(100_000, block_bytes)])

      block_hash = Base.encode16(block_bytes, case: :lower)
      assert_received {:rollback_received, %{slot_number: 100_000, block_hash: ^block_hash}}
      assert sent_requests() == [next_request()]
      assert_received {:setopts, [active: :once]}
    end

    test "drops the points of the blocks that are rolled back" do
      data = first_connection()
      data = deliver(data, [build_roll_backward_to(block_point(0))])
      data = deliver(data, Enum.map(1..5, &build_roll_forward_response(&1, 4)))
      assert RecentPoints.newest(data.recent_points) == block_point(5)

      data = deliver(data, [build_roll_backward_to(block_point(3))])
      assert_received {:rollback_received, _}
      assert data.recent_points.points == Enum.map(3..0//-1, &block_point/1)
    end

    test "closes the connection when the client returns :close" do
      data = %ChainSync{queued_data(CloseAfterBlockHandler) | state: [test_pid: self()]}

      assert {:next_state, :disconnected, %ChainSync{socket: nil}} =
               ChainSync.syncing(:info, tcp(data, build_roll_forward_response(1, 4)), data)

      assert_received {:block_received, %{block_number: 1}}
      assert sent_requests() == []
    end

    test "stops when a message can't be decoded" do
      data = queued_data()
      unknown_message = wrap_in_multiplexer(CBOR.encode([99]), 5)

      log =
        capture_log(fn ->
          assert {:stop, {:invalid_message, :unknown_response}, %ChainSync{socket: nil}} =
                   ChainSync.syncing(:info, tcp(data, unknown_message), data)
        end)

      assert log =~ "Stopping chain sync"
    end

    test "stops when the node replies to a request that was not sent" do
      data = %ChainSync{queued_data() | in_flight: 0}

      capture_log(fn ->
        assert {:stop, {:unexpected_message, %RollForward{}}, %ChainSync{socket: nil}} =
                 ChainSync.syncing(:info, tcp(data, build_roll_forward_response(1, 4)), data)
      end)
    end

    @tag capture_log: true
    test "reconnects when the connection is closed" do
      data = queued_data()

      assert {:next_state, :disconnected, %ChainSync{socket: nil, in_flight: 0},
              [{:state_timeout, 5_000, :retry_connect}]} =
               ChainSync.syncing(:info, {:tcp_closed, data.socket}, data)
    end

    test "ignores messages from a previous socket" do
      data = queued_data()

      assert :keep_state_and_data =
               ChainSync.syncing(:info, {:tcp, make_ref(), <<1, 2, 3>>}, data)
    end

    test "replies to calls instead of crashing" do
      data = queued_data()
      from = {self(), make_ref()}

      for state <- [:connected, :catching_up, :syncing] do
        assert {:keep_state_and_data, [{:reply, ^from, {:error, :not_supported}}]} =
                 apply(ChainSync, state, [{:call, from}, :get_state, data])
      end
    end
  end

  describe "syncing/3 with pipelining" do
    test "keeps max_in_flight requests in flight" do
      data = first_connection(%ChainSync{queued_data() | max_in_flight: 3})

      assert [_find_intersect | requests] = sent_requests()
      assert requests == [IO.iodata_to_binary(List.duplicate(next_request(), 3))]
      assert data.in_flight == 3

      # A msgAwaitReply does not answer the request.
      data = deliver(data, [build_await_reply_response()])
      assert sent_requests() == []
      assert data.in_flight == 3

      data = deliver(data, [build_roll_backward_to(block_point(0))])
      assert sent_requests() == [next_request()]

      # A request is sent for each reply in the same read.
      data =
        deliver(data, [build_roll_forward_response(1, 4) <> build_roll_forward_response(2, 4)])

      assert sent_requests() == [next_request(), next_request()]
      assert data.in_flight == 3
      assert data.state.count == 2
    end
  end

  # Sends :max_sends messages (given in the process dictionary), then fails.
  defmodule FailingSendClient do
    defdelegate recv(socket, length, timeout), to: QueuedRecvClient
    defdelegate close(socket), to: RecordingCloseClient

    def send(socket, data) do
      case Process.get(:max_sends) do
        0 ->
          Kernel.send(self(), :send_failed)
          {:error, :closed}

        max_sends ->
          Process.put(:max_sends, max_sends - 1)
          QueuedRecvClient.send(socket, data)
      end
    end
  end

  defmodule FailingSetoptsModule do
    def setopts(_socket, _opts), do: {:error, :einval}
  end

  # Syncing, with the given number of requests in flight.
  defp pipelined_data(max_in_flight, client_module \\ CountingHandler) do
    %ChainSync{
      queued_data(client_module)
      | in_flight: max_in_flight,
        max_in_flight: max_in_flight
    }
  end

  defp with_client(%ChainSync{transport: %Transport{} = transport} = data, client),
    do: %ChainSync{data | transport: %Transport{transport | client: client}}

  # What the last event did, in order: the blocks and rollbacks passed to the
  # client, the requests sent, and what wakes the process up next. This is
  # either the socket (:armed) or the message that it sent to itself
  # (:next_message). An event that does neither stops the sync, and an event
  # that does both can make the process handle two messages in a row.
  defp effects do
    receive do
      {:block_received, block} -> [{:block, block.block_number} | effects()]
      {:rollback_received, %{slot_number: slot}} -> [{:rollback, slot} | effects()]
      {:sent, data} -> Enum.map(payloads(data), &request/1) ++ effects()
      {:setopts, [active: :once]} -> [:armed | effects()]
      {:next_message, _socket} -> [:next_message | effects()]
      {:closed, _socket} -> [:closed | effects()]
      :send_failed -> [:send_failed | effects()]
    after
      0 -> []
    end
  end

  defp request(payload) do
    assert payload == next_request()
    :request
  end

  # Delivers a read, and asserts that the state stays syncing.
  defp read(data, bytes), do: :info |> ChainSync.syncing(tcp(data, bytes), data) |> syncing()

  # Delivers the message that the process sends to itself.
  defp next_message(data),
    do: :info |> ChainSync.syncing({:next_message, data.socket}, data) |> syncing()

  describe "syncing/3 with several messages in one read" do
    test "handles one message for each event, in order, and arms the socket after the last one" do
      data = read(pipelined_data(3), Enum.map_join(1..3, &build_roll_forward_response(&1, 4)))
      assert effects() == [{:block, 1}, :request, :next_message]
      assert data.in_flight == 3
      assert RecentPoints.newest(data.recent_points) == block_point(1)

      data = next_message(data)
      assert effects() == [{:block, 2}, :request, :next_message]
      assert data.in_flight == 3
      assert RecentPoints.newest(data.recent_points) == block_point(2)

      data = next_message(data)
      assert effects() == [{:block, 3}, :request, :armed]
      assert data.in_flight == 3
      assert data.state.count == 3
    end

    test "sends itself a message that has the socket" do
      data = read(pipelined_data(2), Enum.map_join(1..2, &build_roll_forward_response(&1, 4)))

      assert {:messages, messages} = Process.info(self(), :messages)

      assert Enum.filter(messages, &match?({:next_message, _}, &1)) == [
               {:next_message, data.socket}
             ]
    end

    test "handles a rollback between blocks in its own event" do
      bytes =
        build_roll_forward_response(1, 4) <>
          build_roll_backward_to(block_point(0)) <> build_roll_forward_response(2, 4)

      data = read(pipelined_data(3), bytes)
      assert effects() == [{:block, 1}, :request, :next_message]

      data = next_message(data)
      assert effects() == [{:rollback, block_slot(0)}, :request, :next_message]

      data = next_message(data)
      assert effects() == [{:block, 2}, :request, :armed]
      assert data.recent_points.points == [block_point(2), block_point(0)]
    end

    # A msgAwaitReply does not answer its request.
    test "handles a msgAwaitReply between blocks in its own event" do
      bytes =
        build_roll_forward_response(1, 4) <>
          build_await_reply_response() <> build_roll_forward_response(2, 4)

      data = read(pipelined_data(2), bytes)
      assert effects() == [{:block, 1}, :request, :next_message]

      data = next_message(data)
      assert effects() == [:next_message]
      assert data.in_flight == 2

      data = next_message(data)
      assert effects() == [{:block, 2}, :request, :armed]
      assert data.in_flight == 2
    end

    test "arms the socket when a part of a message follows the complete ones" do
      <<_header::binary-size(8), first::binary-size(22), rest::binary>> =
        build_roll_forward_response(3, 4)

      bytes =
        build_roll_forward_response(1, 4) <>
          build_roll_forward_response(2, 4) <> wrap_in_multiplexer(first, 5)

      data = read(pipelined_data(3), bytes)
      assert effects() == [{:block, 1}, :request, :next_message]

      data = next_message(data)
      assert effects() == [{:block, 2}, :request, :next_message]

      data = next_message(data)
      assert effects() == [:armed]
      assert data.in_flight == 3

      data = read(data, wrap_in_multiplexer(rest, 5))
      assert effects() == [{:block, 3}, :request, :armed]
      assert data.state.count == 3
    end

    test "arms the socket when a part of a multiplexer segment follows the complete messages" do
      <<first::binary-size(5), rest::binary>> = build_roll_forward_response(2, 4)

      data = read(pipelined_data(2), build_roll_forward_response(1, 4) <> first)
      assert effects() == [{:block, 1}, :request, :armed]

      data = read(data, rest)
      assert effects() == [{:block, 2}, :request, :armed]
      assert data.state.count == 2
    end

    # Each event must wake the process up exactly one time, for all the ways
    # to divide the bytes into segments and reads.
    test "handles all the messages, and has one wake-up for each event" do
      stream =
        Enum.map(1..6, &build_roll_forward_response(&1, 4))
        |> List.insert_at(4, build_await_reply_response())
        |> List.insert_at(2, build_await_reply_response())
        |> Enum.join()

      segmented =
        for <<_::48, size::16, payload::binary-size(size) <- stream>>, into: <<>> do
          split_into_segments(wrap_in_multiplexer(payload, 5), 25)
        end

      for bytes <- [stream, segmented], chunk_size <- Enum.to_list(1..160) ++ [400, 10_000] do
        {data, effects} =
          for chunk <- chunk_binary(bytes, chunk_size), reduce: {pipelined_data(6), []} do
            {data, acc} ->
              data |> read(chunk) |> handle_until_armed(acc)
          end

        assert effects |> Enum.filter(&match?({:block, _}, &1)) |> Enum.map(&elem(&1, 1)) ==
                 Enum.to_list(1..6)

        assert Enum.count(effects, &(&1 == :request)) == 6
        assert data.in_flight == 6
        assert data.state.count == 6
      end
    end

    defp handle_until_armed(data, acc) do
      effects = effects()
      assert Enum.count(effects, &match?({:block, _}, &1)) <= 1

      case Enum.filter(effects, &(&1 in [:armed, :next_message])) do
        [:armed] -> {data, acc ++ effects}
        [:next_message] -> handle_until_armed(next_message(data), acc ++ effects)
        wake_ups -> flunk("expected one wake-up, got: #{inspect(wake_ups)}")
      end
    end

    test "does not handle the rest of the read when the client closes the connection" do
      data = with_client(pipelined_data(2, CloseAfterBlockHandler), RecordingCloseClient)
      data = %ChainSync{data | state: [test_pid: self()]}
      bytes = Enum.map_join(1..2, &build_roll_forward_response(&1, 4))

      assert {:next_state, :disconnected, %ChainSync{socket: nil} = data} =
               ChainSync.syncing(:info, tcp(data, bytes), data)

      assert effects() == [{:block, 1}, :closed]
      assert data.buffer == MessageBuffer.new(1_048_576)
      assert RecentPoints.newest(data.recent_points) == block_point(1)
    end

    test "does not handle the rest of the read when the client stops at a rollback" do
      data = with_client(pipelined_data(3, StopAtRollbackHandler), RecordingCloseClient)
      data = %ChainSync{data | recent_points: RecentPoints.new([block_point(0)])}

      bytes =
        build_roll_forward_response(1, 4) <>
          build_roll_backward_to(block_point(0)) <> build_roll_forward_response(2, 4)

      data = read(data, bytes)
      assert effects() == [{:block, 1}, :next_message]

      assert {:next_state, :disconnected, %ChainSync{socket: nil} = data} =
               ChainSync.syncing(:info, {:next_message, data.socket}, data)

      assert effects() == [{:rollback, block_slot(0)}, :closed]
      assert data.buffer == MessageBuffer.new(1_048_576)
      assert RecentPoints.newest(data.recent_points) == block_point(0)
    end

    # The node can close the connection after it sent the replies. If the rest
    # of the read were dropped, a node that closes each connection after the
    # first rollback and some blocks would stop the sync at the same block.
    test "handles the rest of the read, then reconnects, when the next request can't be sent" do
      data = with_client(pipelined_data(3), FailingSendClient)
      Process.put(:max_sends, 1)

      log =
        capture_log(fn ->
          data = read(data, Enum.map_join(1..3, &build_roll_forward_response(&1, 4)))
          assert effects() == [{:block, 1}, :request, :next_message]

          data = next_message(data)
          assert effects() == [{:block, 2}, :send_failed, :next_message]

          assert {:next_state, :disconnected, data, [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.syncing(:info, {:next_message, data.socket}, data)

          # It does not try to send again.
          assert effects() == [{:block, 3}, :closed]
          assert %ChainSync{socket: nil, in_flight: 0, send_error: nil} = data
          assert RecentPoints.newest(data.recent_points) == block_point(3)
        end)

      assert log =~ "Chain sync failed: :closed"
    end

    test "reconnects when the next request can't be sent and a part of a message is left" do
      data = with_client(pipelined_data(2), FailingSendClient)
      Process.put(:max_sends, 0)

      <<_header::binary-size(8), part::binary-size(22), _::binary>> =
        build_roll_forward_response(2, 4)

      log =
        capture_log(fn ->
          data = read(data, build_roll_forward_response(1, 4) <> wrap_in_multiplexer(part, 5))
          assert effects() == [{:block, 1}, :send_failed, :next_message]

          assert {:next_state, :disconnected, %ChainSync{socket: nil} = data,
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.syncing(:info, {:next_message, data.socket}, data)

          assert effects() == [:closed]
          assert data.buffer == MessageBuffer.new(1_048_576)
          assert RecentPoints.newest(data.recent_points) == block_point(1)
        end)

      assert log =~ "Chain sync failed: :closed"
    end

    test "reconnects at once when the next request can't be sent and the buffer is empty" do
      data = with_client(pipelined_data(2), FailingSendClient)
      Process.put(:max_sends, 0)

      log =
        capture_log(fn ->
          assert {:next_state, :disconnected, %ChainSync{socket: nil, send_error: nil},
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.syncing(:info, tcp(data, build_roll_forward_response(1, 4)), data)

          assert effects() == [{:block, 1}, :send_failed, :closed]
        end)

      assert log =~ "Chain sync failed: :closed"
    end

    test "reconnects when the first requests can't be sent" do
      target = block_point(0)
      data = with_client(queued_data(), FailingSendClient)
      # Only msgFindIntersect is sent.
      Process.put(:max_sends, 1)
      Process.put(:queued_recv, build_intersect_found_at(target))
      data = %ChainSync{data | sync_from: target, in_flight: 0}

      capture_log(fn ->
        assert {:next_state, :disconnected, %ChainSync{socket: nil, send_error: nil} = data,
                [{:state_timeout, 5_000, :retry_connect}]} =
                 ChainSync.catching_up(:internal, :find_intersection, data)

        assert RecentPoints.newest(data.recent_points) == target
      end)
    end

    test "reconnects when the socket can't be armed after the last message" do
      %ChainSync{transport: %Transport{} = transport} =
        data = with_client(pipelined_data(2), RecordingCloseClient)

      transport = %Transport{transport | setopts_module: FailingSetoptsModule}
      data = %ChainSync{data | transport: transport}

      log =
        capture_log(fn ->
          data = read(data, Enum.map_join(1..2, &build_roll_forward_response(&1, 4)))
          assert effects() == [{:block, 1}, :next_message]

          assert {:next_state, :disconnected, %ChainSync{socket: nil} = data,
                  [{:state_timeout, 5_000, :retry_connect}]} =
                   ChainSync.syncing(:info, {:next_message, data.socket}, data)

          assert effects() == [{:block, 2}, :closed]
          assert RecentPoints.newest(data.recent_points) == block_point(2)
        end)

      assert log =~ "Could not set the socket to active mode: :einval"
    end

    test "stops at an invalid or unexpected message, after the messages before it" do
      invalid = wrap_in_multiplexer(CBOR.encode([99]), 5)
      unexpected = build_intersect_found_at(block_point(0))

      for {message, error} <- [{invalid, :invalid_message}, {unexpected, :unexpected_message}] do
        capture_log(fn ->
          data = read(pipelined_data(3), build_roll_forward_response(1, 4) <> message)
          assert effects() == [{:block, 1}, :request, :next_message]

          assert {:stop, {^error, _}, %ChainSync{socket: nil}} =
                   ChainSync.syncing(:info, {:next_message, data.socket}, data)

          assert effects() == []
        end)
      end
    end

    @tag capture_log: true
    test "drops the rest of the read when the connection is closed" do
      data = read(pipelined_data(2), Enum.map_join(1..2, &build_roll_forward_response(&1, 4)))
      assert effects() == [{:block, 1}, :request, :next_message]
      stale = {:next_message, data.socket}

      assert {:next_state, :disconnected, %ChainSync{socket: nil} = data,
              [{:state_timeout, 5_000, :retry_connect}]} =
               ChainSync.syncing(:info, {:tcp_closed, data.socket}, data)

      assert data.buffer == MessageBuffer.new(1_048_576)
      assert RecentPoints.newest(data.recent_points) == block_point(1)
      assert :keep_state_and_data = ChainSync.disconnected(:info, stale, data)
      assert effects() == []
    end

    test "ignores a message to itself from a previous connection in each state" do
      data = pipelined_data(2)

      # The buffer holds a message that the stale message must not handle.
      buffer = MessageBuffer.append(MessageBuffer.new(), build_roll_forward_response(1, 4))
      stale = {:next_message, make_ref()}

      for state <- [:disconnected, :connected, :catching_up, :syncing] do
        socket = if state == :disconnected, do: nil, else: data.socket
        data = %ChainSync{data | buffer: buffer, socket: socket}

        assert apply(ChainSync, state, [:info, stale, data]) == :keep_state_and_data
        assert effects() == []
      end
    end
  end

  # Keeps the events that it gets in its state, newest first. Closes the
  # connection at the block :close_at.
  defmodule HistoryHandler do
    use Xander.ChainSync

    @impl Xander.ChainSync
    def handle_block(%{block_number: block_number}, state) do
      state = %{state | history: [{:block, block_number} | state.history]}
      if block_number == state.close_at, do: {:close, state}, else: {:ok, :next_block, state}
    end

    @impl Xander.ChainSync
    def handle_rollback(%{slot_number: slot}, state),
      do: {:ok, :next_block, %{state | history: [{:rollback, slot} | state.history]}}
  end

  describe "what the client returns" do
    defp history_data(close_at \\ nil),
      do: %ChainSync{queued_data(HistoryHandler) | state: %{history: [], close_at: close_at}}

    defp history(data), do: Enum.reverse(data.state.history)

    test "keeps the client state that handle_rollback/2 returns" do
      data =
        deliver(history_data(), [
          build_roll_forward_response(1, 4),
          build_roll_backward_to(block_point(0)),
          build_roll_forward_response(1, 5)
        ])

      assert history(data) == [block: 1, rollback: block_slot(0), block: 1]
    end

    test "keeps the client state that handle_rollback/2 returns for the first rollback" do
      data = first_connection(history_data())
      blocks = Enum.map(1..3, &build_roll_forward_response(&1, 4))
      data = data |> deliver([build_roll_backward_to(block_point(0)) | blocks])

      # Blocks 2 and 3 are rolled back while the process is not connected.
      data = lose_connection(data)
      assert {:syncing, _points, data} = connect(data, [block_point(1), block_point(0)])

      data =
        deliver(data, [build_roll_backward_to(block_point(1)), build_roll_forward_response(2, 5)])

      events = [block: 1, block: 2, block: 3, rollback: block_slot(1), block: 2]
      assert history(data) == events
    end

    # Only the first reply after the intersection can be a rollback that the
    # client does not get.
    test "passes a rollback to the last block to the client when the first reply was a block" do
      data =
        deliver(first_connection(history_data()), [
          build_roll_forward_response(1, 4),
          build_roll_backward_to(block_point(1))
        ])

      assert history(data) == [block: 1, rollback: block_slot(1)]
    end

    test "closes the socket, keeps the state and does not retry on {:close, state}" do
      data = history_data(2) |> with_client(RecordingCloseClient)
      %ChainSync{socket: socket} = data = deliver(data, [build_roll_forward_response(1, 4)])
      refute_received {:closed, _}

      # No action, so no retry.
      assert {:next_state, :disconnected, %ChainSync{socket: nil} = data} =
               ChainSync.syncing(:info, tcp(data, build_roll_forward_response(2, 4)), data)

      assert_received {:closed, ^socket}
      assert history(data) == [block: 1, block: 2]

      # A block that arrived before the socket was closed.
      late_block = {:tcp, socket, build_roll_forward_response(3, 4)}
      assert ChainSync.disconnected(:info, late_block, data) == :keep_state_and_data
    end

    test "closes the socket and does not retry on {:ok, :stop} from handle_rollback/2" do
      data = queued_data(StopAtRollbackHandler) |> with_client(RecordingCloseClient)
      %ChainSync{socket: socket} = data = deliver(data, [build_roll_forward_response(1, 4)])

      assert {:next_state, :disconnected, %ChainSync{socket: nil} = data} =
               ChainSync.syncing(:info, tcp(data, build_roll_backward_to(block_point(0))), data)

      assert effects() == [{:block, 1}, :armed, {:rollback, block_slot(0)}, :closed]

      # A block that arrived before the socket was closed.
      late_block = {:tcp, socket, build_roll_forward_response(1, 5)}
      assert ChainSync.disconnected(:info, late_block, data) == :keep_state_and_data
      assert effects() == []
    end

    test "closes the socket and does not retry on {:ok, :stop} for the first rollback" do
      data = queued_data(StopAtRollbackHandler) |> first_connection()
      blocks = Enum.map(1..3, &build_roll_forward_response(&1, 4))
      data = data |> deliver([build_roll_backward_to(block_point(0)) | blocks])

      data = data |> lose_connection() |> with_client(RecordingIntersectClient)
      %ChainSync{socket: socket} = data
      Process.put(:node_points, [block_point(1), block_point(0)])

      # No action, so no retry.
      assert {:next_state, :disconnected, %ChainSync{socket: nil} = data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      assert [find_intersect] = sent_requests()
      assert hd(find_intersect_points(find_intersect)) == block_point(3)
      assert effects() == [{:rollback, block_slot(1)}, :closed]
      assert RecentPoints.newest(data.recent_points) == block_point(1)

      # A block that arrived before the socket was closed.
      late_block = {:tcp, socket, build_roll_forward_response(2, 5)}
      assert ChainSync.disconnected(:info, late_block, data) == :keep_state_and_data
    end
  end

  # The msgAwaitReply does not answer the request, so the rollback that follows
  # it is still the first reply after the intersection.
  describe "a msgAwaitReply before the first rollback" do
    test "does not pass the first rollback to the client when it is to the last block" do
      data = sync_and_disconnect(3)
      assert {:syncing, _points, data} = connect(data, [block_point(3)])

      data =
        deliver(data, [
          build_await_reply_response(),
          build_roll_backward_to(block_point(3)),
          build_roll_forward_response(4, 4)
        ])

      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 4}}
      assert data.state.count == 4
    end

    test "does not pass the first rollback to the client when it is to the start point" do
      deliver(first_connection(), [
        build_await_reply_response() <> build_roll_backward_to(block_point(0)),
        build_roll_forward_response(1, 4)
      ])

      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 1}}
    end

    # The client got no event, so the process connects again to find the start
    # point, and does not stop.
    test "does not count as the first event" do
      data = first_connection() |> deliver([build_await_reply_response()]) |> lose_connection()
      assert {:retry, _data, log} = find_intersection_with_no_point(data)
      assert log =~ "Could not find the start point of chain sync"
    end

    test "passes the first rollback to the client when it is to an older point" do
      data = sync_and_disconnect(3)
      assert {:syncing, _points, data} = connect(data, [block_point(2)])
      data = deliver(data, [build_await_reply_response()])
      assert_one_rollback(data, block_point(2))
    end
  end

  # Not all nodes send a msgRollBackward to the intersection after
  # msgIntersectFound.
  describe "an intersection that is older than the last block" do
    test "is passed to the client without a msgRollBackward" do
      data = sync_and_disconnect(3)
      assert {:syncing, _points, data} = connect(data, [block_point(1)])
      {slot, hash} = block_point(1)
      assert_received {:rollback_received, %{slot_number: ^slot, block_hash: ^hash}}

      data = deliver(data, [build_roll_forward_response(2, 5)])
      assert_received {:block_received, %{block_number: 2}}
      refute_received {:rollback_received, _}
      assert data.recent_points.points == [block_point(2, 5), block_point(1), block_point(0)]
    end

    test "is passed to the client one time when a msgRollBackward follows" do
      data = sync_and_disconnect(3)
      assert {:syncing, _points, data} = connect(data, [block_point(1)])
      assert_one_rollback(data, block_point(1))
    end

    test "is not the last rollback when the node's chain changes after it" do
      data = sync_and_disconnect(3)
      assert {:syncing, _points, data} = connect(data, [block_point(1)])
      deliver(data, [build_roll_backward_to(block_point(0))])

      slots = [block_slot(1), block_slot(0)]
      for slot <- slots, do: assert_received({:rollback_received, %{slot_number: ^slot}})
    end

    test "is not used when the point was not sent to the node" do
      data = sync_and_disconnect(3)
      Process.put(:queued_recv, build_intersect_found_at(block_point(77)))

      log =
        capture_log(fn ->
          assert {:next_state, :disconnected, %ChainSync{} = disconnected, _retry} =
                   ChainSync.catching_up(:internal, :find_intersection, data)

          assert disconnected.recent_points == data.recent_points
        end)

      assert log =~ "unexpected_point"
      refute_received {:rollback_received, _}
    end
  end

  describe "a node that has none of the points for a short time" do
    test "does not stop the process, and the count starts again when a point is found" do
      data = sync_and_disconnect(3)

      for _ <- 1..2, reduce: data do
        data ->
          data =
            Enum.reduce(1..59, data, fn _, data ->
              assert {:retry, data, _log} = find_intersection_with_no_point(data)
              data
            end)

          data = resume(data)
          assert data.not_found_replies == 0
          lose_connection(data)
      end

      refute_received {:rollback_received, _}
    end

    test "does not count a connection that gives no reply" do
      data = sync_and_disconnect(3)
      assert {:retry, data, _log} = find_intersection_with_no_point(data)
      Process.put(:queued_recv, <<>>)

      {result, _log} =
        with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

      assert {:next_state, :disconnected, %ChainSync{not_found_replies: 1}, _retry} = result
    end
  end

  describe "the timeout for the rest of a message" do
    defp partial_message(size), do: binary_part(build_roll_forward_response(1, 4), 0, size)

    test "is set for a part of a segment, and for a complete segment with a part of a message" do
      part_of_message = wrap_in_multiplexer(<<0x82, 0x03>>, 5)

      for bytes <- [partial_message(3), partial_message(20), part_of_message] do
        assert read(queued_data(), bytes).partial_message_ref
      end
    end

    test "is not set when the buffer is empty" do
      data = read(queued_data(), build_await_reply_response())
      assert data.partial_message_ref == nil
      assert first_connection().partial_message_ref == nil
    end

    test "starts again when more bytes arrive" do
      <<first::binary-size(3), second::binary-size(3), _::binary>> = partial_message(20)
      data = read(queued_data(), first)
      later = read(data, second)
      assert later.partial_message_ref != data.partial_message_ref

      assert ChainSync.syncing({:timeout, :partial_message}, data.partial_message_ref, later) ==
               :keep_state_and_data
    end

    test "has no effect after the message is complete" do
      <<first::binary-size(20), rest::binary>> = build_roll_forward_response(1, 4)
      %ChainSync{partial_message_ref: ref} = data = read(queued_data(), first)

      # One complete message, and several ones.
      for rest <- [rest, rest <> build_roll_forward_response(2, 4)] do
        data = read(data, rest)
        assert data.partial_message_ref == nil
        assert ChainSync.syncing({:timeout, :partial_message}, ref, data) == :keep_state_and_data
      end
    end

    test "connects again, with the recent points" do
      data = first_connection() |> with_client(RecordingCloseClient)
      %ChainSync{partial_message_ref: ref, socket: socket} = data = read(data, partial_message(9))

      {result, log} =
        with_log(fn -> ChainSync.syncing({:timeout, :partial_message}, ref, data) end)

      assert {:next_state, :disconnected, %ChainSync{partial_message_ref: nil} = disconnected,
              [{:state_timeout, 5_000, :retry_connect}]} = result

      assert disconnected.buffer == MessageBuffer.new(1_048_576)
      assert disconnected.recent_points == data.recent_points
      assert log =~ "did not send the rest of a message"
      assert_received {:closed, ^socket}
    end
  end

  describe "a malformed message" do
    defp malformed_payloads do
      tip = [[1, %CBOR.Tag{tag: :bytes, value: <<1::256>>}], 1]
      block = fn bytes -> %CBOR.Tag{tag: 24, value: %CBOR.Tag{tag: :bytes, value: bytes}} end

      [
        CBOR.encode([2, 1, tip]),
        CBOR.encode([2, %CBOR.Tag{tag: 24, value: 1}, tip]),
        CBOR.encode([2, block.(<<0xFF>>), tip]),
        CBOR.encode([2, block.(<<0x82, 0x07>>), tip]),
        CBOR.encode([3, 1, tip]),
        CBOR.encode([3, [1, 2], tip]),
        CBOR.encode([3, [], 1]),
        CBOR.encode([3, [], [[1], 1]]),
        CBOR.encode([5, [1], tip]),
        CBOR.encode([6, 1]),
        CBOR.encode([3, [-1, %CBOR.Tag{tag: :bytes, value: <<1::256>>}], tip]),
        CBOR.encode([3, [1, %CBOR.Tag{tag: :bytes, value: <<1::248>>}], tip]),
        <<0x81, 0xD8, 32, 0x61, 0xFF>>,
        CBOR.encode([99]),
        <<0x1C>>,
        <<0x82, 0x03, 0x1E>>,
        <<0xFF>>
      ]
    end

    test "stops the process while syncing" do
      for payload <- malformed_payloads() do
        {result, log} =
          with_log(fn ->
            data = queued_data()
            ChainSync.syncing(:info, tcp(data, wrap_in_multiplexer(payload, 5)), data)
          end)

        assert {:stop, {:invalid_message, _reason}, %ChainSync{socket: nil}} = result
        assert log =~ "Stopping chain sync"
      end
    end

    test "connects again, and keeps the recent points, as reply to msgFindIntersect" do
      data = sync_and_disconnect(3)

      for payload <- malformed_payloads() do
        Process.put(:queued_recv, wrap_in_multiplexer(payload, 5))

        {result, log} =
          with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

        assert {:next_state, :disconnected, %ChainSync{} = disconnected,
                [{:state_timeout, 5_000, :retry_connect}]} = result

        assert disconnected.recent_points == data.recent_points
        assert log =~ "Find intersection failed: {:invalid_message, "
      end
    end
  end

  # The tip is [[], 0].
  describe "a node that has no blocks" do
    defp origin_reply(type), do: wrap_in_multiplexer(CBOR.encode([type, [], [[], 0]]), 5)
    defp origin_not_found, do: wrap_in_multiplexer(CBOR.encode([6, [[], 0]]), 5)

    test "syncs from the origin when the target is the tip, and then gets the first block" do
      Process.put(:queued_recv, origin_not_found() <> origin_reply(5))
      Process.put(:recv_chunk_size, byte_size(origin_not_found()))
      data = %ChainSync{queued_data() | sync_from: nil, in_flight: 0}

      data = :internal |> ChainSync.catching_up(:find_intersection, data) |> syncing()
      assert [_read_tip, find_intersect, _request] = sent_requests()
      assert find_intersect_points(find_intersect) == [:origin]

      deliver(data, [origin_reply(3), build_roll_forward_response(0, 4)])
      refute_received {:rollback_received, _}
      assert_received {:block_received, %{block_number: 0}}
    end

    test "gives a rollback to the origin when it is reset while syncing" do
      data = queued_data() |> deliver([build_roll_forward_response(1, 4), origin_reply(3)])
      assert_received {:rollback_received, %{slot_number: nil, block_hash: nil}}
      assert data.recent_points.points == [:origin]
    end
  end

  # Delivers an event that ends the connection, after the client got the blocks
  # 1 to last. Asserts that the process closes the socket and connects again,
  # and that it then resumes after the last block with the state of the client.
  # Returns the log.
  defp assert_resumes(%ChainSync{socket: socket} = data, event, last) do
    {result, log} = with_log(fn -> ChainSync.syncing(:info, event, data) end)
    assert_resumes_after(result, socket, last)
    log
  end

  defp assert_resumes_after(result, socket, last) do
    assert {:next_state, :disconnected, %ChainSync{socket: nil} = data,
            [{:state_timeout, 5_000, :retry_connect}]} = result

    assert_received {:closed, ^socket}
    flush_mailbox()

    points = Enum.map(last..0//-1, &block_point/1)
    data = %ChainSync{data | transport: queued_data().transport}
    assert {:syncing, ^points, data} = connect(data, points)
    assert_received {:setopts, [active: :once]}

    next = last + 1

    data =
      deliver(data, [
        build_roll_backward_to(block_point(last)),
        build_roll_forward_response(next, 4)
      ])

    refute_received {:rollback_received, _}
    assert_received {:block_received, %{block_number: ^next}}
    refute_received {:block_received, _}
    assert sent_requests() == [next_request(), next_request()]
    assert data.state.count == next
    flush_mailbox()
  end

  # Syncs the blocks 1 to last with a client that records the close.
  defp synced_data(last, client \\ RecordingCloseClient) do
    blocks = Enum.map(1..last//1, &build_roll_forward_response(&1, 4))
    data = deliver(first_connection(), [build_roll_backward_to(block_point(0)) | blocks])
    flush_mailbox()
    with_client(data, client)
  end

  defp with_failing_setopts(%ChainSync{transport: %Transport{} = transport} = data),
    do: %ChainSync{data | transport: %Transport{transport | setopts_module: FailingSetoptsModule}}

  describe "syncing/3 when the connection is lost" do
    test "resumes from the last block after the node closes the connection" do
      for closed <- [:tcp_closed, :ssl_closed] do
        data = synced_data(2)
        assert_resumes(data, {closed, data.socket}, 2)
      end
    end

    test "resumes from the last block after a socket error" do
      for error <- [:tcp_error, :ssl_error] do
        data = synced_data(2)
        log = assert_resumes(data, {error, data.socket, :etimedout}, 2)
        assert log =~ "Socket error: :etimedout"
      end
    end

    test "ignores the end of a previous connection" do
      data = synced_data(2)
      old_socket = make_ref()

      for event <- [
            {:tcp_closed, old_socket},
            {:ssl_closed, old_socket},
            {:tcp_error, old_socket, :etimedout},
            {:ssl_error, old_socket, :etimedout}
          ] do
        assert ChainSync.syncing(:info, event, data) == :keep_state_and_data
      end

      refute_received {:closed, _}
    end

    test "resumes from the last block of the read after the next request can't be sent" do
      # Two requests are in flight, and the read has the replies to both of them.
      data = synced_data(2, FailingSendClient)
      data = %ChainSync{data | in_flight: 2, max_in_flight: 2}
      Process.put(:max_sends, 0)

      data = read(data, Enum.map_join(3..4, &build_roll_forward_response(&1, 4)))
      assert effects() == [{:block, 3}, :send_failed, :next_message]

      log = assert_resumes(data, {:next_message, data.socket}, 4)
      assert log =~ "Chain sync failed: :closed"
    end

    test "stops at a reply to a request that could not be sent" do
      # The read has the replies to the two requests, and one more block.
      data = synced_data(2, FailingSendClient)
      data = %ChainSync{data | in_flight: 2, max_in_flight: 2}
      Process.put(:max_sends, 0)

      data = data |> read(Enum.map_join(3..5, &build_roll_forward_response(&1, 4)))
      data = next_message(data)
      assert effects() == [{:block, 3}, :send_failed, :next_message, {:block, 4}, :next_message]

      {result, _log} =
        with_log(fn -> ChainSync.syncing(:info, {:next_message, data.socket}, data) end)

      assert {:stop, {:unexpected_message, %RollForward{}}, %ChainSync{socket: nil}} = result
      assert effects() == [:closed]
    end

    test "closes the socket when it stops at a message that can't be decoded" do
      %ChainSync{socket: socket} = data = synced_data(2)
      bytes = wrap_in_multiplexer(CBOR.encode([99]), 5)
      {result, log} = with_log(fn -> ChainSync.syncing(:info, tcp(data, bytes), data) end)

      assert {:stop, {:invalid_message, :unknown_response}, %ChainSync{socket: nil}} = result
      assert_received {:closed, ^socket}
      assert log =~ "Stopping chain sync"
    end

    test "resumes from the start point after the first request can't be sent" do
      %ChainSync{socket: socket} = data = with_client(queued_data(), FailingSendClient)
      data = %ChainSync{data | sync_from: block_point(0), in_flight: 0}
      Process.put(:queued_recv, build_intersect_found_at(block_point(0)))
      # Only msgFindIntersect is sent.
      Process.put(:max_sends, 1)

      {result, log} =
        with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

      assert log =~ "Chain sync failed: :closed"
      assert_resumes_after(result, socket, 0)
    end

    test "resumes from the last block after the socket can't be set to active mode" do
      data = synced_data(2) |> with_failing_setopts()
      log = assert_resumes(data, tcp(data, build_roll_forward_response(3, 4)), 3)
      assert log =~ "Could not set the socket to active mode: :einval"
    end

    test "resumes from the start point after the socket can't be set to active mode" do
      data = queued_data() |> with_client(FailingSendClient) |> with_failing_setopts()
      data = %ChainSync{data | sync_from: block_point(0), in_flight: 0}
      Process.put(:queued_recv, build_intersect_found_at(block_point(0)))
      Process.put(:max_sends, 2)

      {result, log} =
        with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)

      assert log =~ "Could not set the socket to active mode: :einval"
      assert_resumes_after(result, data.socket, 0)
    end
  end

  describe "syncing/3 over SSL" do
    test "passes the blocks to the client and requests the next ones" do
      <<part::binary-size(30), rest::binary>> = build_roll_forward_response(2, 4)

      data =
        for bytes <- [build_roll_forward_response(1, 4) <> part, rest], reduce: queued_data() do
          data ->
            event = {:ssl, data.socket, bytes}
            :info |> ChainSync.syncing(event, data) |> syncing() |> handle_rest_of_read()
        end

      assert effects() == [{:block, 1}, :request, :armed, {:block, 2}, :request, :armed]
      assert data.state.count == 2
    end

    test "ignores the data of a previous connection" do
      data = queued_data()
      event = {:ssl, make_ref(), build_roll_forward_response(1, 4)}
      assert ChainSync.syncing(:info, event, data) == :keep_state_and_data
      assert effects() == []
    end
  end

  # On the next connection, the node sends the message again from its start. If
  # the process kept the old bytes, it could not decode the new ones.
  describe "a connection that is lost in the middle of a message" do
    # The parts of a message that the last read can end with: each part of its
    # segment, and each complete segment that has only a part of the message.
    defp message_parts(message) do
      <<_header::binary-size(8), payload::binary>> = message

      for(size <- 1..(byte_size(message) - 1), do: binary_part(message, 0, size)) ++
        for size <- 1..(byte_size(payload) - 1),
            do: wrap_in_multiplexer(binary_part(payload, 0, size), 5)
    end

    # The client gets the blocks 2 and 3 one time each, and no rollback.
    defp assert_blocks_2_and_3(data) do
      assert_received {:block_received, %{block_number: 2}}
      assert_received {:block_received, %{block_number: 3}}
      refute_received {:block_received, _}
      refute_received {:rollback_received, _}
      assert data.state.count == 3
      flush_mailbox()
    end

    defp data_in_the_middle_of_a_message(part) do
      blocks = [build_roll_forward_response(1, 4), part]
      data = deliver(first_connection(), [build_roll_backward_to(block_point(0)) | blocks])
      assert data.state.count == 1
      data
    end

    defp replies_from_block_1 do
      [build_roll_backward_to(block_point(1))] ++
        Enum.map(2..3, &build_roll_forward_response(&1, 4))
    end

    test "does not use the old bytes after the next intersection" do
      for part <- message_parts(build_roll_forward_response(2, 4)) do
        data = part |> data_in_the_middle_of_a_message() |> lose_connection()
        assert {:syncing, _points, data} = connect(data, [block_point(1)])
        data |> deliver(replies_from_block_1()) |> assert_blocks_2_and_3()
      end
    end

    # Here nothing clears the buffer before the next intersection.
    test "starts each sync without the bytes of an earlier one" do
      for part <- message_parts(build_roll_forward_response(2, 4)) do
        data = data_in_the_middle_of_a_message(part)
        flush_mailbox()
        assert {:syncing, _points, data} = connect(data, [block_point(1)])
        data |> deliver(replies_from_block_1()) |> assert_blocks_2_and_3()
      end
    end

    # From disconnected to connected, catching_up and syncing.
    test "does not use the old bytes in the complete cycle of the next connection" do
      data = %ChainSync{
        queued_data()
        | socket: nil,
          in_flight: 0,
          network: :mainnet,
          sync_from: block_point(0)
      }

      for part <- message_parts(build_roll_forward_response(2, 4)) do
        replies = [build_roll_backward_to(block_point(0)), build_roll_forward_response(1, 4)]
        data = data |> connect_again(block_point(0), replies ++ [part]) |> handle_mailbox()
        assert_received {:block_received, %{block_number: 1}}

        {result, _log} =
          with_log(fn -> ChainSync.syncing(:info, {:tcp_closed, data.socket}, data) end)

        assert {:next_state, :disconnected, %ChainSync{socket: nil} = data, _actions} = result
        assert RecentPoints.newest(data.recent_points) == block_point(1)

        data
        |> connect_again(block_point(1), replies_from_block_1())
        |> handle_mailbox()
        |> assert_blocks_2_and_3()
      end
    end

    # Handles the events of the states, as gen_statem does, from the timeout of
    # the retry to the first requests.
    defp connect_again(%ChainSync{transport: %Transport{} = transport} = data, point, replies) do
      responses = [build_handshake_accept_response(), build_intersect_found_at(point)]
      connect_opts = [responses: responses, replies: replies]
      transport = %Transport{transport | client: FakeNodeClient, connect_opts: connect_opts}
      data = %ChainSync{data | transport: transport}

      assert {:keep_state, data, [{:next_event, :internal, :connect}]} =
               ChainSync.disconnected(:state_timeout, :retry_connect, data)

      assert {:next_state, :connected, data, [{:next_event, :internal, :establish}]} =
               ChainSync.disconnected(:internal, :connect, data)

      assert {:next_state, :catching_up, data, [{:next_event, :internal, :find_intersection}]} =
               ChainSync.connected(:internal, :establish, data)

      assert {:next_state, :syncing, data} =
               ChainSync.catching_up(:internal, :find_intersection, data)

      data
    end

    # Handles the messages of the socket and of the process to itself.
    defp handle_mailbox(%ChainSync{socket: socket} = data) do
      receive do
        {:tcp, ^socket, _bytes} = message -> handle_mailbox(message, data)
        {:next_message, ^socket} = message -> handle_mailbox(message, data)
      after
        0 -> data
      end
    end

    defp handle_mailbox(message, data) do
      :info |> ChainSync.syncing(message, data) |> syncing() |> handle_mailbox()
    end
  end

  defmodule SlowHandler do
    use Xander.ChainSync

    @impl Xander.ChainSync
    def handle_block(block, state) do
      Process.sleep(1)
      send(state.test_pid, {:block_received, block.block_number})
      {:ok, :next_block, %{state | count: state.count + 1}}
    end
  end

  # Waits for a message from the test in each block.
  defmodule BlockingHandler do
    use Xander.ChainSync

    @impl Xander.ChainSync
    def handle_block(block, state) do
      send(state.test_pid, {:handling, block.block_number})

      receive do
        :return -> {:ok, :next_block, %{state | count: state.count + 1}}
      end
    end
  end

  # FakeNodeClient, but the replies reach the process as from a socket: only
  # after the socket is set to active mode, and all the bytes that are not
  # read yet in one read.
  defmodule OneReadNodeClient do
    @next_request CBOR.encode([0])

    defdelegate connect(address, port, opts, timeout), to: FakeNodeClient
    defdelegate recv(socket, length, timeout), to: FakeNodeClient
    defdelegate close(socket), to: FakeNodeClient

    def send(socket, data) do
      requests =
        for <<_::48, size::16, payload::binary-size(size) <- data>>,
            payload == @next_request,
            do: payload

      {replies, rest} = Enum.split(Process.get(:fake_replies), length(requests))
      Process.put(:fake_replies, rest)
      Process.put(:unread, IO.iodata_to_binary([Process.get(:unread, <<>>) | replies]))
      deliver(socket)
    end

    def setopts(socket, active: :once) do
      Process.put(:armed, true)
      deliver(socket)
    end

    defp deliver(socket) do
      unread = Process.get(:unread, <<>>)

      if Process.get(:armed, false) and unread != <<>> do
        Process.put(:armed, false)
        Process.put(:unread, <<>>)
        Kernel.send(self(), {:tcp, socket, unread})
      end

      :ok
    end
  end

  describe "a running chain sync process" do
    # The first read has 50 replies. The process is in handle_block/2 until
    # the test lets it return, so a system message and a call are in its
    # mailbox before it continues with the next block of the read.
    test "handles system messages and calls between the blocks of one read" do
      block_count = 120

      transport = %Transport{
        test_transport()
        | client: OneReadNodeClient,
          setopts_module: OneReadNodeClient,
          connect_opts: [
            responses: [
              build_handshake_accept_response(),
              build_intersect_found_at(block_point(0))
            ],
            replies:
              [build_roll_backward_to(block_point(0))] ++
                Enum.map(1..block_count, &build_roll_forward_response(&1, 4))
          ]
      }

      data = %ChainSync{
        client_module: BlockingHandler,
        transport: transport,
        network: :mainnet,
        sync_from: block_point(0),
        max_in_flight: 50,
        state: %{test_pid: self(), count: 0}
      }

      {:ok, pid} = :gen_statem.start(ChainSync, data, [])
      on_exit(fn -> Process.exit(pid, :kill) end)

      for block_number <- 1..block_count do
        assert_receive {:handling, ^block_number}, 5_000

        get_state = Task.async(fn -> get_state(pid) end)
        call = :gen_statem.send_request(pid, :any)
        wait_for_messages(pid, [{:system, :get_state}, {:call, :any}])

        # The next block waits for the test, so the replies come before it.
        send(pid, :return)

        assert {:syncing, %ChainSync{state: %{count: ^block_number}}} =
                 Task.await(get_state, 10_000)

        assert {:reply, {:error, :not_supported}} = :gen_statem.wait_response(call, 5_000)
      end
    end

    defp get_state(pid) do
      :sys.get_state(pid)
    catch
      :exit, reason -> {:exit, reason}
    end

    defp wait_for_messages(pid, expected) do
      {:messages, messages} = Process.info(pid, :messages)

      received =
        for message <- messages, is_tuple(message) and tuple_size(message) == 3 do
          case message do
            {:system, _from, request} -> {:system, request}
            {:"$gen_call", _from, request} -> {:call, request}
            _other -> nil
          end
        end

      if expected -- received != [] do
        Process.sleep(1)
        wait_for_messages(pid, expected)
      end
    end

    test "handles system messages while catching up" do
      block_count = 1_000

      transport = %Transport{
        test_transport()
        | client: FakeNodeClient,
          connect_opts: [
            responses: [
              build_handshake_accept_response(),
              build_intersect_found_at(block_point(0))
            ],
            replies:
              [build_roll_backward_to(block_point(0))] ++
                Enum.map(1..block_count, &build_roll_forward_response(&1, 4))
          ]
      }

      data = %ChainSync{
        client_module: SlowHandler,
        transport: transport,
        network: :mainnet,
        sync_from: block_point(0),
        state: %{test_pid: self(), count: 0}
      }

      {:ok, pid} = :gen_statem.start(ChainSync, data, [])
      assert_receive {:block_received, 1}, 1_000

      assert {:syncing, %ChainSync{state: %{count: count}}} = :sys.get_state(pid, 500)
      assert count < block_count

      :ok = :gen_statem.stop(pid)
    end
  end

  # The payload of a msgRollForward, of exactly the given number of bytes. The block has
  # a byte string in the place of the witnesses.
  defp block_message(block_number, size) do
    padding = size - byte_size(padded_block_message(block_number, size)) + size
    message = padded_block_message(block_number, padding)
    assert byte_size(message) == size
    message
  end

  # The byte strings have a length of 4 bytes, so that the size of the message depends
  # only on the size of the padding.
  defp padded_block_message(block_number, padding) do
    header = CBOR.encode(block_header(block_number, 4))

    block =
      <<0x82, 7, 0x85, header::binary, 0x80, 0x5A, padding::32,
        :binary.copy(<<0>>, padding)::binary, 0xA0, 0x80>>

    tip = CBOR.encode([[150_000_000, %CBOR.Tag{tag: :bytes, value: <<2::256>>}], 100])

    <<0x83, 2, 0xD8, @encoded_cbor_data_tag, 0x5A, byte_size(block)::32, block::binary,
      tip::binary>>
  end

  # The payload of a valid reply to msgFindIntersect, of exactly the given number of
  # bytes. The hash of the tip is an indefinite-length byte string that has empty chunks.
  defp large_intersect_reply(items, size) do
    reply = fn chunks ->
      hash = <<0x5F, :binary.copy(<<0x40>>, chunks)::binary, 0x58, 32, 2::256, 0xFF>>
      items = Enum.map_join(items, &CBOR.encode/1)
      <<0x9F, items::binary, 0x82, 0x82, 0x18, 200, hash::binary, 10, 0xFF>>
    end

    message = reply.(size - byte_size(reply.(0)))
    assert byte_size(message) == size
    message
  end

  defp intersect_found({slot, _hash} = point),
    do: [5, [slot, %CBOR.Tag{tag: :bytes, value: point_bytes(point)}]]

  # The segments of a payload, as a node sends them.
  defp segments(payload),
    do: payload |> chunk_binary(12_288) |> Enum.map_join(&wrap_in_multiplexer(&1, 5))

  defp too_large_log(limit) do
    "Stopping chain sync, could not handle message: {:invalid_message, :message_too_large}. " <>
      "The limit set by :max_message_size is #{limit} bytes"
  end

  describe "a message that is too large, in a running process" do
    # Runs the function, which makes the process stop, and returns the reason and the
    # log.
    defp stop_reason(pid, fun) do
      ref = Process.monitor(pid)

      with_log(fn ->
        fun.()
        assert_receive {:DOWN, ^ref, :process, ^pid, reason}, 10_000
        reason
      end)
    end

    defp assert_too_large(pid, node, listener, limit, message) do
      {reason, log} =
        stop_reason(pid, fn ->
          # The process can close the connection before it reads all the bytes.
          _ = :gen_tcp.send(node, segments(message))
        end)

      assert reason == {:invalid_message, :message_too_large}
      assert log =~ too_large_log(limit)
      assert read_until_closed(node) in [:closed, :econnreset]
      assert {:error, :timeout} = :gen_tcp.accept(listener, 50)
      # The supervisor can still have the process that stopped.
      _ = stop_supervised(ChainSync)
    end

    defp read_until_closed(node) do
      case :gen_tcp.recv(node, 0, 5_000) do
        {:ok, _bytes} -> read_until_closed(node)
        {:error, reason} -> reason
      end
    end

    # Starts a process that finds the intersection at block 0 and gets the first
    # rollback.
    defp start_syncing(opts) do
      {pid, node, listener} = start_and_accept([sync_from: block_point(0)] ++ opts)
      :ok = :gen_tcp.send(node, build_handshake_accept_response())
      _find_intersect = receive_message(node)
      :ok = :gen_tcp.send(node, build_intersect_found_at(block_point(0)))
      :ok = :gen_tcp.send(node, build_roll_backward_to(block_point(0)))
      {pid, node, listener}
    end

    defp assert_block(node, message, block_number) do
      :ok = :gen_tcp.send(node, segments(message))
      assert_receive {:block_received, %{block_number: ^block_number}}, 10_000
    end

    test "stops it while syncing, and the default limit is 1,048,576 bytes" do
      {pid, node, listener} = start_syncing([])

      assert_block(node, block_message(1, 1_048_575), 1)
      assert_block(node, block_message(2, 1_048_576), 2)
      assert_too_large(pid, node, listener, 1_048_576, block_message(3, 1_048_577))
      refute_received {:block_received, _}
    end

    test "stops it when the message is not complete" do
      {pid, node, listener} = start_syncing(max_message_size: 20_000)
      part = binary_part(block_message(1, 100_000), 0, 20_001)
      assert_too_large(pid, node, listener, 20_000, part)
      refute_received {:block_received, _}
    end

    test "stops it with a lower limit, and not with a higher one or :infinity" do
      {pid, node, listener} = start_syncing(max_message_size: 1_048_575)
      assert_block(node, block_message(1, 1_048_575), 1)
      assert_too_large(pid, node, listener, 1_048_575, block_message(2, 1_048_576))
      refute_received {:block_received, _}

      for limit <- [1_048_577, 3_000_000, :infinity] do
        {pid, node, _listener} = start_syncing(max_message_size: limit)
        assert_block(node, block_message(1, 1_048_577), 1)
        assert {:syncing, %ChainSync{max_message_size: ^limit}} = :sys.get_state(pid)
        :ok = stop_supervised(ChainSync)
      end
    end

    test "stops it when it reads the tip of the node" do
      for {opts, limit, message} <- [
            {[max_message_size: 20_000], 20_000, large_intersect_reply([6], 20_001)},
            {[], 1_048_576, <<0x82, 6, 0x5A, 5_000_000::32, 0::size(1_048_570)-unit(8)>>}
          ] do
        {pid, node, listener} = start_and_accept(opts)
        :ok = :gen_tcp.send(node, build_handshake_accept_response())
        _find_intersect = receive_message(node)
        assert_too_large(pid, node, listener, limit, message)
      end
    end

    test "stops it when it finds the intersection" do
      for sync_from <- [block_point(0), {:points, [block_point(1), block_point(0)]}] do
        {pid, node, listener} = start_and_accept(sync_from: sync_from, max_message_size: 20_000)
        :ok = :gen_tcp.send(node, build_handshake_accept_response())
        _find_intersect = receive_message(node)
        message = large_intersect_reply(intersect_found(block_point(0)), 20_001)
        assert_too_large(pid, node, listener, 20_000, message)
      end
    end

    test "is not a reply of the size of the limit" do
      {_pid, node, _listener} = start_and_accept(max_message_size: 20_000)
      :ok = :gen_tcp.send(node, build_handshake_accept_response())
      _find_intersect = receive_message(node)
      :ok = :gen_tcp.send(node, segments(large_intersect_reply([6], 20_000)))

      tip = {200, Base.encode16(<<2::256>>, case: :lower)}
      assert find_intersect_points(receive_message(node)) == [tip]
      :ok = :gen_tcp.send(node, segments(large_intersect_reply(intersect_found(tip), 20_000)))
      assert receive_message(node) == next_request()
    end

    test "is not many blocks in flight that together are larger than the limit" do
      {pid, node, _listener} = start_syncing(max_message_size: 20_000, max_in_flight: 10)

      blocks = for n <- 1..10, do: block_message(n, 20_000 - rem(n, 3))
      :ok = :gen_tcp.send(node, blocks |> Enum.join() |> segments())

      for n <- 1..10, do: assert_receive({:block_received, %{block_number: ^n}}, 5_000)
      assert {:syncing, %ChainSync{}} = :sys.get_state(pid)
    end
  end

  describe "a message that is too large" do
    @limit 10_000
    @too_large {:invalid_message, :message_too_large}

    defp limited_data(client_module \\ CountingHandler),
      do: %ChainSync{queued_data(client_module) | max_message_size: @limit}

    # The handling of a reply to msgFindIntersect.
    defp find_intersection_with_reply(%ChainSync{} = data, reply, read_size) do
      Process.put(:queued_recv, reply)
      Process.put(:recv_chunk_size, read_size)
      data = %ChainSync{with_client(data, ClosingQueuedClient) | socket: make_ref()}
      result = with_log(fn -> ChainSync.catching_up(:internal, :find_intersection, data) end)
      Process.delete(:recv_chunk_size)
      socket = data.socket
      assert_received {:closed, ^socket}
      result
    end

    defp assert_stops_at_reply(data, message) do
      for read_size <- [nil, 1_460] do
        assert {{:stop, @too_large, %ChainSync{socket: nil}}, log} =
                 find_intersection_with_reply(data, segments(message), read_size)

        assert log =~ too_large_log(@limit)
      end
    end

    test "stops the process at a complete message in one read, after the ones before it" do
      for {message, rest} <- [
            {block_message(2, @limit + 1), <<>>},
            {block_message(2, @limit + 1), block_message(3, 200)},
            {binary_part(block_message(2, @limit + 5), 0, @limit + 1), <<>>}
          ] do
        bytes = segments(block_message(1, @limit) <> message <> rest)

        data = with_client(pipelined_data(3), ClosingQueuedClient)

        data =
          read(
            %ChainSync{data | max_message_size: @limit, buffer: MessageBuffer.new(@limit)},
            bytes
          )

        assert effects() == [{:block, 1}, :request, :next_message]

        {result, log} =
          with_log(fn -> ChainSync.syncing(:info, {:next_message, data.socket}, data) end)

        assert {:stop, @too_large, %ChainSync{socket: nil}} = result
        assert log =~ too_large_log(@limit)
        assert effects() == [:closed]
      end
    end

    test "logs the limit only for this error" do
      for payload <- [CBOR.encode([99]), <<0xFF>>] do
        {{:stop, _reason, _data}, log} =
          with_log(fn ->
            data = queued_data()
            ChainSync.syncing(:info, tcp(data, wrap_in_multiplexer(payload, 5)), data)
          end)

        assert log =~ "Stopping chain sync"
        refute log =~ "max_message_size"
      end
    end

    test "stops the process at the reply with the tip" do
      for complete? <- [true, false] do
        data = %ChainSync{limited_data() | in_flight: 0}
        message = large_intersect_reply([6], @limit + 100)
        message = if complete?, do: message, else: binary_part(message, 0, @limit + 1)
        assert_stops_at_reply(data, message)
      end
    end

    test "stops the process at the reply to msgFindIntersect, also when it resumes" do
      start_point = %ChainSync{limited_data() | sync_from: block_point(0)}

      before_first_event = %ChainSync{
        start_point
        | recent_points: RecentPoints.new([block_point(0)])
      }

      data = %ChainSync{sync_and_disconnect(3) | max_message_size: @limit}
      assert data.event_passed? and data.intersection_found?

      checkpoint = %ChainSync{
        limited_data()
        | sync_from: {:points, []},
          recent_points: RecentPoints.new([block_point(2), block_point(1)])
      }

      retried = %ChainSync{data | not_found_replies: 59}

      for data <- [start_point, before_first_event, data, checkpoint, retried],
          items <- [intersect_found(block_point(0)), [6]] do
        assert_stops_at_reply(data, large_intersect_reply(items, @limit + 1))

        part = binary_part(large_intersect_reply(items, @limit * 2), 0, @limit + 1)
        assert_stops_at_reply(data, part)
      end
    end

    test "is the only reply to msgFindIntersect that stops the process" do
      payloads = [CBOR.encode([2, 1, 1]), CBOR.encode([1]), <<0xFF>>, CBOR.encode([99])]
      resuming = %ChainSync{sync_and_disconnect(2) | max_message_size: @limit}
      start_point = %ChainSync{limited_data() | sync_from: block_point(0), in_flight: 0}
      tip = %ChainSync{start_point | sync_from: nil}

      for payload <- [binary_part(large_intersect_reply([6], 200), 0, 100) | payloads],
          {data, log_message} <- [
            {resuming, "Find intersection failed: "},
            {start_point, "Find intersection failed: "},
            {tip, "Find intersection failed: :error_finding_initial_intersection"}
          ] do
        {result, log} =
          find_intersection_with_reply(data, wrap_in_multiplexer(payload, 5), nil)

        assert {:next_state, :disconnected, %ChainSync{socket: nil} = disconnected,
                [{:state_timeout, 5_000, :retry_connect}]} = result

        assert disconnected.recent_points == data.recent_points
        assert disconnected.not_found_replies == 0
        assert log =~ log_message
      end
    end

    test "is found with the same limit in each state, also after a reconnect" do
      assert %ChainSync{}.max_message_size == 1_048_576
      assert %ChainSync{}.buffer == MessageBuffer.new(1_048_576)

      for limit <- [@limit, 2_000_000, :infinity] do
        data = %ChainSync{
          limited_data()
          | socket: nil,
            in_flight: 0,
            network: :mainnet,
            sync_from: block_point(0),
            max_message_size: limit
        }

        empty = MessageBuffer.new(limit)

        data = connect_again(data, block_point(0), [build_roll_backward_to(block_point(0))])
        assert data.buffer == empty
        data = handle_mailbox(data)
        assert data.buffer == empty
        data = read(data, build_roll_forward_response(1, 4) <> <<0>>)

        assert data.buffer == %MessageBuffer{
                 empty
                 | segments: <<0>>,
                   payload: data.buffer.payload
               }

        flush_mailbox()

        {result, _log} =
          with_log(fn -> ChainSync.syncing(:info, {:tcp_closed, data.socket}, data) end)

        assert {:next_state, :disconnected, %ChainSync{socket: nil} = data, _actions} = result
        assert data.buffer == empty

        data = connect_again(data, block_point(1), [build_roll_backward_to(block_point(1))])
        assert data.buffer == empty
        data = handle_mailbox(data)

        if limit == :infinity do
          data = deliver(data, [segments(block_message(2, 1_048_577))])
          assert_received {:block_received, %{block_number: 2}}
          assert data.max_message_size == :infinity
        else
          data = deliver(data, [segments(block_message(2, limit))])
          assert_received {:block_received, %{block_number: 2}}
          bytes = segments(block_message(3, limit + 1))

          {result, log} = with_log(fn -> ChainSync.syncing(:info, tcp(data, bytes), data) end)
          assert {:stop, @too_large, %ChainSync{socket: nil}} = result
          assert log =~ too_large_log(limit)
        end

        flush_mailbox()
      end
    end

    test "has the same limit after the state disconnected" do
      data = %ChainSync{limited_data() | socket: nil, transport: test_transport()}

      assert {:next_state, :connected, %ChainSync{} = data, _actions} =
               ChainSync.disconnected(:internal, :connect, data)

      assert data.buffer == MessageBuffer.new(@limit)
    end

    # The connection is not opened again.
    test "has the same limit after the client closes the connection" do
      data = with_client(limited_data(CloseAfterBlockHandler), RecordingCloseClient)
      data = %ChainSync{data | state: [test_pid: self()]}

      assert {:next_state, :disconnected, %ChainSync{} = data} =
               ChainSync.syncing(:info, tcp(data, build_roll_forward_response(1, 4)), data)

      assert data.buffer == MessageBuffer.new(@limit)
    end
  end

  describe "a large block" do
    @fixture Path.join(__DIR__, "../fixtures/preview_conway_block_2344119.cbor")

    defp roll_forward(block_bytes) do
      block = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{tag: :bytes, value: block_bytes}
      }

      CBOR.encode([2, block, [[1, %CBOR.Tag{tag: :bytes, value: <<2::256>>}], 1]])
    end

    # The block that the client gets when it arrives in reads of the given size.
    defp receive_block(payload, read_size) do
      data = first_connection(%ChainSync{queued_data() | max_in_flight: 1})
      flush_mailbox()
      deliver(data, payload |> segments() |> chunk_binary(read_size))
      assert_received {:block_received, block}
      refute_received {:block_received, _}
      flush_mailbox()
      block
    end

    test "of the preview network has the same result for each size of the reads" do
      payload = roll_forward(File.read!(@fixture))
      expected = receive_block(payload, 1_000_000)
      assert %{block_number: 2_344_119, transactions: [_]} = expected

      for read_size <- [1_460, 9_216, 12_288] do
        assert receive_block(payload, read_size) == expected
      end
    end

    # The largest body, 122,880 bytes, and the largest header, 5,000 bytes, that the
    # Constitution allows.
    test "of the largest size that the Constitution allows is accepted by default" do
      bytes = &%CBOR.Tag{tag: :bytes, value: &1}

      transaction = fn n ->
        %{
          0 => [[bytes.(<<n::256>>), 0], [bytes.(<<n + 1::256>>), 1]],
          1 => for(m <- 1..4, do: %{0 => bytes.(<<0x60, n::224>>), 1 => 1_000_000 + m}),
          2 => 170_000
        }
      end

      bodies = CBOR.encode(Enum.map(1..400, transaction))
      padding = 122_880 - byte_size(bodies) - 5 - 2
      body = <<bodies::binary, 0x5A, padding::32, 0::size(padding)-unit(8), 0xA0, 0x80>>
      assert byte_size(body) == 122_880 and padding > 0 and padding < 100_000

      header_body = [2, 40, 2, 3, 4, 5, 122_880, 7, 8, 9] |> CBOR.encode()
      signature_size = 5_000 - 1 - byte_size(header_body) - 3
      signature = <<0x59, signature_size::16, 0::size(signature_size)-unit(8)>>
      header = <<0x82, header_body::binary, signature::binary>>
      assert byte_size(header) == 5_000

      payload = roll_forward(<<0x82, 7, 0x85, header::binary, body::binary>>)
      assert byte_size(payload) in 127_880..128_000

      expected = receive_block(payload, 1_000_000)
      assert %{block_number: 2, size: 122_880, transactions: transactions} = expected
      assert length(transactions) == 400

      for read_size <- [1_460, 9_216, 12_288] do
        assert receive_block(payload, read_size) == expected
      end
    end
  end

  describe "response building helpers" do
    test "build_handshake_accept_response creates valid response" do
      response = build_handshake_accept_response()
      assert is_binary(response)
      assert byte_size(response) > 8

      # Parse the multiplexer header
      <<_timestamp::32, _mode::1, protocol_id::15, size::big-16, payload::binary>> = response
      assert protocol_id == 0
      assert byte_size(payload) == size
    end

    test "build_await_reply_response creates valid response" do
      response = build_await_reply_response()
      assert is_binary(response)

      <<_timestamp::32, _mode::1, protocol_id::15, size::big-16, payload::binary>> = response
      assert protocol_id == 5
      assert byte_size(payload) == size

      {:ok, [1], ""} = CBOR.decode(payload)
    end

    test "build_roll_forward_response creates valid response" do
      response = build_roll_forward_response(12345, 6789)
      assert is_binary(response)

      <<_timestamp::32, _mode::1, protocol_id::15, size::big-16, payload::binary>> = response
      assert protocol_id == 5
      assert byte_size(payload) == size

      {:ok, [2, _header, _tip], ""} = CBOR.decode(payload)
    end

    test "build_roll_backward_response creates valid response" do
      response = build_roll_backward_response(100_000)
      assert is_binary(response)

      <<_timestamp::32, _mode::1, protocol_id::15, size::big-16, payload::binary>> = response
      assert protocol_id == 5
      assert byte_size(payload) == size

      {:ok, [3, _point, _tip], ""} = CBOR.decode(payload)
    end

    test "build_roll_backward_origin_response creates empty point" do
      response = build_roll_backward_origin_response()
      assert is_binary(response)

      <<_timestamp::32, _mode::1, _protocol_id::15, _size::big-16, payload::binary>> = response

      {:ok, [3, point, _tip], ""} = CBOR.decode(payload)
      assert point == []
    end

    test "build_intersect_found_response creates valid response" do
      block_bytes = :crypto.strong_rand_bytes(32)
      response = build_intersect_found_response(100_000, block_bytes)
      assert is_binary(response)

      <<_timestamp::32, _mode::1, protocol_id::15, size::big-16, payload::binary>> = response
      assert protocol_id == 5
      assert byte_size(payload) == size

      {:ok, [5, _point, _tip], ""} = CBOR.decode(payload)
    end
  end

  describe "ChainSync behaviour callbacks" do
    test "handle_block callback signature is correct" do
      block = %{block_number: 100, size: 500}
      state = %{test_pid: self()}

      assert {:ok, :next_block, _new_state} = TestHandler.handle_block(block, state)
      assert_receive {:block_received, ^block}
    end

    test "handle_rollback callback can be overridden" do
      point = %{slot_number: 12345, block_hash: "abc123"}
      state = %{test_pid: self()}

      assert {:ok, :next_block, _new_state} = TestHandler.handle_rollback(point, state)
      assert_receive {:rollback_received, ^point}
    end
  end

  describe "CloseAfterBlockHandler" do
    test "returns close tuple from handle_block" do
      block = %{block_number: 100, size: 500}
      state = %{test_pid: self()}

      assert {:close, ^state} = CloseAfterBlockHandler.handle_block(block, state)
      assert_receive {:block_received, ^block}
    end
  end
end

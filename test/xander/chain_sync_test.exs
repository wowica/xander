defmodule Xander.ChainSyncTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Xander.ChainSync
  alias Xander.Transport

  @encoded_cbor_data_tag 24

  defmodule TestClient do
    def connect(_address, _port, _opts) do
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

  defp build_roll_forward_response(block_number, block_body_size, tip_slot \\ 150_000_000) do
    header_content = [
      7,
      [[[block_number, 1, 2, 3, 4, 5, block_body_size, 7, 8, 9], []], [], [], %{}, []]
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
        def connect(_address, _port, _opts) do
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

  describe "catching_up/3 :start_chain_sync" do
    test "transitions to new_blocks in active mode when node replies with msgAwaitReply" do
      Process.put(:queued_recv, build_await_reply_response())

      transport = %Transport{
        test_transport()
        | client: QueuedRecvClient,
          setopts_module: RecordingSetoptsModule
      }

      data = %ChainSync{
        client_module: TestHandler,
        transport: transport,
        socket: make_ref(),
        state: [test_pid: self()]
      }

      assert {:next_state, :new_blocks, ^data} =
               ChainSync.catching_up(:internal, :start_chain_sync, data)

      assert_received {:setopts, [active: :once]}
    end

    test "passes the client state to handle_block while catching up" do
      Process.put(
        :queued_recv,
        build_roll_backward_origin_response() <>
          build_roll_forward_response(13_012, 4) <>
          build_await_reply_response()
      )

      transport = %Transport{
        test_transport()
        | client: QueuedRecvClient,
          setopts_module: RecordingSetoptsModule
      }

      data = %ChainSync{
        client_module: TestHandler,
        transport: transport,
        socket: make_ref(),
        state: [test_pid: self()]
      }

      assert {:next_state, :new_blocks, ^data} =
               ChainSync.catching_up(:internal, :start_chain_sync, data)

      assert_received {:block_received,
                       %{era: :conway, block_number: 13_012, size: 4, transactions: []}}

      assert_received {:setopts, [active: :once]}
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

    %ChainSync{
      client_module: client_module,
      transport: transport,
      socket: make_ref(),
      state: %{test_pid: self(), count: 0}
    }
  end

  # msgRequestNext
  defp next_request, do: CBOR.encode([0])

  # Payloads of the messages sent to the node, without the multiplexer header
  # (which holds a timestamp).
  defp sent_requests do
    receive do
      {:sent, <<_header::binary-size(8), payload::binary>>} -> [payload | sent_requests()]
    after
      0 -> []
    end
  end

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

  describe "catching_up/3 :start_chain_sync reading blocks" do
    test "reads blocks split across multiplexer segments and socket reads" do
      Process.put(
        :queued_recv,
        build_roll_backward_origin_response() <>
          split_into_segments(build_roll_forward_response(1, 4), 10) <>
          build_roll_forward_response(2, 4) <>
          build_await_reply_response()
      )

      # Reads end in the middle of segment headers and payloads.
      Process.put(:recv_chunk_size, 7)

      assert {:next_state, :new_blocks, data} =
               ChainSync.catching_up(:internal, :start_chain_sync, queued_data())

      assert_received {:block_received, %{block_number: 1}}
      assert_received {:block_received, %{block_number: 2}}
      assert data.state.count == 2
      assert_received {:setopts, [active: :once]}
    end

    test "keeps the client state up to date" do
      Process.put(
        :queued_recv,
        build_roll_backward_origin_response() <>
          build_roll_forward_response(1, 4) <>
          build_roll_forward_response(2, 4) <>
          build_await_reply_response()
      )

      assert {:next_state, :new_blocks, %ChainSync{state: %{count: 2}}} =
               ChainSync.catching_up(:internal, :start_chain_sync, queued_data())
    end

    test "waits in active mode for a reply that does not arrive in time" do
      Process.put(
        :queued_recv,
        build_roll_backward_origin_response() <> build_roll_forward_response(1, 4)
      )

      Process.put(:recv_empty_error, :timeout)

      assert {:next_state, :new_blocks, data} =
               ChainSync.catching_up(:internal, :start_chain_sync, queued_data())

      assert data.socket != nil
      assert data.state.count == 1
      assert_received {:setopts, [active: :once]}

      # The reply to the pending request arrives later.
      Process.put(:queued_recv, build_await_reply_response())

      assert {:next_state, :new_blocks, data} =
               ChainSync.new_blocks(
                 :info,
                 {:tcp, data.socket, build_roll_forward_response(2, 4)},
                 data
               )

      assert_received {:block_received, %{block_number: 2}}
      assert data.state.count == 2
    end

    test "stops when a block can't be decoded" do
      unknown_message = wrap_in_multiplexer(CBOR.encode([99]), 5)
      Process.put(:queued_recv, build_roll_backward_origin_response() <> unknown_message)

      log =
        capture_log(fn ->
          assert {:stop, {:invalid_message, :unknown_response}, %ChainSync{socket: nil}} =
                   ChainSync.catching_up(:internal, :start_chain_sync, queued_data())
        end)

      assert log =~ "Stopping chain sync"
    end
  end

  describe "new_blocks/3" do
    # The node answers msgRequestNext with msgAwaitReply whenever it has no
    # block ready, not only at the tip of the chain. The blocks that follow
    # then arrive one after the other.
    test "keeps syncing when the node is not at the tip after a msgAwaitReply" do
      Process.put(
        :queued_recv,
        build_roll_forward_response(2, 4) <>
          build_roll_forward_response(3, 4) <>
          build_await_reply_response()
      )

      data = queued_data()

      assert {:next_state, :new_blocks, data} =
               ChainSync.new_blocks(
                 :info,
                 {:tcp, data.socket, build_roll_forward_response(1, 4)},
                 data
               )

      for block_number <- 1..3 do
        assert_received {:block_received, %{block_number: ^block_number}}
      end

      assert data.state.count == 3
      assert sent_requests() == List.duplicate(next_request(), 3)
      assert_received {:setopts, [active: :once]}
    end

    test "waits for the rest of a message split across socket reads" do
      data = queued_data()
      message = build_roll_forward_response(7, 4)
      <<first::binary-size(5), second::binary-size(20), third::binary>> = message

      assert {:next_state, :new_blocks, data} =
               ChainSync.new_blocks(:info, {:tcp, data.socket, first}, data)

      assert {:next_state, :new_blocks, data} =
               ChainSync.new_blocks(:info, {:tcp, data.socket, second}, data)

      refute_received {:block_received, _}
      assert_received {:setopts, [active: :once]}
      assert_received {:setopts, [active: :once]}

      Process.put(:queued_recv, build_await_reply_response())

      assert {:next_state, :new_blocks, data} =
               ChainSync.new_blocks(:info, {:tcp, data.socket, third}, data)

      assert_received {:block_received, %{block_number: 7}}
      assert data.state.count == 1
    end

    test "handles a msgAwaitReply and the block that follows it in the same read" do
      Process.put(:queued_recv, build_await_reply_response())
      data = queued_data()
      bytes = build_await_reply_response() <> build_roll_forward_response(5, 4)

      assert {:next_state, :new_blocks, data} =
               ChainSync.new_blocks(:info, {:tcp, data.socket, bytes}, data)

      assert_received {:block_received, %{block_number: 5}}
      assert data.state.count == 1
    end

    test "passes rollbacks to the client and requests the next block" do
      Process.put(:queued_recv, build_await_reply_response())
      data = queued_data()
      block_bytes = :crypto.strong_rand_bytes(32)
      rollback = build_roll_backward_response(100_000, block_bytes)

      assert {:next_state, :new_blocks, _data} =
               ChainSync.new_blocks(:info, {:ssl, data.socket, rollback}, data)

      block_hash = Base.encode16(block_bytes, case: :lower)
      assert_received {:rollback_received, %{slot_number: 100_000, block_hash: ^block_hash}}
      assert sent_requests() == [next_request()]
      assert_received {:setopts, [active: :once]}
    end

    test "closes the connection when the client returns :close" do
      data = %ChainSync{queued_data(CloseAfterBlockHandler) | state: [test_pid: self()]}

      assert {:next_state, :disconnected, %ChainSync{socket: nil}} =
               ChainSync.new_blocks(
                 :info,
                 {:tcp, data.socket, build_roll_forward_response(1, 4)},
                 data
               )

      assert_received {:block_received, %{block_number: 1}}
      assert sent_requests() == []
    end

    @tag capture_log: true
    test "reconnects when the connection is closed" do
      data = queued_data()

      assert {:next_state, :disconnected, %ChainSync{socket: nil},
              [{:state_timeout, 5_000, :retry_connect}]} =
               ChainSync.new_blocks(:info, {:tcp_closed, data.socket}, data)
    end

    test "ignores messages from a previous socket" do
      data = queued_data()

      assert :keep_state_and_data =
               ChainSync.new_blocks(:info, {:tcp, make_ref(), <<1, 2, 3>>}, data)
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

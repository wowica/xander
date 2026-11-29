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
      [[[block_number, 1, 2, 3, 4, 5, block_body_size, 7, 8, 9], []], []]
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
  defmodule QueuedRecvClient do
    def send(_socket, _data), do: :ok

    def recv(_socket, length, _timeout) do
      case Process.get(:queued_recv, <<>>) do
        <<>> ->
          {:error, :no_more_responses}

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

      assert_received {:block_received, %{era: :conway, block_number: 13_012, size: 4}}
      assert_received {:setopts, [active: :once]}
    end
  end

  describe "catching_up/3 socket message handling" do
    @tag capture_log: true
    test "handles tcp_closed during state transition" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        socket: make_ref(),
        state: []
      }

      result = ChainSync.catching_up(:info, {:tcp_closed, data.socket}, data)
      assert {:next_state, :disconnected, ^data} = result
    end

    @tag capture_log: true
    test "handles ssl_closed during state transition" do
      data = %ChainSync{
        client_module: TestHandler,
        transport: test_transport(),
        socket: make_ref(),
        state: []
      }

      result = ChainSync.catching_up(:info, {:ssl_closed, data.socket}, data)
      assert {:next_state, :disconnected, ^data} = result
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

defmodule Xander.ChainSync.IntersectionTest do
  # Not async: log_of_find_intersection/1 changes a log level that is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Xander.CBOR
  alias Xander.ChainSync.Intersection
  alias Xander.ChainSync.Ledger
  alias Xander.ChainSync.Ledger.IntersectionTarget
  alias Xander.Transport

  defmodule FakeClient do
    def send(_socket, _data), do: :ok

    def recv(socket, _length, _timeout) do
      case socket do
        {:test_response, response} -> {:ok, response}
        {:test_error, reason} -> {:error, reason}
      end
    end
  end

  defmodule RecordingClient do
    def send(_socket, data) do
      Kernel.send(self(), {:sent, data})
      :ok
    end

    def recv(_socket, _length, _timeout), do: {:error, :unexpected_recv}
  end

  defmodule FoundClient do
    def send(_socket, data) do
      Kernel.send(self(), {:sent, data})
      :ok
    end

    def recv(_socket, _length, _timeout), do: {:ok, Process.get(:response)}
  end

  # Serves the :chunks one by one, as separate socket reads, then times out.
  # Each read takes at least :recv_sleep milliseconds.
  defmodule ChunkedClient do
    def send(_socket, _data), do: :ok

    def recv(_socket, _length, timeout) do
      Kernel.send(self(), {:recv_timeout, timeout})
      Process.sleep(Process.get(:recv_sleep, 0))

      case Process.get(:chunks) do
        [chunk | rest] ->
          Process.put(:chunks, rest)
          {:ok, chunk}

        [] ->
          {:error, :timeout}
      end
    end
  end

  defmodule ClosedClient do
    def send(_socket, _data), do: {:error, :closed}
  end

  defp test_transport do
    %Transport{
      type: :socket,
      client: FakeClient,
      setopts_module: :inet,
      path: {:local, "/tmp/test.socket"},
      port: 0,
      connect_opts: []
    }
  end

  defp build_intersect_not_found_response(tip_slot, tip_block_bytes) do
    # Build tip block
    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      100
    ]

    cbor_payload = CBOR.encode([6, tip])

    # Wrap in multiplexer format: timestamp (4 bytes) + mode/protocol (2 bytes) + size (2 bytes) + payload
    timestamp = <<0, 0, 0, 0>>
    mode_and_protocol = <<0, 2>>
    size = <<byte_size(cbor_payload)::big-16>>
    timestamp <> mode_and_protocol <> size <> cbor_payload
  end

  defp build_intersect_found_response(point_slot, point_block_bytes, tip_slot, tip_block_bytes) do
    point = [
      point_slot,
      %CBOR.Tag{tag: :bytes, value: point_block_bytes}
    ]

    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      200
    ]

    cbor_payload = CBOR.encode([5, point, tip])

    timestamp = <<0, 0, 0, 0>>
    mode_and_protocol = <<0, 2>>
    size = <<byte_size(cbor_payload)::big-16>>
    timestamp <> mode_and_protocol <> size <> cbor_payload
  end

  defp build_origin_intersect_found_response(tip_slot, tip_block_bytes) do
    # Empty point represents origin
    point = []

    tip = [
      [tip_slot, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
      200
    ]

    cbor_payload = CBOR.encode([5, point, tip])

    timestamp = <<0, 0, 0, 0>>
    mode_and_protocol = <<0, 2>>
    size = <<byte_size(cbor_payload)::big-16>>
    timestamp <> mode_and_protocol <> size <> cbor_payload
  end

  defp build_invalid_response do
    cbor_payload = CBOR.encode([99, "invalid", "data"])

    timestamp = <<0, 0, 0, 0>>
    mode_and_protocol = <<0, 2>>
    size = <<byte_size(cbor_payload)::big-16>>
    timestamp <> mode_and_protocol <> size <> cbor_payload
  end

  describe "find_target/3" do
    test "returns mainnet conway boundary target when sync_from is :conway and no network is given" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      assert {:ok, target} = Intersection.find_target(transport, socket, :conway)
      assert {:ok, target} == Ledger.conway_boundary_target(:mainnet)
      assert %IntersectionTarget{slot: 133_660_799} = target
    end

    test "returns conway boundary target for the given network when sync_from is :conway" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      for network <- [:mainnet, :preprod, :preview] do
        assert {:ok, target} = Intersection.find_target(transport, socket, :conway, network)
        assert {:ok, target} == Ledger.conway_boundary_target(network)
      end
    end

    test "returns error when sync_from is :conway on an unsupported network" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      assert {:error, {:unsupported_network, :sanchonet}} =
               Intersection.find_target(transport, socket, :conway, :sanchonet)
    end

    test "returns babbage boundary target for the given network when sync_from is :babbage" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      for network <- [:mainnet, :preview] do
        assert {:ok, target} = Intersection.find_target(transport, socket, :babbage, network)
        assert {:ok, target} == Ledger.babbage_boundary_target(network)
      end
    end

    test "returns error when sync_from is :babbage on an unsupported network" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      assert {:error, {:unsupported_network, :sanchonet}} =
               Intersection.find_target(transport, socket, :babbage, :sanchonet)
    end

    test "returns alonzo boundary target for the given network when sync_from is :alonzo" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      for network <- [:mainnet, :preview] do
        assert {:ok, target} = Intersection.find_target(transport, socket, :alonzo, network)
        assert {:ok, target} == Ledger.alonzo_boundary_target(network)
      end

      assert {:ok, %IntersectionTarget{slot: nil, block_hash: nil}} =
               Intersection.find_target(transport, socket, :alonzo, :preview)
    end

    test "returns error when sync_from is :alonzo on an unsupported network" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      assert {:error, {:unsupported_network, :preprod}} =
               Intersection.find_target(transport, socket, :alonzo, :preprod)
    end

    test "returns genesis target when sync_from is :origin" do
      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      assert {:ok, target} = Intersection.find_target(transport, socket, :origin)
      assert target == Ledger.genesis_target()
      assert %IntersectionTarget{slot: nil, block_hash: nil, block_bytes: nil} = target
    end

    test "returns custom point target when sync_from is a tuple {slot, hash}" do
      custom_slot = 100_000
      custom_hash = "abcdef1234567890abcdef1234567890abcdef1234567890abcdef1234567890"

      transport = test_transport()
      socket = {:test_error, :unexpected_recv}

      assert {:ok, target} =
               Intersection.find_target(transport, socket, {custom_slot, custom_hash})

      assert target == Ledger.custom_point_target(custom_slot, custom_hash)
      assert %IntersectionTarget{slot: ^custom_slot, block_hash: ^custom_hash} = target
    end

    test "sends no message to the node when the target is known up front" do
      transport = %Transport{test_transport() | client: RecordingClient}

      for sync_from <- [
            :conway,
            :babbage,
            :alonzo,
            :origin,
            {100_000, String.duplicate("ab", 32)}
          ] do
        assert {:ok, %IntersectionTarget{}} =
                 Intersection.find_target(transport, make_ref(), sync_from, :preview)
      end

      refute_received {:sent, _}
    end

    test "returns target from tip when sync_from is any other value" do
      tip_slot = 150_000_000
      tip_block_bytes = :crypto.strong_rand_bytes(32)
      tip_hash = Base.encode16(tip_block_bytes, case: :lower)
      response = build_intersect_not_found_response(tip_slot, tip_block_bytes)

      transport = test_transport()
      socket = {:test_response, response}

      # Using :latest as an example of "any other value"
      assert {:ok, target} = Intersection.find_target(transport, socket, :latest)

      assert %IntersectionTarget{slot: ^tip_slot, block_hash: ^tip_hash} = target
    end

    test "returns target from tip when sync_from is nil" do
      tip_slot = 200_000_000
      tip_block_bytes = :crypto.strong_rand_bytes(32)
      tip_hash = Base.encode16(tip_block_bytes, case: :lower)
      response = build_intersect_not_found_response(tip_slot, tip_block_bytes)

      transport = test_transport()
      socket = {:test_response, response}

      assert {:ok, target} = Intersection.find_target(transport, socket, nil)

      assert %IntersectionTarget{slot: ^tip_slot, block_hash: ^tip_hash} = target
    end

    test "returns error when transport recv fails" do
      transport = test_transport()
      socket = {:test_error, :timeout}

      log =
        capture_log(fn ->
          assert {:error, :error_finding_initial_intersection} =
                   Intersection.find_target(transport, socket, nil)
        end)

      assert log =~ "Error finding initial intersection"
      assert log =~ "timeout"
    end

    test "returns error when response parsing fails" do
      response = build_invalid_response()

      transport = test_transport()
      socket = {:test_response, response}

      log =
        capture_log(fn ->
          assert {:error, :error_finding_initial_intersection} =
                   Intersection.find_target(transport, socket, nil)
        end)

      assert log =~ "Error finding initial intersection"
    end
  end

  describe "find_target/4 for the tip" do
    defp segment(term) do
      payload = CBOR.encode(term)
      <<0::32, 0, 5, byte_size(payload)::16, payload::binary>>
    end

    test "asks for a point that does not exist, and sends no msgRequestNext" do
      transport = %Transport{test_transport() | client: FoundClient}
      Process.put(:response, build_intersect_not_found_response(100, <<7::256>>))

      assert {:ok, %IntersectionTarget{slot: 100, block_bytes: <<7::256>>}} =
               Intersection.find_target(transport, make_ref(), nil)

      assert_received {:sent, <<_header::binary-size(8), payload::binary>>}

      assert {:ok, [4, [[1, %CBOR.Tag{tag: :bytes, value: <<0::256>>}]]], ""} =
               CBOR.decode(payload)

      refute_received {:sent, _}
    end

    test "reads a reply split across socket reads" do
      response = build_intersect_not_found_response(100, <<7::256>>)
      <<first::binary-size(5), second::binary-size(20), third::binary>> = response
      Process.put(:chunks, [first, second, third])
      transport = %Transport{test_transport() | client: ChunkedClient}

      assert {:ok, %IntersectionTarget{slot: 100}} =
               Intersection.find_target(transport, make_ref(), nil)
    end

    test "returns the genesis target when the node has no blocks" do
      socket = {:test_response, segment([6, [[], 0]])}

      assert Intersection.find_target(test_transport(), socket, nil) ==
               {:ok, Ledger.genesis_target()}
    end

    test "returns an error for each other reply" do
      tip = [[1, %CBOR.Tag{tag: :bytes, value: <<1::256>>}], 1]

      for message <- [[1], [3, [], tip], [5, [], tip], [6, 1], [99]] do
        log =
          capture_log(fn ->
            assert {:error, :error_finding_initial_intersection} =
                     Intersection.find_target(
                       test_transport(),
                       {:test_response, segment(message)},
                       nil
                     )
          end)

        assert log =~ "Error finding initial intersection"
      end
    end
  end

  describe "find_intersection/4" do
    test "returns IntersectFound when intersection matches requested slot and bytes" do
      target_slot = 133_660_799

      target_block_bytes =
        Base.decode16!("e757d57eb8dc9500a61c60a39fadb63d9be6973ba96ae337fd24453d4d15c343",
          case: :lower
        )

      tip_slot = 150_000_000
      tip_block_bytes = :crypto.strong_rand_bytes(32)

      response =
        build_intersect_found_response(target_slot, target_block_bytes, tip_slot, tip_block_bytes)

      transport = test_transport()
      socket = {:test_response, response}

      assert {:ok, intersect} =
               Intersection.find_intersection(transport, socket, target_slot, target_block_bytes)

      assert intersect.point.slot_number == target_slot
      assert intersect.point.bytes == target_block_bytes
      assert intersect.tip.slot_number == tip_slot
    end

    test "returns IntersectFound when syncing from origin (empty point)" do
      tip_slot = 150_000_000
      tip_block_bytes = :crypto.strong_rand_bytes(32)

      response = build_origin_intersect_found_response(tip_slot, tip_block_bytes)

      transport = test_transport()
      socket = {:test_response, response}

      # When syncing from origin, slot is nil and bytes is nil
      assert {:ok, intersect} =
               Intersection.find_intersection(transport, socket, nil, nil)

      assert intersect.tip.slot_number == tip_slot
    end

    test "returns error when the reply is not a known message" do
      response = build_invalid_response()

      transport = test_transport()
      socket = {:test_response, response}

      target_slot = 100_000
      target_bytes = :crypto.strong_rand_bytes(32)

      assert {:error, {:invalid_message, :unknown_response}} =
               Intersection.find_intersection(transport, socket, target_slot, target_bytes)
    end

    test "returns error when transport recv fails" do
      transport = test_transport()
      socket = {:test_error, :closed}

      target_slot = 100_000
      target_bytes = :crypto.strong_rand_bytes(32)

      log =
        capture_log(fn ->
          assert {:error, :closed} =
                   Intersection.find_intersection(transport, socket, target_slot, target_bytes)
        end)

      assert log =~ "Find intersection response failed"
      assert log =~ "closed"
    end

    test "returns error when transport times out" do
      transport = test_transport()
      socket = {:test_error, :timeout}

      target_slot = 100_000
      target_bytes = :crypto.strong_rand_bytes(32)

      log =
        capture_log(fn ->
          assert {:error, :timeout} =
                   Intersection.find_intersection(transport, socket, target_slot, target_bytes)
        end)

      assert log =~ "Find intersection response failed"
    end

    test "returns an error when the found point was not sent" do
      response =
        build_intersect_found_response(99_999, <<1::256>>, 150_000_000, <<0::256>>)

      socket = {:test_response, response}

      for {slot, bytes} <- [{100_000, <<1::256>>}, {99_999, <<2::256>>}, {nil, nil}] do
        assert {:error, {:unexpected_point, %{slot_number: 99_999}}} =
                 Intersection.find_intersection(test_transport(), socket, slot, bytes)
      end
    end
  end

  describe "find_intersection/3" do
    test "sends all the points and returns the one the node found" do
      newest = {200, :crypto.strong_rand_bytes(32)}
      {slot, bytes} = older = {100, :crypto.strong_rand_bytes(32)}
      response = build_intersect_found_response(slot, bytes, 150_000_000, <<0::256>>)
      transport = %Transport{test_transport() | client: FoundClient}
      Process.put(:response, response)

      assert {:ok, intersect} =
               Intersection.find_intersection(transport, make_ref(), [newest, older, :origin])

      assert intersect.point.slot_number == slot
      assert_received {:sent, <<_header::binary-size(8), payload::binary>>}

      assert {:ok, [4, [[200, %CBOR.Tag{value: newest_bytes}], [100, _], []]], ""} =
               CBOR.decode(payload)

      assert newest_bytes == elem(newest, 1)
    end

    # Returns the messages that this process logs. capture_log/2 also captures
    # the messages of other processes, for example of a process that a test of
    # another module did not stop.
    defp log_of_find_intersection(points) do
      transport = %Transport{test_transport() | client: FoundClient}
      # The test helper only logs errors.
      Logger.put_module_level(Intersection, :debug)
      on_exit(fn -> Logger.delete_module_level(Intersection) end)

      log =
        capture_log([metadata: [:pid]], fn ->
          assert {:ok, _} = Intersection.find_intersection(transport, make_ref(), points)
        end)

      pid = "pid=#{:erlang.pid_to_list(self())}"
      log |> String.split("\n") |> Enum.filter(&(&1 =~ pid)) |> Enum.join("\n")
    end

    test "does not log syncing from origin when another point was found" do
      {slot, bytes} = point = {100, :crypto.strong_rand_bytes(32)}
      Process.put(:response, build_intersect_found_response(slot, bytes, 150_000_000, <<0::256>>))

      log = log_of_find_intersection([point, :origin])

      assert log =~ "Syncing from slot: 100"
      refute log =~ "Syncing from origin"
    end

    test "logs syncing from origin when the origin was found" do
      Process.put(:response, build_origin_intersect_found_response(150_000_000, <<0::256>>))

      log = log_of_find_intersection([{100, <<1::256>>}, :origin])

      assert log =~ "Syncing from origin"
      refute log =~ "Syncing from slot"
    end

    test "returns an error when the node has none of the points" do
      tip = [[150_000_000, %CBOR.Tag{tag: :bytes, value: <<0::256>>}], 200]
      payload = CBOR.encode([6, tip])
      Process.put(:response, <<0::32, 0, 5, byte_size(payload)::16, payload::binary>>)
      transport = %Transport{test_transport() | client: FoundClient}

      assert {:error, :intersection_not_found} =
               Intersection.find_intersection(transport, make_ref(), [{1, <<1::256>>}])
    end

    test "reads a reply split across socket reads" do
      {slot, bytes} = point = {100, :crypto.strong_rand_bytes(32)}

      <<first::binary-size(5), second::binary-size(20), third::binary>> =
        build_intersect_found_response(slot, bytes, 150_000_000, <<0::256>>)

      Process.put(:chunks, [first, second, third])
      Process.put(:recv_sleep, 20)
      transport = %Transport{test_transport() | client: ChunkedClient}

      assert {:ok, %{point: %{slot_number: ^slot, bytes: ^bytes}}} =
               Intersection.find_intersection(transport, make_ref(), [point])

      # The reads share one deadline, so a slow reply can't extend it. Each read
      # takes 20 ms or more, so it makes the time that is left at least 10 ms
      # shorter, also when the machine is slow.
      assert_received {:recv_timeout, first_timeout}
      assert_received {:recv_timeout, second_timeout}
      assert_received {:recv_timeout, third_timeout}
      assert first_timeout <= 10_000
      assert second_timeout <= first_timeout - 10
      assert third_timeout <= second_timeout - 10
    end

    test "returns the read error when the rest of the reply does not arrive" do
      {slot, bytes} = point = {100, :crypto.strong_rand_bytes(32)}

      <<first::binary-size(20), _rest::binary>> =
        build_intersect_found_response(slot, bytes, 150_000_000, <<0::256>>)

      Process.put(:chunks, [first])
      transport = %Transport{test_transport() | client: ChunkedClient}

      log =
        capture_log(fn ->
          assert {:error, :timeout} =
                   Intersection.find_intersection(transport, make_ref(), [point])
        end)

      assert log =~ "Find intersection response failed"
    end

    test "does not read when the deadline has passed" do
      {slot, bytes} = point = {100, :crypto.strong_rand_bytes(32)}
      reply = build_intersect_found_response(slot, bytes, 150_000_000, <<0::256>>)
      Process.put(:chunks, [reply])

      assert_timeout([point], System.monotonic_time(:millisecond) - 1)
      assert recv_timeouts() == []
    end

    # Each read gets some bytes before its timeout, so only the deadline can
    # stop the reads of a node that never completes its reply.
    test "does no more reads after the deadline when the reply is too slow" do
      {slot, bytes} = point = {100, :crypto.strong_rand_bytes(32)}
      reply = build_intersect_found_response(slot, bytes, 150_000_000, <<0::256>>)
      Process.put(:chunks, for(<<byte <- reply>>, do: <<byte>>))
      Process.put(:recv_sleep, 5)

      assert_timeout([point], System.monotonic_time(:millisecond) + 50)

      # 10 reads take 50 ms or more. A slow machine does fewer of them.
      timeouts = recv_timeouts()
      assert length(timeouts) <= 11
      assert Enum.all?(timeouts, &(&1 in 1..50))
    end

    defp assert_timeout(points, deadline) do
      transport = %Transport{test_transport() | client: ChunkedClient}

      log =
        capture_log(fn ->
          assert {:error, :timeout} =
                   Intersection.find_intersection_before(transport, make_ref(), points, deadline)
        end)

      assert log =~ "Find intersection response failed: :timeout"
    end

    defp recv_timeouts do
      receive do
        {:recv_timeout, timeout} -> [timeout | recv_timeouts()]
      after
        0 -> []
      end
    end

    test "returns an error when the node replies with another message" do
      payload = CBOR.encode([1])
      Process.put(:chunks, [<<0::32, 0, 5, byte_size(payload)::16, payload::binary>>])
      transport = %Transport{test_transport() | client: ChunkedClient}

      assert {:error, {:unexpected_message, %Xander.ChainSync.Response.AwaitReply{}}} =
               Intersection.find_intersection(transport, make_ref(), [{1, <<1::256>>}])
    end

    test "returns an error when the message can't be sent" do
      transport = %Transport{test_transport() | client: ClosedClient}

      assert {:error, :closed} =
               Intersection.find_intersection(transport, make_ref(), [{1, <<1::256>>}])
    end
  end

  describe "the limit on the size of a reply" do
    @too_large {:error, {:invalid_message, :message_too_large}}

    defp found_reply(slot, bytes),
      do: segment([5, [slot, bytes_tag(bytes)], [[200, bytes_tag(<<2::256>>)], 10]])

    defp not_found_reply, do: segment([6, [[200, bytes_tag(<<2::256>>)], 10]])
    defp bytes_tag(bytes), do: %CBOR.Tag{tag: :bytes, value: bytes}
    defp payload_size(reply), do: byte_size(reply) - 8

    defp chunked(reply, read_size) do
      chunks = for <<chunk::binary-size(^read_size) <- reply>>, do: chunk
      rest = rem(byte_size(reply), read_size)
      chunks ++ [binary_part(reply, byte_size(reply), -rest)]
    end

    defp with_reply(reply, read_size, fun) do
      Process.put(:chunks, chunked(reply, read_size))
      fun.(%Transport{test_transport() | client: ChunkedClient})
    end

    test "is for the reply with the tip" do
      reply = not_found_reply()
      size = payload_size(reply)

      for read_size <- [1, 9, 1_000] do
        find = fn limit ->
          with_reply(reply, read_size, fn transport ->
            Intersection.find_target(transport, make_ref(), nil, :mainnet, limit)
          end)
        end

        for limit <- [size, size + 1, :infinity] do
          assert {:ok, %IntersectionTarget{slot: 200}} = find.(limit)
        end

        assert find.(size - 1) == @too_large
      end
    end

    test "is for the reply to msgFindIntersect" do
      {slot, bytes} = point = {100, <<1::256>>}
      reply = found_reply(slot, bytes)
      size = payload_size(reply)

      for read_size <- [1, 9, 1_000] do
        find = fn limit ->
          with_reply(reply, read_size, fn transport ->
            deadline = Intersection.deadline()

            Intersection.find_intersection_before(
              transport,
              make_ref(),
              [point],
              deadline,
              limit
            )
          end)
        end

        for limit <- [size, size + 1, :infinity] do
          assert {:ok, %{point: %{slot_number: ^slot}}} = find.(limit)
        end

        assert find.(size - 1) == @too_large
      end
    end

    test "is not set by the functions without the argument" do
      {slot, bytes} = point = {100, <<1::256>>}

      assert {:ok, %IntersectionTarget{slot: 100}} =
               with_reply(large_reply([6]), 2_000_000, fn transport ->
                 Intersection.find_target(transport, make_ref(), nil)
               end)

      # find_intersection/3 and /4 use this function.
      assert {:ok, %{point: %{slot_number: ^slot}}} =
               with_reply(large_reply([5, [slot, bytes_tag(bytes)]]), 2_000_000, fn transport ->
                 deadline = Intersection.deadline()
                 Intersection.find_intersection_before(transport, make_ref(), [point], deadline)
               end)
    end

    # A valid reply of more than 1 MiB, in several segments. The hash of the tip is an
    # indefinite-length byte string that has empty chunks.
    defp large_reply(items) do
      items = Enum.map_join(items, &CBOR.encode/1)
      hash = <<0x5F, :binary.copy(<<0x40>>, 1_100_000)::binary, 0x58, 32, 1::256, 0xFF>>
      payload = <<0x9F, items::binary, 0x82, 0x82, 0x18, 100, hash::binary, 10, 0xFF>>

      payload
      |> chunked(60_000)
      |> Enum.map_join(&<<0::32, 0, 5, byte_size(&1)::16, &1::binary>>)
    end

    test "does not change the deadline" do
      now = System.monotonic_time(:millisecond)
      assert (Intersection.deadline() - now) in 10_000..15_000
    end

    test "does not change the other errors" do
      for reply <- [segment([99]), segment([1])] do
        capture_log(fn ->
          assert with_reply(reply, 1_000, fn transport ->
                   Intersection.find_target(transport, make_ref(), nil, :mainnet, 1_000)
                 end) == {:error, :error_finding_initial_intersection}
        end)
      end

      capture_log(fn ->
        Process.put(:chunks, [])
        transport = %Transport{test_transport() | client: ChunkedClient}

        assert Intersection.find_target(transport, make_ref(), nil, :mainnet, 1_000) ==
                 {:error, :error_finding_initial_intersection}
      end)
    end
  end
end

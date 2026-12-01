defmodule Xander.HandshakeTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Xander.CBOR
  alias Xander.Handshake
  alias Xander.Handshake.Response
  alias Xander.Query
  alias Xander.Transaction
  alias Xander.Transport

  # Serves the :chunks one by one, as separate socket reads, then times out.
  # Each read takes at least :recv_sleep milliseconds.
  defmodule ChunkedClient do
    def send(_socket, _data), do: Process.get(:send_result, :ok)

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

    def close(socket) do
      Kernel.send(self(), {:closed, socket})
      :ok
    end
  end

  @accept CBOR.encode([1, 32784, [2, false]])
  @query_reply CBOR.encode([3, %{32784 => [2, false]}])
  @refuse CBOR.encode([2, [2, 32784, "refused"]])

  defp transport do
    %Transport{
      type: :socket,
      client: ChunkedClient,
      setopts_module: :inet,
      path: {:local, "/tmp/test.socket"},
      port: 0,
      connect_opts: []
    }
  end

  defp segment(payload), do: <<0::32, 1::1, 0::15, byte_size(payload)::16, payload::binary>>

  defp propose(chunks) do
    Process.put(:chunks, chunks)
    Handshake.propose(transport(), make_ref(), "versions", 5_000)
  end

  test "returns the accepted version, also when the reply is split" do
    <<first::binary-size(3), second::binary-size(7), third::binary>> = segment(@accept)

    <<part::binary-size(4), rest::binary>> = @accept

    for chunks <- [[segment(@accept)], [first, second, third], [segment(part) <> segment(rest)]] do
      assert {:ok, %Response{version_number: 32784}} = propose(chunks)
    end
  end

  # Each read takes 20 ms or more, so it makes the time that is left at least 10
  # ms shorter, also when the machine is slow.
  test "shares one timeout between the reads" do
    Process.put(:recv_sleep, 20)
    <<first::binary-size(3), rest::binary>> = segment(@accept)
    assert {:ok, _} = propose([first, rest])
    assert_received {:recv_timeout, first_timeout}
    assert_received {:recv_timeout, second_timeout}
    assert first_timeout <= 5_000
    assert second_timeout <= first_timeout - 10
  end

  # A read with a timeout of 0 still returns the bytes that are there, so a node
  # that always has bytes ready could make the process read without an end.
  test "does not read after the timeout, also when more bytes are ready" do
    Process.put(:recv_sleep, 20)
    Process.put(:chunks, List.duplicate(segment(<<0x81>>), 200))
    assert {:error, :timeout} = Handshake.propose(transport(), make_ref(), "versions", 50)
    refute_received {:recv_timeout, 0}
    assert length(Process.get(:chunks)) >= 190
  end

  test "returns a refusal, and an error for each other reply" do
    assert {:refused, %Response{type: :refused}} = propose([segment(@refuse)])
    assert {:error, :trailing_bytes} = propose([segment(@accept <> <<0>>)])
    assert {:error, {:invalid_cbor, _}} = propose([segment(<<0xFF>>)])
    assert {:error, {:unexpected_message, {:versions, _}}} = propose([segment(@query_reply)])
    assert {:error, :timeout} = propose([binary_part(segment(@accept), 0, 10)])

    Process.put(:send_result, {:error, :closed})
    assert {:error, :closed} = propose([])
  end

  describe "the limit on the size of the reply" do
    @max_size 65_536

    # A refusal of exactly the given number of bytes.
    defp refusal(size) do
      head = <<0x82, 2, 0x83, 2, 0x19, 32784::16, 0x7A>>
      text_size = size - byte_size(head) - 4
      head <> <<text_size::32>> <> :binary.copy("x", text_size)
    end

    defp chunks(binary, size) when byte_size(binary) <= size, do: [binary]

    defp chunks(binary, size) do
      <<chunk::binary-size(^size), rest::binary>> = binary
      [chunk | chunks(rest, size)]
    end

    defp reads(payload, read_size) do
      bytes = payload |> chunks(12_288) |> Enum.map_join(&segment/1)
      chunks(bytes, read_size)
    end

    for read_size <- [100_000, 9_216, 64] do
      test "accepts a complete reply of 65,535 and 65,536 bytes, in reads of #{read_size}" do
        for size <- [@max_size - 1, @max_size] do
          assert byte_size(refusal(size)) == size

          assert {:refused, %Response{type: :refused}} =
                   propose(reads(refusal(size), unquote(read_size)))
        end
      end

      test "refuses a complete reply of 65,537 bytes, in reads of #{read_size}" do
        assert propose(reads(refusal(@max_size + 1), unquote(read_size))) ==
                 {:error, :message_too_large}
      end

      test "refuses an incomplete reply after 65,537 bytes, in reads of #{read_size}" do
        part = binary_part(refusal(100_000), 0, @max_size + 1)

        assert propose(reads(part, unquote(read_size))) == {:error, :message_too_large}
        assert Process.get(:chunks) == []
      end

      test "waits for the rest of a reply after 65,536 bytes, in reads of #{read_size}" do
        part = binary_part(refusal(100_000), 0, @max_size)
        assert propose(reads(part, unquote(read_size))) == {:error, :timeout}
      end
    end

    test "does not read more of a reply that is too large" do
      chunks = chunks(reads(refusal(200_000), 1_000_000) |> hd(), 9_216)
      assert propose(chunks) == {:error, :message_too_large}

      # The segments that have the first 73,728 bytes are in the first 9 reads.
      assert length(Process.get(:chunks)) == length(chunks) - 9
    end

    # Decoding gives another error for these payloads, or uses much memory.
    test "is checked before the reply is decoded" do
      for payload <- [
            :binary.copy(<<0xFF>>, @max_size + 1),
            @accept <> :binary.copy(<<0>>, @max_size),
            @query_reply <> :binary.copy(<<0>>, @max_size)
          ] do
        assert propose(reads(payload, 100_000)) == {:error, :message_too_large}
      end

      payload = :binary.copy(<<0xFF>>, @max_size)

      assert propose(reads(payload, 100_000)) ==
               {:error, {:invalid_cbor, :unexpected_break}}

      assert propose(reads(@accept <> :binary.copy(<<0>>, @max_size - byte_size(@accept)), 9_216)) ==
               {:error, :trailing_bytes}
    end

    test "does not count the multiplexer headers" do
      bytes = refusal(@max_size) |> chunks(1_000) |> Enum.map_join(&segment/1)
      assert byte_size(bytes) > @max_size
      assert {:refused, %Response{}} = propose([bytes])
    end

    test "makes Xander.Query and Xander.Transaction log, close the socket and try again" do
      for {module, data} <- [{Query, %Query{}}, {Transaction, %Transaction{}}] do
        Process.put(:chunks, reads(refusal(@max_size + 1), 9_216))
        socket = make_ref()
        data = %{data | transport: transport(), socket: socket, network: :preview}

        {result, log} = with_log(fn -> module.connected(:internal, :establish, data) end)

        assert {:next_state, :disconnected, %^module{}, [{:state_timeout, 5_000, :retry_connect}]} =
                 result

        assert log =~ "Error establishing connection :message_too_large"
        assert_received {:closed, ^socket}
      end
    end
  end

  for {name, reply} <- [
        refusal: @refuse,
        query_reply: @query_reply,
        trailing_byte: @accept <> <<0>>,
        invalid_cbor: <<0xFF>>,
        # A refusal with a URI that is not valid UTF-8.
        invalid_uri: <<0x82, 2, 0x83, 2, 0x19, 32784::16, 0xD8, 32, 0x61, 0xFF>>
      ] do
    test "Xander.Query closes the socket and tries again after a reply: #{name}" do
      Process.put(:chunks, [segment(unquote(reply))])
      socket = make_ref()
      data = %Query{transport: transport(), socket: socket, network: :preview}

      capture_log(fn ->
        assert {:next_state, :disconnected, %Query{}, [{:state_timeout, 5_000, :retry_connect}]} =
                 Query.connected(:internal, :establish, data)
      end)

      assert_received {:closed, ^socket}
    end

    test "Xander.Transaction closes the socket and tries again after a reply: #{name}" do
      Process.put(:chunks, [segment(unquote(reply))])
      socket = make_ref()
      data = %Transaction{transport: transport(), socket: socket, network: :preview}

      capture_log(fn ->
        assert {:next_state, :disconnected, %Transaction{socket: nil},
                [{:state_timeout, 5_000, :retry_connect}]} =
                 Transaction.connected(:internal, :establish, data)
      end)

      assert_received {:closed, ^socket}
    end
  end
end

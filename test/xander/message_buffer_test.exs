defmodule Xander.MessageBufferTest do
  use ExUnit.Case, async: true

  alias Xander.CBOR
  alias Xander.ChainSync.Response
  alias Xander.ChainSync.Response.{AwaitReply, RollBackward}
  alias Xander.MessageBuffer
  alias Xander.Transaction

  doctest Xander.MessageBuffer

  @await_reply CBOR.encode([1])

  defp segment(payload), do: <<0::32, 0::1, 5::15, byte_size(payload)::16>> <> payload

  defp roll_backward(slot) do
    point = [slot, %CBOR.Tag{tag: :bytes, value: :binary.copy(<<1>>, 32)}]
    tip = [[slot, %CBOR.Tag{tag: :bytes, value: :binary.copy(<<2>>, 32)}], 10]
    CBOR.encode([3, point, tip])
  end

  # The next message of ChainSync.
  defp next_message(buffer), do: MessageBuffer.next_message(buffer, &Response.decode_message/1)

  defp append_all(buffer, chunks), do: Enum.reduce(chunks, buffer, &MessageBuffer.append(&2, &1))

  test "an empty buffer has no message" do
    assert {:incomplete, %MessageBuffer{}} = next_message(MessageBuffer.new())
  end

  test "returns a message from a complete segment" do
    buffer = MessageBuffer.append(MessageBuffer.new(), segment(@await_reply))

    assert {:ok, %AwaitReply{}, buffer} = next_message(buffer)
    assert {:incomplete, _buffer} = next_message(buffer)
  end

  test "waits for the rest of a segment split across reads" do
    <<first::binary-size(3), second::binary-size(6), third::binary>> =
      segment(roll_backward(42))

    buffer = append_all(MessageBuffer.new(), [first, second])
    assert {:incomplete, buffer} = next_message(buffer)

    buffer = MessageBuffer.append(buffer, third)

    assert {:ok, %RollBackward{point: %{slot_number: 42}}, _buffer} =
             next_message(buffer)
  end

  test "joins a message split across segments" do
    <<first::binary-size(10), second::binary>> = roll_backward(7)

    buffer = MessageBuffer.append(MessageBuffer.new(), segment(first))
    assert {:incomplete, buffer} = next_message(buffer)

    buffer = MessageBuffer.append(buffer, segment(second))

    assert {:ok, %RollBackward{point: %{slot_number: 7}}, _buffer} =
             next_message(buffer)
  end

  test "returns each message of a read that holds several" do
    bytes =
      segment(@await_reply) <>
        segment(@await_reply <> roll_backward(1)) <> segment(roll_backward(2))

    buffer = MessageBuffer.append(MessageBuffer.new(), bytes)

    assert {:ok, %AwaitReply{}, buffer} = next_message(buffer)
    assert {:ok, %AwaitReply{}, buffer} = next_message(buffer)

    assert {:ok, %RollBackward{point: %{slot_number: 1}}, buffer} =
             next_message(buffer)

    assert {:ok, %RollBackward{point: %{slot_number: 2}}, buffer} =
             next_message(buffer)

    assert {:incomplete, %MessageBuffer{segments: <<>>, payload: <<>>}} =
             next_message(buffer)
  end

  test "returns an error, and not incomplete, for bytes that are invalid CBOR" do
    for payload <- [<<0x1C>>, <<0x82, 0x03, 0x1E>>, <<0xFF>>] do
      buffer = MessageBuffer.append(MessageBuffer.new(), segment(payload))
      assert {:error, {:invalid_cbor, _reason}} = next_message(buffer)
    end
  end

  test "is pending when it holds a part of a segment or of a message" do
    part_of_segment = binary_part(segment(@await_reply), 0, 5)
    refute MessageBuffer.pending?(MessageBuffer.new())
    assert MessageBuffer.pending?(MessageBuffer.append(MessageBuffer.new(), part_of_segment))
    assert MessageBuffer.pending?(MessageBuffer.append(MessageBuffer.new(), segment(<<0x82>>)))

    buffer = MessageBuffer.append(MessageBuffer.new(), segment(@await_reply))
    assert {:ok, %AwaitReply{}, buffer} = next_message(buffer)
    refute MessageBuffer.pending?(buffer)
  end

  test "returns an error for a complete message that can't be decoded" do
    ExUnit.CaptureLog.capture_log(fn ->
      buffer = MessageBuffer.append(MessageBuffer.new(), segment(CBOR.encode([99])))
      assert {:error, :unknown_response} = next_message(buffer)
    end)
  end

  describe "the decoder" do
    test "gets all the bytes of the payload, and the buffer keeps the rest that it returns" do
      buffer = append_all(MessageBuffer.new(), [segment("abc"), segment("def")])

      decoder = fn payload ->
        assert payload == "abcdef"
        {:ok, :message, "ef"}
      end

      assert {:ok, :message, buffer} = MessageBuffer.next_message(buffer, decoder)
      assert buffer == %MessageBuffer{segments: <<>>, payload: "ef"}
    end

    test "does not get the bytes of a segment that is not complete" do
      part = binary_part(segment("def"), 0, 9)
      buffer = append_all(MessageBuffer.new(), [segment("abc"), part])

      assert {:ok, "abc", buffer} = MessageBuffer.next_message(buffer, &{:ok, &1, ""})
      assert buffer == %MessageBuffer{segments: part, payload: <<>>}
      assert MessageBuffer.pending?(buffer)
    end

    test "is not called when there is no payload" do
      decoder = fn _payload -> flunk("the decoder was called") end

      for bytes <- [<<>>, binary_part(segment("abc"), 0, 9), segment(<<>>)] do
        buffer = MessageBuffer.append(MessageBuffer.new(), bytes)
        assert MessageBuffer.next_message(buffer, decoder) == {:incomplete, buffer}
      end
    end

    test "keeps all the bytes in the buffer when the message is incomplete" do
      buffer = MessageBuffer.append(MessageBuffer.new(), segment("abc"))
      decoder = fn "abc" -> {:error, :incomplete_cbor_data} end
      assert MessageBuffer.next_message(buffer, decoder) == {:incomplete, buffer}
    end

    test "gives its other errors to the caller" do
      buffer = MessageBuffer.append(MessageBuffer.new(), segment("abc"))
      decoder = fn "abc" -> {:error, {:any, "reason"}} end
      assert MessageBuffer.next_message(buffer, decoder) == {:error, {:any, "reason"}}
    end

    test "can be the one of a different mini-protocol" do
      decoder = &Transaction.Response.decode_payload/1
      bytes = segment(CBOR.encode([1]) <> CBOR.encode([2, "reason"])) <> segment(<<0x82>>)
      buffer = MessageBuffer.append(MessageBuffer.new(), bytes)

      assert {:ok, {:ok, :accepted}, buffer} = MessageBuffer.next_message(buffer, decoder)
      assert {:ok, {:rejected, "reason"}, buffer} = MessageBuffer.next_message(buffer, decoder)
      assert {:incomplete, buffer} = MessageBuffer.next_message(buffer, decoder)

      buffer = MessageBuffer.append(buffer, segment(<<0xFF>>))
      assert {:error, {:invalid_cbor, _}} = MessageBuffer.next_message(buffer, decoder)
    end
  end

  describe "the limit on the size of a message" do
    # A message of exactly the given number of bytes: a byte string with a length of
    # 4 bytes, so each size from 5 bytes is possible.
    defp message(size), do: <<0x5A, size - 5::32, 0::size(size - 5)-unit(8)>>

    # Returns the size of the message.
    defp decode_size(payload) do
      case CBOR.decode(payload) do
        {:ok, %CBOR.Tag{value: bytes}, rest} -> {:ok, byte_size(bytes) + 5, rest}
        {:error, :unexpected_end_of_input} -> {:error, :incomplete_cbor_data}
        {:error, reason} -> {:error, {:invalid_cbor, reason}}
      end
    end

    defp chunks(<<>>, _size), do: []
    defp chunks(binary, :all), do: [binary]

    defp chunks(binary, size) do
      size = min(size, byte_size(binary))
      <<chunk::binary-size(^size), rest::binary>> = binary
      [chunk | chunks(rest, size)]
    end

    defp segments(payload, size), do: payload |> chunks(size) |> Enum.map_join(&segment/1)

    # Takes the complete messages out of the buffer after each read. Returns their
    # sizes, and the error or :incomplete.
    defp take_all(buffer, reads, sizes \\ [])
    defp take_all(_buffer, [], sizes), do: {Enum.reverse(sizes), :incomplete}

    defp take_all(buffer, [bytes | reads], sizes) do
      case take(MessageBuffer.append(buffer, bytes), sizes) do
        {:incomplete, buffer, sizes} -> take_all(buffer, reads, sizes)
        {:error, reason, sizes} -> {Enum.reverse(sizes), reason}
      end
    end

    defp take(buffer, sizes) do
      case MessageBuffer.next_message(buffer, &decode_size/1) do
        {:ok, size, buffer} -> take(buffer, [size | sizes])
        {:incomplete, buffer} -> {:incomplete, buffer, sizes}
        {:error, reason} -> {:error, reason, sizes}
      end
    end

    # The sizes of the messages before the first one that is too large.
    defp expected(sizes, max_size) do
      case Enum.split_while(sizes, &(&1 <= max_size)) do
        {sizes, []} -> {sizes, :incomplete}
        {sizes, _} -> {sizes, :message_too_large}
      end
    end

    @max_size 20_000

    for {name, size} <- [below: @max_size - 1, at: @max_size, above: @max_size + 1],
        read_size <- [:all, 1, 9_216],
        segment_size <- [:all, 1_000, 12_288] do
      test "is for the message: #{name} the limit, reads #{read_size}, segments #{segment_size}" do
        reads =
          unquote(size)
          |> message()
          |> segments(unquote(segment_size))
          |> chunks(unquote(read_size))

        expected = expected([unquote(size)], @max_size)
        assert take_all(MessageBuffer.new(@max_size), reads) == expected
      end
    end

    test "is for one message, not for all the messages of the buffer" do
      sizes = [@max_size, 10_000, 5, @max_size - 1, @max_size]

      for segment_size <- [12_288, 60_000], read_size <- [:all, 9_216] do
        reads = sizes |> Enum.map_join(&message/1) |> segments(segment_size) |> chunks(read_size)
        assert take_all(MessageBuffer.new(@max_size), reads) == {sizes, :incomplete}
      end
    end

    test "does not count the part of a message that follows a complete one" do
      bytes = message(@max_size) <> binary_part(message(@max_size), 0, @max_size - 1)
      buffer = MessageBuffer.append(MessageBuffer.new(@max_size), segment(bytes))

      assert {:ok, @max_size, buffer} = MessageBuffer.next_message(buffer, &decode_size/1)
      assert MessageBuffer.next_message(buffer, &decode_size/1) == {:incomplete, buffer}
    end

    test "does not count the multiplexer headers" do
      reads = 100 |> message() |> segments(1) |> chunks(:all)
      assert take_all(MessageBuffer.new(100), reads) == {[100], :incomplete}
    end

    test "is exceeded by a message that follows valid ones" do
      for last <- [message(@max_size + 1), binary_part(message(50_000), 0, @max_size + 1)],
          read_size <- [:all, 1, 9_216] do
        bytes = Enum.map_join([100, @max_size], &message/1) <> last
        reads = bytes |> segments(12_288) |> chunks(read_size)

        assert take_all(MessageBuffer.new(@max_size), reads) ==
                 {[100, @max_size], :message_too_large}
      end
    end

    test "is exceeded by a complete message that other messages follow" do
      bytes = Enum.map_join([@max_size + 1, 5, 5], &message/1)
      reads = bytes |> segments(12_288) |> chunks(:all)
      assert take_all(MessageBuffer.new(@max_size), reads) == {[], :message_too_large}
    end

    # The decoder must not need the rest of a message that is too large.
    test "is checked as soon as the bytes of an incomplete message exceed it" do
      part = binary_part(message(1_000), 0, 100)

      buffer = MessageBuffer.append(MessageBuffer.new(100), segment(part))
      assert {:incomplete, buffer} = MessageBuffer.next_message(buffer, &decode_size/1)

      buffer = MessageBuffer.append(buffer, segment(<<0>>))

      assert MessageBuffer.next_message(buffer, &decode_size/1) ==
               {:error, :message_too_large}
    end

    test "is kept after each read and each message" do
      for max_size <- [1, 1_000, :infinity] do
        buffer = MessageBuffer.new(max_size)
        assert buffer.max_size == max_size

        buffer = append_all(buffer, [segment("ab"), <<0>>])
        assert buffer.max_size == max_size
        assert {:ok, :message, buffer} = MessageBuffer.next_message(buffer, &one_byte/1)
        assert buffer.max_size == max_size
        assert {:incomplete, buffer} = MessageBuffer.next_message(buffer, &more/1)
        assert buffer.max_size == max_size
      end
    end

    defp one_byte(<<_byte, rest::binary>>), do: {:ok, :message, rest}
    defp more(_payload), do: {:error, :incomplete_cbor_data}

    test "can be :infinity, which is also the one of new/0" do
      assert MessageBuffer.new() == MessageBuffer.new(:infinity)
      assert MessageBuffer.new() == %MessageBuffer{}

      for buffer <- [MessageBuffer.new(), MessageBuffer.new(:infinity)] do
        reads = 3_000_000 |> message() |> segments(65_535) |> chunks(:all)
        assert take_all(buffer, reads) == {[3_000_000], :incomplete}

        part = binary_part(message(3_000_000), 0, 2_999_999)
        assert take_all(buffer, [segments(part, 65_535)]) == {[], :incomplete}
      end
    end

    test "must be a positive integer or :infinity" do
      for max_size <- [0, -1, 1.5, "1", nil, :foo] do
        assert_raise FunctionClauseError, fn -> MessageBuffer.new(max_size) end
      end
    end

    test "does not change the error of the decoder, also for a message that is too large" do
      payload = :binary.copy(<<0xFF>>, 200)
      buffer = MessageBuffer.append(MessageBuffer.new(100), segment(payload))

      assert MessageBuffer.next_message(buffer, &decode_size/1) ==
               {:error, {:invalid_cbor, :unexpected_break}}

      for reason <- [:unknown_response, {:any, "reason"}] do
        assert MessageBuffer.next_message(buffer, fn _payload -> {:error, reason} end) ==
                 {:error, reason}
      end
    end

    test "does not change pending?/1" do
      refute MessageBuffer.pending?(MessageBuffer.new(1))
      assert MessageBuffer.pending?(MessageBuffer.append(MessageBuffer.new(1), <<0>>))
      assert MessageBuffer.pending?(MessageBuffer.append(MessageBuffer.new(1), segment("ab")))
    end

    # ExUnit seeds :rand with its own seed, so a failure can be repeated.
    test "gives the same result for each split of the bytes" do
      for _ <- 1..500 do
        max_size = 4 + :rand.uniform(300)
        sizes = for _ <- 1..:rand.uniform(6), do: 4 + :rand.uniform(div(max_size * 5, 4))
        payload = Enum.map_join(sizes, &message/1)
        expected = expected(sizes, max_size)

        assert take_all(MessageBuffer.new(max_size), [segment(payload)]) == expected

        for _ <- 1..4 do
          reads = payload |> random_chunks() |> Enum.map_join(&segment/1) |> random_chunks()
          assert take_all(MessageBuffer.new(max_size), reads) == expected
        end
      end
    end

    defp random_chunks(<<>>), do: []

    defp random_chunks(binary) do
      size = min(:rand.uniform(Enum.random([1, 10, 100, 1_000])), byte_size(binary))
      <<chunk::binary-size(^size), rest::binary>> = binary
      [chunk | random_chunks(rest)]
    end
  end
end

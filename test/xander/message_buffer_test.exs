defmodule Xander.MessageBufferTest do
  use ExUnit.Case, async: true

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
end

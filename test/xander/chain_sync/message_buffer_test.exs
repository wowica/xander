defmodule Xander.ChainSync.MessageBufferTest do
  use ExUnit.Case, async: true

  alias Xander.ChainSync.MessageBuffer
  alias Xander.ChainSync.Response.{AwaitReply, RollBackward}

  @await_reply CBOR.encode([1])

  defp segment(payload), do: <<0::32, 0::1, 5::15, byte_size(payload)::16>> <> payload

  defp roll_backward(slot) do
    point = [slot, %CBOR.Tag{tag: :bytes, value: :binary.copy(<<1>>, 32)}]
    tip = [[slot, %CBOR.Tag{tag: :bytes, value: :binary.copy(<<2>>, 32)}], 10]
    CBOR.encode([3, point, tip])
  end

  defp append_all(buffer, chunks), do: Enum.reduce(chunks, buffer, &MessageBuffer.append(&2, &1))

  test "an empty buffer has no message" do
    assert {:incomplete, %MessageBuffer{}} = MessageBuffer.next_message(MessageBuffer.new())
  end

  test "returns a message from a complete segment" do
    buffer = MessageBuffer.append(MessageBuffer.new(), segment(@await_reply))

    assert {:ok, %AwaitReply{}, buffer} = MessageBuffer.next_message(buffer)
    assert {:incomplete, _buffer} = MessageBuffer.next_message(buffer)
  end

  test "waits for the rest of a segment split across reads" do
    <<first::binary-size(3), second::binary-size(6), third::binary>> =
      segment(roll_backward(42))

    buffer = append_all(MessageBuffer.new(), [first, second])
    assert {:incomplete, buffer} = MessageBuffer.next_message(buffer)

    buffer = MessageBuffer.append(buffer, third)

    assert {:ok, %RollBackward{point: %{slot_number: 42}}, _buffer} =
             MessageBuffer.next_message(buffer)
  end

  test "joins a message split across segments" do
    <<first::binary-size(10), second::binary>> = roll_backward(7)

    buffer = MessageBuffer.append(MessageBuffer.new(), segment(first))
    assert {:incomplete, buffer} = MessageBuffer.next_message(buffer)

    buffer = MessageBuffer.append(buffer, segment(second))

    assert {:ok, %RollBackward{point: %{slot_number: 7}}, _buffer} =
             MessageBuffer.next_message(buffer)
  end

  test "returns each message of a read that holds several" do
    bytes =
      segment(@await_reply) <>
        segment(@await_reply <> roll_backward(1)) <> segment(roll_backward(2))

    buffer = MessageBuffer.append(MessageBuffer.new(), bytes)

    assert {:ok, %AwaitReply{}, buffer} = MessageBuffer.next_message(buffer)
    assert {:ok, %AwaitReply{}, buffer} = MessageBuffer.next_message(buffer)

    assert {:ok, %RollBackward{point: %{slot_number: 1}}, buffer} =
             MessageBuffer.next_message(buffer)

    assert {:ok, %RollBackward{point: %{slot_number: 2}}, buffer} =
             MessageBuffer.next_message(buffer)

    assert {:incomplete, %MessageBuffer{segments: <<>>, payload: <<>>}} =
             MessageBuffer.next_message(buffer)
  end

  test "returns an error for a complete message that can't be decoded" do
    ExUnit.CaptureLog.capture_log(fn ->
      buffer = MessageBuffer.append(MessageBuffer.new(), segment(CBOR.encode([99])))
      assert {:error, :unknown_response} = MessageBuffer.next_message(buffer)
    end)
  end
end

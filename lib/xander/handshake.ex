defmodule Xander.Handshake do
  @moduledoc """
  Makes the handshake with a Cardano node. The other mini-protocols can run on
  the connection after it.
  """

  alias Xander.Handshake.Response
  alias Xander.MessageBuffer
  alias Xander.Transport

  # The largest reply to the handshake, in bytes. Normally it has less than 1 kB, so
  # this leaves room for a long refusal text.
  @max_reply_size 65_536

  @doc """
  Sends the proposed versions (see `Xander.Handshake.Proposal`) and returns the
  reply of the node.

  Reads until the reply is complete, for at most `timeout` milliseconds.

  Returns `{:refused, response}` when the node refuses the versions, and
  `{:error, reason}` for each other reply that is not an accepted version. The
  reason is `:message_too_large` for a reply of more than #{@max_reply_size} bytes, which is
  not decoded.
  """
  @spec propose(Transport.t(), any(), binary(), non_neg_integer()) ::
          {:ok, struct()} | {:refused, struct()} | {:error, term()}
  def propose(%Transport{} = transport, socket, version_message, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    with :ok <- Transport.send(transport, socket, version_message) do
      recv_response(transport, socket, MessageBuffer.new(), deadline)
    end
  end

  # Nothing can follow the reply to the handshake, so the whole payload of the
  # buffer is the reply.
  defp recv_response(transport, socket, buffer, deadline) do
    with {:ok, bytes} <- recv_bytes(transport, socket, deadline) do
      buffer = MessageBuffer.append(buffer, bytes)

      case decode_response(buffer.payload) do
        {:error, :incomplete_cbor_data} -> recv_response(transport, socket, buffer, deadline)
        {:versions, versions} -> {:error, {:unexpected_message, {:versions, versions}}}
        result -> result
      end
    end
  end

  # The size is checked first, because decoding a message can use much more memory
  # than its size.
  defp decode_response(payload) when byte_size(payload) > @max_reply_size,
    do: {:error, :message_too_large}

  defp decode_response(payload), do: Response.validate_payload(payload)

  # A read with a timeout of 0 returns the bytes that are there, so there is no
  # read after the deadline.
  defp recv_bytes(transport, socket, deadline) do
    timeout = deadline - System.monotonic_time(:millisecond)

    if timeout > 0, do: Transport.recv(transport, socket, 0, timeout), else: {:error, :timeout}
  end
end

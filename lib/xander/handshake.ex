defmodule Xander.Handshake do
  @moduledoc """
  Makes the handshake with a Cardano node. The other mini-protocols can run on
  the connection after it.
  """

  alias Xander.Handshake.Response
  alias Xander.MessageBuffer
  alias Xander.Transport

  @doc """
  Sends the proposed versions (see `Xander.Handshake.Proposal`) and returns the
  reply of the node.

  Reads until the reply is complete, for at most `timeout` milliseconds.

  Returns `{:refused, response}` when the node refuses the versions, and
  `{:error, reason}` for each other reply that is not an accepted version.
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

      case Response.validate_payload(buffer.payload) do
        {:error, :incomplete_cbor_data} -> recv_response(transport, socket, buffer, deadline)
        {:versions, versions} -> {:error, {:unexpected_message, {:versions, versions}}}
        result -> result
      end
    end
  end

  # A read with a timeout of 0 returns the bytes that are there, so there is no
  # read after the deadline.
  defp recv_bytes(transport, socket, deadline) do
    timeout = deadline - System.monotonic_time(:millisecond)

    if timeout > 0, do: Transport.recv(transport, socket, 0, timeout), else: {:error, :timeout}
  end
end

defmodule Xander.ChainSync.MessageBuffer do
  @moduledoc """
  Buffers the bytes received from the node until they form complete
  ChainSync messages.

  The bytes read from a socket don't line up with ChainSync messages: a read
  can end in the middle of a multiplexer segment, a large block is split
  across several segments, and one read can hold more than one message (for
  example a msgAwaitReply followed by the msgRollForward that answers the
  same request). This buffer keeps whatever has not been decoded yet, so no
  bytes are lost between reads.

  Only the ChainSync mini-protocol runs on the connection once the handshake
  is done, so all segment payloads are treated as one ChainSync byte stream.
  """

  alias Xander.ChainSync.Response

  defstruct segments: <<>>, payload: <<>>

  @type t :: %__MODULE__{
          segments: binary(),
          payload: binary()
        }

  @doc """
  Returns an empty buffer.
  """
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Adds bytes received from the socket to the buffer.
  """
  @spec append(t(), binary()) :: t()
  def append(%__MODULE__{segments: segments, payload: payload}, bytes) when is_binary(bytes) do
    {segment_payloads, rest} = split_segments(segments <> bytes, [])
    %__MODULE__{segments: rest, payload: IO.iodata_to_binary([payload | segment_payloads])}
  end

  # Multiplexer segment: timestamp (32 bits), mode (1 bit), mini-protocol id
  # (15 bits), payload length (16 bits), then the payload.
  defp split_segments(
         <<_timestamp::32, _mode::1, _protocol_id::15, size::16, payload::binary-size(size),
           rest::binary>>,
         acc
       ) do
    split_segments(rest, [acc, payload])
  end

  defp split_segments(incomplete, acc), do: {acc, incomplete}

  @doc """
  Takes the next complete message out of the buffer.

  Returns `{:incomplete, buffer}` when more bytes are needed, and
  `{:error, reason}` when a complete message could not be decoded.
  """
  @spec next_message(t()) :: {:ok, struct(), t()} | {:incomplete, t()} | {:error, term()}
  def next_message(%__MODULE__{payload: <<>>} = buffer), do: {:incomplete, buffer}

  def next_message(%__MODULE__{payload: payload} = buffer) do
    case Response.decode_message(payload) do
      {:ok, message, rest} -> {:ok, message, %__MODULE__{buffer | payload: rest}}
      {:error, :incomplete_cbor_data} -> {:incomplete, buffer}
      {:error, reason} -> {:error, reason}
    end
  end
end

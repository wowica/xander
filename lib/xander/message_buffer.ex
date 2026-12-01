defmodule Xander.MessageBuffer do
  @moduledoc """
  Buffers the bytes received from the node until they form complete messages of
  a mini-protocol.

  The bytes read from a socket don't line up with messages: a read can end in the
  middle of a multiplexer segment, a large message (for example a block) is split
  across several segments, and one read can hold more than one message (for
  example a msgAwaitReply followed by the msgRollForward that answers the same
  request). This buffer keeps whatever has not been decoded yet, so no bytes are
  lost between reads.

  The buffer is the same for all the mini-protocols. The caller gives the decoder
  of its messages to `next_message/2`. After the handshake, only one mini-protocol
  runs on a connection, so all segment payloads are treated as one byte stream.
  """

  defstruct segments: <<>>, payload: <<>>

  @type t :: %__MODULE__{
          segments: binary(),
          payload: binary()
        }

  @typedoc """
  Decodes the first message of a payload, and returns it together with the bytes
  that follow it.

  Returns `{:error, :incomplete_cbor_data}` when more bytes are needed, and
  `{:error, reason}` when more bytes can't complete the message.
  """
  @type decoder(message) ::
          (payload :: binary() ->
             {:ok, message, rest :: binary()} | {:error, :incomplete_cbor_data | term()})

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
  Returns true when the buffer holds bytes that are not decoded yet.
  """
  @spec pending?(t()) :: boolean()
  def pending?(%__MODULE__{segments: segments, payload: payload}),
    do: segments != <<>> or payload != <<>>

  @doc """
  Takes the next complete message out of the buffer.

  Returns `{:incomplete, buffer}` when more bytes are needed, and the error of the
  decoder when the message is not valid.

  ## Examples

      iex> decoder = &Xander.Transaction.Response.decode_payload/1
      iex> buffer = Xander.MessageBuffer.new()
      iex> buffer = Xander.MessageBuffer.append(buffer, <<0::32, 6::16, 2::16, 0x81>>)
      iex> {:incomplete, buffer} = Xander.MessageBuffer.next_message(buffer, decoder)
      iex> buffer = Xander.MessageBuffer.append(buffer, <<0x01>>)
      iex> {:ok, message, buffer} = Xander.MessageBuffer.next_message(buffer, decoder)
      iex> {message, Xander.MessageBuffer.pending?(buffer)}
      {{:ok, :accepted}, false}

  """
  @spec next_message(t(), decoder(message)) ::
          {:ok, message, t()} | {:incomplete, t()} | {:error, term()}
        when message: term()
  def next_message(%__MODULE__{payload: <<>>} = buffer, _decoder), do: {:incomplete, buffer}

  def next_message(%__MODULE__{payload: payload} = buffer, decoder) do
    case decoder.(payload) do
      {:ok, message, rest} -> {:ok, message, %__MODULE__{buffer | payload: rest}}
      {:error, :incomplete_cbor_data} -> {:incomplete, buffer}
      {:error, reason} -> {:error, reason}
    end
  end
end

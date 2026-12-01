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

  A buffer can have a limit on the size of a message. The size of a message is the
  number of its own bytes, without the multiplexer headers. The limit does not
  depend on how the message is split across segments and reads, or on the messages
  that follow it, so the buffer can hold more bytes than the limit.
  """

  defstruct segments: <<>>, payload: <<>>, max_size: :infinity

  @typedoc """
  The limit on the size of a message in bytes.
  """
  @type max_size :: pos_integer() | :infinity

  @type t :: %__MODULE__{
          segments: binary(),
          payload: binary(),
          max_size: max_size()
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
  Returns an empty buffer. Its messages can have any size.
  """
  @spec new() :: t()
  def new, do: new(:infinity)

  @doc """
  Returns an empty buffer with a limit on the size of a message. A message of
  exactly `max_size` bytes is not too large.
  """
  @spec new(max_size()) :: t()
  def new(max_size) when max_size == :infinity or (is_integer(max_size) and max_size > 0),
    do: %__MODULE__{max_size: max_size}

  @doc """
  Adds bytes received from the socket to the buffer.
  """
  @spec append(t(), binary()) :: t()
  def append(%__MODULE__{segments: segments, payload: payload} = buffer, bytes)
      when is_binary(bytes) do
    {segment_payloads, rest} = split_segments(segments <> bytes, [])
    payload = IO.iodata_to_binary([payload | segment_payloads])
    %__MODULE__{buffer | segments: rest, payload: payload}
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

  Returns `{:error, :message_too_large}` when the message is larger than the limit
  of the buffer. When the decoder gives an error for a message, that error is
  returned, also when the message is too large.

  ## Examples

      iex> decoder = &Xander.Transaction.Response.decode_payload/1
      iex> buffer = Xander.MessageBuffer.new()
      iex> buffer = Xander.MessageBuffer.append(buffer, <<0::32, 6::16, 2::16, 0x81>>)
      iex> {:incomplete, buffer} = Xander.MessageBuffer.next_message(buffer, decoder)
      iex> buffer = Xander.MessageBuffer.append(buffer, <<0x01>>)
      iex> {:ok, message, buffer} = Xander.MessageBuffer.next_message(buffer, decoder)
      iex> {message, Xander.MessageBuffer.pending?(buffer)}
      {{:ok, :accepted}, false}

      iex> decoder = &Xander.Transaction.Response.decode_payload/1
      iex> buffer = Xander.MessageBuffer.new(1)
      iex> buffer = Xander.MessageBuffer.append(buffer, <<0::32, 6::16, 2::16, 0x81, 0x01>>)
      iex> Xander.MessageBuffer.next_message(buffer, decoder)
      {:error, :message_too_large}

  """
  @spec next_message(t(), decoder(message)) ::
          {:ok, message, t()} | {:incomplete, t()} | {:error, :message_too_large | term()}
        when message: term()
  def next_message(%__MODULE__{payload: <<>>} = buffer, _decoder), do: {:incomplete, buffer}

  def next_message(%__MODULE__{payload: payload} = buffer, decoder) do
    case decoder.(payload) do
      {:ok, message, rest} ->
        if too_large?(buffer, byte_size(payload) - byte_size(rest)),
          do: {:error, :message_too_large},
          else: {:ok, message, %__MODULE__{buffer | payload: rest}}

      # All the bytes are of one message, because it is not complete.
      {:error, :incomplete_cbor_data} ->
        if too_large?(buffer, byte_size(payload)),
          do: {:error, :message_too_large},
          else: {:incomplete, buffer}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp too_large?(%__MODULE__{max_size: :infinity}, _size), do: false
  defp too_large?(%__MODULE__{max_size: max_size}, size), do: size > max_size
end

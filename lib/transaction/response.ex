defmodule Xander.Transaction.Response do
  @moduledoc """
  Parses the response from a transaction. Accepts CBOR encoded responses.
  """

  @type error_reason ::
          :incomplete_cbor_data
          | {:invalid_cbor, Xander.CBOR.error()}
          | :unknown_response
          | :trailing_bytes
          | :invalid_format
          | :invalid_input
          | :disconnected

  @type t :: {:ok, :accepted} | {:rejected, any()} | {:error, error_reason}

  @doc """
  Parses the response from a transaction. Accepts CBOR encoded responses.

  ## Examples

      # Transaction accepted
      iex> binary = Xander.Util.plex_encode(CBOR.encode([1]))
      iex> Xander.Transaction.Response.parse_response(binary)
      {:ok, :accepted}

      # Transaction rejected with reason
      iex> tag = %CBOR.Tag{tag: :bytes, value: "invalid tx"}
      iex> binary = Xander.Util.plex_encode(CBOR.encode([2, tag]))
      iex> Xander.Transaction.Response.parse_response(binary)
      {:rejected, %CBOR.Tag{tag: :bytes, value: "invalid tx"}}

      # Disconnected from node
      iex> binary = Xander.Util.plex_encode(CBOR.encode([3]))
      iex> Xander.Transaction.Response.parse_response(binary)
      {:error, :disconnected}

      # Error handling invalid CBOR
      iex> Xander.Transaction.Response.parse_response(<<0, 1, 2, 3>>)
      {:error, :invalid_format}

      # Error handling nil input
      iex> Xander.Transaction.Response.parse_response(nil)
      {:error, :invalid_input}
  """
  @spec parse_response(binary() | nil) :: t()
  def parse_response(cbor_response) do
    with {:ok, %{payload: payload}} <- Xander.Util.plex(cbor_response) do
      case decode_payload(payload) do
        {:ok, response, <<>>} -> response
        {:ok, _response, _rest} -> {:error, :trailing_bytes}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc """
  Decodes the first response of a payload, without the multiplexer header.
  Returns it together with the bytes that follow it.

  Returns `{:error, :incomplete_cbor_data}` when the payload does not hold the
  complete response yet. After each other error, more bytes can't complete it.

  ## Examples

      iex> Xander.Transaction.Response.decode_payload(CBOR.encode([1]) <> "rest")
      {:ok, {:ok, :accepted}, "rest"}

      iex> Xander.Transaction.Response.decode_payload(CBOR.encode([2, "invalid tx"]))
      {:ok, {:rejected, "invalid tx"}, ""}

      iex> Xander.Transaction.Response.decode_payload(<<0x82, 0x02>>)
      {:error, :incomplete_cbor_data}

      iex> Xander.Transaction.Response.decode_payload(<<0x82, 0xFF>>)
      {:error, {:invalid_cbor, :unexpected_break}}

      iex> Xander.Transaction.Response.decode_payload(CBOR.encode([9]))
      {:error, :unknown_response}

  """
  @spec decode_payload(binary()) ::
          {:ok, {:ok, :accepted} | {:rejected, any()}, binary()} | {:error, error_reason()}
  def decode_payload(payload) do
    # The cbor package gives the same errors for incomplete and invalid bytes.
    case Xander.CBOR.decode(payload) do
      {:ok, [1], rest} -> {:ok, {:ok, :accepted}, rest}
      {:ok, [2, reason], rest} -> {:ok, {:rejected, to_cbor_package(reason)}, rest}
      {:ok, [3], _rest} -> {:error, :disconnected}
      {:ok, _response, _rest} -> {:error, :unknown_response}
      {:error, :unexpected_end_of_input} -> {:error, :incomplete_cbor_data}
      {:error, reason} -> {:error, {:invalid_cbor, reason}}
    end
  end

  # The clients get the reason of a rejection with the structs of the cbor package.
  defp to_cbor_package(%Xander.CBOR.Tag{tag: tag, value: value}),
    do: %CBOR.Tag{tag: tag, value: to_cbor_package(value)}

  defp to_cbor_package(list) when is_list(list), do: Enum.map(list, &to_cbor_package/1)

  defp to_cbor_package(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {key, value} -> {to_cbor_package(key), to_cbor_package(value)} end)

  defp to_cbor_package(value), do: value
end

defmodule Xander.Address do
  @moduledoc """
  Encodes raw Cardano address bytes into their human readable form.

  Shelley addresses are encoded as Bech32 (CIP-19), using the `addr` and
  `stake` prefixes on mainnet and `addr_test` and `stake_test` on the test
  networks (CIP-5). Byron addresses are encoded as Base58.
  """

  import Bitwise

  @bech32_charset ~c"qpzry9x8gf2tvdw0s3jn54khce6mua7l"
  @bech32_generator [0x3B6A57B2, 0x26508E6D, 0x1EA119FA, 0x3D4233DD, 0x2A1462B3]
  @base58_alphabet ~c"123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"

  # Address types are the 4 most significant bits of the header byte (CIP-19).
  @byron_type 0b1000
  @reward_types [0b1110, 0b1111]
  @mainnet_id 1

  @doc """
  Returns the human readable form of the given raw address bytes.

  ## Examples

  Using the test vectors from CIP-19:

      iex> "619493315cd92eb5d8c4304e67b7e16ae36d61d34502694657811a2c8e"
      ...> |> Base.decode16!(case: :lower)
      ...> |> Xander.Address.encode()
      "addr1vx2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzers66hrl8"

      iex> "609493315cd92eb5d8c4304e67b7e16ae36d61d34502694657811a2c8e"
      ...> |> Base.decode16!(case: :lower)
      ...> |> Xander.Address.encode()
      "addr_test1vz2fxv2umyhttkxyxp8x0dlpdt3k6cwng5pxj3jhsydzerspjrlsz"

      iex> "e1337b62cfff6403a06a3acbc34f8c46003c69fe79a3628cefa9c47251"
      ...> |> Base.decode16!(case: :lower)
      ...> |> Xander.Address.encode()
      "stake1uyehkck0lajq8gr28t9uxnuvgcqrc6070x3k9r8048z8y5gh6ffgw"

      iex> "82d818582183581cba970ad36654d8dd8f74274b733452ddeab9a62a397746be3c42ccdda0001a9026da5b"
      ...> |> Base.decode16!(case: :lower)
      ...> |> Xander.Address.encode()
      "Ae2tdPwUPEZFRbyhz3cpfC2CumGzNkFBN2L42rcUc2yjQpEkxDbkPodpMAi"

  """
  @spec encode(binary()) :: String.t()
  def encode(<<type::4, _network::4, _::binary>> = bytes) when type == @byron_type do
    base58_encode(bytes)
  end

  def encode(<<type::4, network::4, _::binary>> = bytes) do
    bech32_encode(prefix(type, network), bytes)
  end

  defp prefix(type, @mainnet_id) when type in @reward_types, do: "stake"
  defp prefix(type, _network) when type in @reward_types, do: "stake_test"
  defp prefix(_type, @mainnet_id), do: "addr"
  defp prefix(_type, _network), do: "addr_test"

  @doc """
  Encodes binary data as a Bech32 string with the given human readable part.

  Cardano addresses are longer than the 90 characters limit of BIP-173, so
  no length limit is enforced.

  ## Examples

      iex> Xander.Address.bech32_encode("stake", <<0xE1, 0x33, 0x7B>>)
      "stake1uyehk7wvgj0"

  """
  @spec bech32_encode(String.t(), binary()) :: String.t()
  def bech32_encode(hrp, data) when is_binary(hrp) and is_binary(data) do
    values = to_5bit_groups(data)
    checksum = bech32_checksum(hrp, values)

    encoded =
      (values ++ checksum)
      |> Enum.map(&Enum.at(@bech32_charset, &1))
      |> List.to_string()

    hrp <> "1" <> encoded
  end

  defp to_5bit_groups(data) do
    padding = rem(5 - rem(bit_size(data), 5), 5)
    padded = <<data::bitstring, 0::size(padding)>>
    for <<group::5 <- padded>>, do: group
  end

  defp bech32_checksum(hrp, values) do
    polymod = bxor(bech32_polymod(hrp_expand(hrp) ++ values ++ [0, 0, 0, 0, 0, 0]), 1)
    for i <- 0..5, do: band(bsr(polymod, 5 * (5 - i)), 31)
  end

  defp hrp_expand(hrp) do
    chars = String.to_charlist(hrp)
    Enum.map(chars, &bsr(&1, 5)) ++ [0] ++ Enum.map(chars, &band(&1, 31))
  end

  defp bech32_polymod(values) do
    Enum.reduce(values, 1, fn value, chk ->
      top = bsr(chk, 25)
      chk = bxor(bsl(band(chk, 0x1FFFFFF), 5), value)

      @bech32_generator
      |> Enum.with_index()
      |> Enum.reduce(chk, fn {generator, i}, acc ->
        if band(bsr(top, i), 1) == 1, do: bxor(acc, generator), else: acc
      end)
    end)
  end

  @doc """
  Encodes binary data as a Base58 string, using the Bitcoin alphabet.

  ## Examples

      iex> Xander.Address.base58_encode(<<0, 0, 1>>)
      "112"

  """
  @spec base58_encode(binary()) :: String.t()
  def base58_encode(data) when is_binary(data) do
    leading_zeros = count_leading_zeros(data, 0)
    number = :binary.decode_unsigned(data)

    String.duplicate("1", leading_zeros) <> base58_digits(number, [])
  end

  defp count_leading_zeros(<<0, rest::binary>>, count), do: count_leading_zeros(rest, count + 1)
  defp count_leading_zeros(_data, count), do: count

  defp base58_digits(0, acc), do: List.to_string(acc)

  defp base58_digits(number, acc) do
    base58_digits(div(number, 58), [Enum.at(@base58_alphabet, rem(number, 58)) | acc])
  end
end

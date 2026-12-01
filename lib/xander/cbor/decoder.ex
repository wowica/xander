defmodule Xander.CBOR.Decoder do
  @moduledoc false

  # Decodes CBOR data items as specified by RFC 8949. Use `Xander.CBOR.decode/2`.
  #
  # Errors are thrown from wherever they are detected and caught in decode/2,
  # which keeps the recursive descent free of error tuple plumbing.

  alias Xander.CBOR.Tag

  @break 0xFF

  # The largest bignum that is decoded, in bytes. The runtime can't represent an
  # integer above about 512 kB and raises. A block on Cardano has at most about
  # 90 kB, so this is larger than any bignum in it.
  @max_bignum_size 131_072

  <<two_pow_minus_24::float-64>> = <<0::1, 1023 - 24::11, 0::52>>
  @two_pow_minus_24 two_pow_minus_24

  @spec decode(binary(), keyword()) :: {:ok, term(), binary()} | {:error, Xander.CBOR.error()}
  def decode(binary, opts) when is_binary(binary) do
    strict? = Keyword.validate!(opts, strict: false)[:strict] == true
    {value, rest} = item(binary, strict?)
    {:ok, value, rest}
  catch
    {__MODULE__, reason} -> {:error, reason}
  end

  def decode(_value, _opts), do: {:error, :invalid_input}

  @spec fail(Xander.CBOR.error()) :: no_return()
  defp fail(reason), do: throw({__MODULE__, reason})

  # Major type 7: simple values and floats (RFC 8949 §3.3). The argument is
  # not an integer for these, so they are matched before the other types.
  defp item(<<0xF4, rest::binary>>, _strict?), do: {false, rest}
  defp item(<<0xF5, rest::binary>>, _strict?), do: {true, rest}
  defp item(<<0xF6, rest::binary>>, _strict?), do: {nil, rest}
  defp item(<<0xF7, rest::binary>>, _strict?), do: {:__undefined__, rest}
  defp item(<<0xF9, half::binary-size(2), rest::binary>>, _strict?), do: {half(half), rest}
  defp item(<<0xFA, single::binary-size(4), rest::binary>>, _strict?), do: {single(single), rest}
  defp item(<<0xFB, double::binary-size(8), rest::binary>>, _strict?), do: {double(double), rest}

  defp item(<<7::3, value::5, rest::binary>>, _strict?) when value < 20,
    do: {%Tag{tag: :simple, value: value}, rest}

  # Two-byte simple values below 32 are not well-formed (RFC 8949 §3.3).
  defp item(<<0xF8, value, rest::binary>>, _strict?) when value >= 32,
    do: {%Tag{tag: :simple, value: value}, rest}

  defp item(<<0xF8, _value, _rest::binary>>, _strict?), do: fail(:invalid_simple_value)

  # A break is only valid where indefinite_* expects one.
  defp item(<<@break, _rest::binary>>, _strict?), do: fail(:unexpected_break)

  # Major types 0 to 6: the additional information is the argument itself
  # (below 24) or the size of the argument that follows it (24 to 27).
  defp item(<<mt::3, ai::5, rest::binary>>, strict?) when ai < 24 and mt < 7,
    do: data(mt, ai, rest, strict?)

  defp item(<<mt::3, 24::5, arg::8, rest::binary>>, strict?) when mt < 7,
    do: data(mt, arg, rest, strict?)

  defp item(<<mt::3, 25::5, arg::16, rest::binary>>, strict?) when mt < 7,
    do: data(mt, arg, rest, strict?)

  defp item(<<mt::3, 26::5, arg::32, rest::binary>>, strict?) when mt < 7,
    do: data(mt, arg, rest, strict?)

  defp item(<<mt::3, 27::5, arg::64, rest::binary>>, strict?) when mt < 7,
    do: data(mt, arg, rest, strict?)

  defp item(<<mt::3, 31::5, rest::binary>>, strict?) when mt in 2..5,
    do: indefinite(mt, rest, strict?)

  defp item(<<_mt::3, ai::5, _rest::binary>>, _strict?) when ai in 28..30,
    do: fail(:reserved_additional_information)

  # Additional information 31 with major type 0, 1 or 6.
  defp item(<<_mt::3, 31::5, _rest::binary>>, _strict?), do: fail(:invalid_indefinite_length)

  # Empty input or a head that is cut short.
  defp item(_binary, _strict?), do: fail(:unexpected_end_of_input)

  defp data(0, value, rest, _strict?), do: {value, rest}
  defp data(1, value, rest, _strict?), do: {-1 - value, rest}

  defp data(2, length, rest, _strict?) do
    case rest do
      <<bytes::binary-size(^length), rest::binary>> -> {%Tag{tag: :bytes, value: bytes}, rest}
      _ -> fail(:unexpected_end_of_input)
    end
  end

  defp data(3, length, rest, strict?) do
    case rest do
      <<text::binary-size(^length), rest::binary>> -> {text(text, strict?), rest}
      _ -> fail(:unexpected_end_of_input)
    end
  end

  defp data(4, length, rest, strict?), do: array(length, rest, strict?, [])
  defp data(5, length, rest, strict?), do: map(length, rest, strict?, [], 0)

  defp data(6, number, rest, strict?) do
    {content, rest} = item(rest, strict?)
    {tag(number, content, strict?), rest}
  end

  defp text(text, true = _strict?) do
    if String.valid?(text), do: text, else: fail(:invalid_utf8)
  end

  defp text(text, false = _strict?), do: text

  defp array(0, rest, _strict?, acc), do: {:lists.reverse(acc), rest}

  defp array(length, binary, strict?, acc) do
    {value, rest} = item(binary, strict?)
    array(length - 1, rest, strict?, [value | acc])
  end

  defp map(0, rest, strict?, acc, count), do: {to_map(acc, count, strict?), rest}

  defp map(length, binary, strict?, acc, count) do
    {key, rest} = item(binary, strict?)
    {value, rest} = item(rest, strict?)
    map(length - 1, rest, strict?, [{key, value} | acc], count + 1)
  end

  # Duplicate keys: the last entry wins, unless decoding in strict mode
  # (RFC 8949 §5.6 asks generic decoders to document this choice).
  defp to_map(reversed_pairs, count, strict?) do
    map = :maps.from_list(:lists.reverse(reversed_pairs))

    if strict? and map_size(map) != count do
      fail(:duplicate_map_key)
    else
      map
    end
  end

  # Indefinite-length items (RFC 8949 §3.2).
  defp indefinite(2, rest, strict?) do
    {bytes, rest} = chunks(2, rest, strict?, [])
    {%Tag{tag: :bytes, value: bytes}, rest}
  end

  defp indefinite(3, rest, strict?), do: chunks(3, rest, strict?, [])
  defp indefinite(4, rest, strict?), do: indefinite_array(rest, strict?, [])
  defp indefinite(5, rest, strict?), do: indefinite_map(rest, strict?, [], 0)

  # Indefinite-length strings are a series of definite-length strings of the
  # same major type, terminated by a break (RFC 8949 §3.2.3).
  defp chunks(_mt, <<@break, rest::binary>>, _strict?, acc),
    do: {IO.iodata_to_binary(:lists.reverse(acc)), rest}

  defp chunks(mt, <<chunk_mt::3, _ai::5, _::binary>> = binary, strict?, acc)
       when chunk_mt == mt do
    {length, rest} = chunk_length(binary)

    case rest do
      <<chunk::binary-size(^length), rest::binary>> ->
        chunk = if mt == 3, do: text(chunk, strict?), else: chunk
        chunks(mt, rest, strict?, [chunk | acc])

      _ ->
        fail(:unexpected_end_of_input)
    end
  end

  defp chunks(_mt, <<>>, _strict?, _acc), do: fail(:unexpected_end_of_input)
  defp chunks(_mt, _binary, _strict?, _acc), do: fail(:invalid_indefinite_string_chunk)

  defp chunk_length(<<_mt::3, ai::5, rest::binary>>) when ai < 24, do: {ai, rest}
  defp chunk_length(<<_mt::3, 24::5, length::8, rest::binary>>), do: {length, rest}
  defp chunk_length(<<_mt::3, 25::5, length::16, rest::binary>>), do: {length, rest}
  defp chunk_length(<<_mt::3, 26::5, length::32, rest::binary>>), do: {length, rest}
  defp chunk_length(<<_mt::3, 27::5, length::64, rest::binary>>), do: {length, rest}

  defp chunk_length(<<_mt::3, ai::5, _rest::binary>>) when ai in 28..30,
    do: fail(:reserved_additional_information)

  # Chunks must not be indefinite-length strings themselves.
  defp chunk_length(<<_mt::3, 31::5, _rest::binary>>), do: fail(:invalid_indefinite_string_chunk)
  defp chunk_length(_binary), do: fail(:unexpected_end_of_input)

  defp indefinite_array(<<@break, rest::binary>>, _strict?, acc), do: {:lists.reverse(acc), rest}

  defp indefinite_array(binary, strict?, acc) do
    {value, rest} = item(binary, strict?)
    indefinite_array(rest, strict?, [value | acc])
  end

  defp indefinite_map(<<@break, rest::binary>>, strict?, acc, count),
    do: {to_map(acc, count, strict?), rest}

  defp indefinite_map(binary, strict?, acc, count) do
    {key, rest} = item(binary, strict?)
    # A break in place of the value is caught by item/2.
    {value, rest} = item(rest, strict?)
    indefinite_map(rest, strict?, [{key, value} | acc], count + 1)
  end

  # Tags with a native Elixir representation (RFC 8949 §3.4). Content that is
  # not valid for the tag is kept as a %Tag{}, or rejected in strict mode.
  defp tag(number, %Tag{tag: :bytes, value: bytes}, _strict?)
       when number in [2, 3] and byte_size(bytes) > @max_bignum_size,
       do: fail(:bignum_too_large)

  defp tag(2, %Tag{tag: :bytes, value: bytes}, _strict?), do: :binary.decode_unsigned(bytes)
  defp tag(3, %Tag{tag: :bytes, value: bytes}, _strict?), do: -1 - :binary.decode_unsigned(bytes)

  defp tag(0, text, strict?) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, datetime, _utc_offset} -> datetime
      {:error, _reason} -> invalid_tag(0, text, strict?)
    end
  end

  # URI.new/1 raises for text that is not valid UTF-8, and that is only checked
  # before this in strict mode.
  defp tag(32, text, strict?) when is_binary(text) do
    with true <- String.valid?(text),
         {:ok, uri} <- URI.new(text) do
      uri
    else
      _ -> invalid_tag(32, text, strict?)
    end
  end

  defp tag(number, content, false = _strict?), do: %Tag{tag: number, value: content}

  defp tag(number, content, true = _strict?) do
    if valid_tag_content?(number, content) do
      %Tag{tag: number, value: content}
    else
      fail({:invalid_tag_content, number})
    end
  end

  defp invalid_tag(number, content, false = _strict?), do: %Tag{tag: number, value: content}
  defp invalid_tag(number, _content, true = _strict?), do: fail({:invalid_tag_content, number})

  # Tag content validity for the tags defined in RFC 8949 §3.4. Valid content
  # for tags 0, 2, 3 and 32 has already been converted by tag/3.
  defp valid_tag_content?(number, _content) when number in [0, 2, 3, 32], do: false

  defp valid_tag_content?(1, content),
    do: is_integer(content) or is_float(content) or match?(%Tag{tag: :float}, content)

  defp valid_tag_content?(number, [exponent, mantissa]) when number in [4, 5],
    do: is_integer(exponent) and is_integer(mantissa)

  defp valid_tag_content?(number, _content) when number in [4, 5], do: false

  defp valid_tag_content?(24, %Tag{tag: :bytes, value: bytes}),
    do: match?({:ok, _value, <<>>}, decode(bytes, []))

  defp valid_tag_content?(24, _content), do: false

  defp valid_tag_content?(33, text) when is_binary(text) do
    case Base.url_decode64(text, padding: false) do
      {:ok, data} -> Base.url_encode64(data, padding: false) == text
      :error -> false
    end
  end

  defp valid_tag_content?(34, text) when is_binary(text) do
    case Base.decode64(text) do
      {:ok, data} -> Base.encode64(data) == text
      :error -> false
    end
  end

  defp valid_tag_content?(number, content) when number in [33, 34, 36], do: is_binary(content)
  defp valid_tag_content?(_number, _content), do: true

  # Floating-point values (RFC 8949 §3.3 and Appendix D).
  defp half(<<sign::1, 31::5, 0::10>>), do: infinity(sign)
  defp half(<<_sign::1, 31::5, _mantissa::10>>), do: nan()
  defp half(<<sign::1, 0::5, 0::10>>), do: zero(sign)
  defp half(<<0::1, 0::5, mantissa::10>>), do: mantissa * @two_pow_minus_24
  defp half(<<1::1, 0::5, mantissa::10>>), do: -(mantissa * @two_pow_minus_24)

  defp half(<<sign::1, exponent::5, mantissa::10>>) do
    <<value::float-64>> = <<sign::1, exponent - 15 + 1023::11, mantissa::10, 0::42>>
    value
  end

  defp single(<<sign::1, 255::8, 0::23>>), do: infinity(sign)
  defp single(<<_sign::1, 255::8, _mantissa::23>>), do: nan()
  defp single(<<value::float-32>>), do: value

  defp double(<<sign::1, 2047::11, 0::52>>), do: infinity(sign)
  defp double(<<_sign::1, 2047::11, _mantissa::52>>), do: nan()
  defp double(<<value::float-64>>), do: value

  defp zero(sign) do
    <<value::float-64>> = <<sign::1, 0::63>>
    value
  end

  defp infinity(0), do: %Tag{tag: :float, value: :inf}
  defp infinity(1), do: %Tag{tag: :float, value: :"-inf"}
  defp nan, do: %Tag{tag: :float, value: :nan}
end

defmodule Xander.CBOR.Decoder do
  @moduledoc false

  # Decodes CBOR data items as specified by RFC 8949. Use `Xander.CBOR.decode/2`.
  #
  # Errors are thrown from wherever they are detected and caught in decode/2,
  # which keeps the recursive descent free of error tuple plumbing.

  import Bitwise, only: [&&&: 2]

  alias Xander.CBOR.Tag

  @compile {:inline, nest: 1, strict?: 1}

  @break 0xFF

  # The largest bignum that is decoded, in bytes. The runtime can't represent an
  # integer above about 512 kB and raises. A block on Cardano has at most about
  # 90 kB, so this is larger than any bignum in it.
  @max_bignum_size 131_072

  # The deepest nesting of arrays, maps and tags that is decoded, because each
  # level uses stack memory. An array, map or tag takes at least one byte, so this
  # is also more than any block has.
  @max_depth 131_072

  # The years that DateTime.from_iso8601/1 and DateTime.to_iso8601/1 both support.
  @datetime_years -9999..9999

  <<two_pow_minus_24::float-64>> = <<0::1, 1023 - 24::11, 0::52>>
  @two_pow_minus_24 two_pow_minus_24

  @spec decode(binary(), keyword()) :: {:ok, term(), binary()} | {:error, Xander.CBOR.error()}
  def decode(binary, opts) when is_binary(binary) do
    strict? = Keyword.validate!(opts, strict: false)[:strict] == true
    {value, rest} = item(binary, state(strict?))
    {:ok, value, rest}
  catch
    {__MODULE__, reason} -> {:error, reason}
  end

  def decode(_value, _opts), do: {:error, :invalid_input}

  @spec fail(Xander.CBOR.error()) :: no_return()
  defp fail(reason), do: throw({__MODULE__, reason})

  # The state argument of the functions below holds whether the mode is strict in
  # its lowest bit, and the number of levels that arrays, maps and tags may still
  # nest in the others. It is one argument because it is on the stack for each level,
  # and with one more there, nested input takes up to 2.7 times as long.
  defp state(strict?), do: @max_depth * 2 + if(strict?, do: 1, else: 0)

  defguardp is_strict(state) when (state &&& 1) == 1
  defguardp is_too_deep(state) when state < 2

  defp nest(state), do: state - 2
  defp strict?(state), do: is_strict(state)

  # Major type 7: simple values and floats (RFC 8949 §3.3). The argument is
  # not an integer for these, so they are matched before the other types.
  defp item(<<0xF4, rest::binary>>, _state), do: {false, rest}
  defp item(<<0xF5, rest::binary>>, _state), do: {true, rest}
  defp item(<<0xF6, rest::binary>>, _state), do: {nil, rest}
  defp item(<<0xF7, rest::binary>>, _state), do: {:__undefined__, rest}

  defp item(<<0xF9, half::binary-size(2), rest::binary>>, _state),
    do: {half(half), rest}

  defp item(<<0xFA, single::binary-size(4), rest::binary>>, _state),
    do: {single(single), rest}

  defp item(<<0xFB, double::binary-size(8), rest::binary>>, _state),
    do: {double(double), rest}

  defp item(<<7::3, value::5, rest::binary>>, _state) when value < 20,
    do: {%Tag{tag: :simple, value: value}, rest}

  # Two-byte simple values below 32 are not well-formed (RFC 8949 §3.3).
  defp item(<<0xF8, value, rest::binary>>, _state) when value >= 32,
    do: {%Tag{tag: :simple, value: value}, rest}

  defp item(<<0xF8, _value, _rest::binary>>, _state), do: fail(:invalid_simple_value)

  # A break is only valid where indefinite_* expects one.
  defp item(<<@break, _rest::binary>>, _state), do: fail(:unexpected_break)

  # Major types 0 to 6: the additional information is the argument itself
  # (below 24) or the size of the argument that follows it (24 to 27).
  defp item(<<mt::3, ai::5, rest::binary>>, state) when ai < 24 and mt < 7,
    do: data(mt, ai, rest, state)

  defp item(<<mt::3, 24::5, arg::8, rest::binary>>, state) when mt < 7,
    do: data(mt, arg, rest, state)

  defp item(<<mt::3, 25::5, arg::16, rest::binary>>, state) when mt < 7,
    do: data(mt, arg, rest, state)

  defp item(<<mt::3, 26::5, arg::32, rest::binary>>, state) when mt < 7,
    do: data(mt, arg, rest, state)

  defp item(<<mt::3, 27::5, arg::64, rest::binary>>, state) when mt < 7,
    do: data(mt, arg, rest, state)

  defp item(<<mt::3, 31::5, rest::binary>>, state) when mt in 2..5,
    do: indefinite(mt, rest, state)

  defp item(<<_mt::3, ai::5, _rest::binary>>, _state) when ai in 28..30,
    do: fail(:reserved_additional_information)

  # Additional information 31 with major type 0, 1 or 6.
  defp item(<<_mt::3, 31::5, _rest::binary>>, _state),
    do: fail(:invalid_indefinite_length)

  # Empty input or a head that is cut short.
  defp item(_binary, _state), do: fail(:unexpected_end_of_input)

  defp data(0, value, rest, _state), do: {value, rest}
  defp data(1, value, rest, _state), do: {-1 - value, rest}

  defp data(2, length, rest, _state) do
    case rest do
      <<bytes::binary-size(^length), rest::binary>> -> {%Tag{tag: :bytes, value: bytes}, rest}
      _ -> fail(:unexpected_end_of_input)
    end
  end

  defp data(3, length, rest, state) do
    case rest do
      <<text::binary-size(^length), rest::binary>> -> {text(text, strict?(state)), rest}
      _ -> fail(:unexpected_end_of_input)
    end
  end

  # Major types 4 to 6
  defp data(_mt, _arg, _rest, state) when is_too_deep(state), do: fail(:nesting_too_deep)

  defp data(4, length, rest, state), do: array(length, rest, nest(state), [])
  defp data(5, length, rest, state), do: map(length, rest, nest(state), [], 0)

  # These tags need integers of major type 0 or 1, which can't be told apart from
  # bignums once they are decoded.
  defp data(6, number, binary, state) when is_strict(state) and number in [1, 4, 5] do
    {content, rest} = item(binary, nest(state))
    if bignum?(number, binary), do: fail({:invalid_tag_content, number})
    {tag(number, content, strict?(state)), rest}
  end

  defp data(6, number, rest, state) do
    {content, rest} = item(rest, nest(state))
    {tag(number, content, strict?(state)), rest}
  end

  # Whether the content of tag 1, or the exponent in tag 4 or 5, is a tag. The only
  # tags that could be taken for valid content there are the bignums.
  defp bignum?(1, content), do: match?(<<6::3, _::5, _::binary>>, content)
  defp bignum?(number, content) when number in [4, 5], do: bignum?(1, array_items(content))

  # The items of the array at the start of a well-formed binary.
  defp array_items(<<4::3, ai::5, items::binary>>) when ai < 24 or ai == 31, do: items
  defp array_items(<<4::3, 24::5, _length::8, items::binary>>), do: items
  defp array_items(<<4::3, 25::5, _length::16, items::binary>>), do: items
  defp array_items(<<4::3, 26::5, _length::32, items::binary>>), do: items
  defp array_items(<<4::3, 27::5, _length::64, items::binary>>), do: items
  defp array_items(_not_an_array), do: <<>>

  defp text(text, true = _strict?) do
    if String.valid?(text), do: text, else: fail(:invalid_utf8)
  end

  defp text(text, false = _strict?), do: text

  defp array(0, rest, _state, acc), do: {:lists.reverse(acc), rest}

  defp array(length, binary, state, acc) do
    {value, rest} = item(binary, state)
    array(length - 1, rest, state, [value | acc])
  end

  defp map(0, rest, state, acc, count), do: {to_map(acc, count, strict?(state)), rest}

  defp map(length, binary, state, acc, count) do
    {key, rest} = item(binary, state)
    {value, rest} = item(rest, state)
    map(length - 1, rest, state, [{key, value} | acc], count + 1)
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
  defp indefinite(2, rest, state) do
    {bytes, rest} = chunks(2, rest, strict?(state), [])
    {%Tag{tag: :bytes, value: bytes}, rest}
  end

  defp indefinite(3, rest, state), do: chunks(3, rest, strict?(state), [])

  # Major types 4 and 5
  defp indefinite(_mt, _rest, state) when is_too_deep(state), do: fail(:nesting_too_deep)
  defp indefinite(4, rest, state), do: indefinite_array(rest, nest(state), [])
  defp indefinite(5, rest, state), do: indefinite_map(rest, nest(state), [], 0)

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

  defp indefinite_array(<<@break, rest::binary>>, _state, acc),
    do: {:lists.reverse(acc), rest}

  defp indefinite_array(binary, state, acc) do
    {value, rest} = item(binary, state)
    indefinite_array(rest, state, [value | acc])
  end

  defp indefinite_map(<<@break, rest::binary>>, state, acc, count),
    do: {to_map(acc, count, strict?(state)), rest}

  defp indefinite_map(binary, state, acc, count) do
    {key, rest} = item(binary, state)
    # A break in place of the value is caught by item/2.
    {value, rest} = item(rest, state)
    indefinite_map(rest, state, [{key, value} | acc], count + 1)
  end

  # Tags with a native Elixir representation (RFC 8949 §3.4). Content that is
  # not valid for the tag is kept as a %Tag{}, or rejected in strict mode.
  defp tag(number, %Tag{tag: :bytes, value: bytes}, _strict?)
       when number in [2, 3] and byte_size(bytes) > @max_bignum_size,
       do: fail(:bignum_too_large)

  defp tag(2, %Tag{tag: :bytes, value: bytes}, _strict?), do: :binary.decode_unsigned(bytes)
  defp tag(3, %Tag{tag: :bytes, value: bytes}, _strict?), do: -1 - :binary.decode_unsigned(bytes)

  defp tag(0, text, strict?) when is_binary(text) do
    if strict? and not rfc3339?(text), do: fail({:invalid_tag_content, 0})

    case to_datetime(text) do
      {:ok, datetime} -> datetime
      :error -> %Tag{tag: 0, value: text}
    end
  end

  defp tag(32, text, strict?) when is_binary(text) do
    case to_uri(text) do
      {:ok, uri} -> uri
      :error -> invalid_tag(32, text, strict?)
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

  # An offset can move the date to a year that doesn't survive encoding and
  # decoding. Elixir 1.16 raised for it.
  defp to_datetime(text) do
    case DateTime.from_iso8601(text) do
      {:ok, %DateTime{year: year} = datetime, _utc_offset} when year in @datetime_years ->
        {:ok, datetime}

      _ ->
        :error
    end
  rescue
    FunctionClauseError -> :error
  end

  # URI.new/1 raises for text that is not valid UTF-8, and that is only checked
  # before this in strict mode. Before OTP 29, it also raises for a port of more
  # than about 1.2 million digits.
  defp to_uri(text) do
    with true <- String.valid?(text),
         {:ok, uri} <- URI.new(text) do
      {:ok, uri}
    else
      _ -> :error
    end
  rescue
    SystemLimitError -> :error
  end

  # Whether the text is a date-time of RFC 3339 §5.6, as tag 0 requires
  # (RFC 8949 §3.4.1). DateTime.from_iso8601/1 accepts more than that, such as a
  # space instead of the "T", and rejects some of it: a lowercase "t" or "z", the
  # unknown local offset "-00:00" and leap seconds. This checks the structure, and
  # leaves the other digits and all ranges to from_iso8601/1 by replacing those.
  #
  # A second of 60 is accepted only at 23:59:60 UTC on June 30 and December 31 of
  # any year. RFC 3339 §5.7 names these two dates. There is no table of the leap
  # seconds that were announced.
  defp rfc3339?(
         <<year::binary-size(4), ?-, month::binary-size(2), ?-, day::binary-size(2), t,
           hour::binary-size(2), ?:, minute::binary-size(2), ?:, second::binary-size(2),
           rest::binary>>
       )
       when t in [?T, ?t] do
    leap_second? = second == "60"
    second = if leap_second?, do: "59", else: second

    with {:ok, offset} <- rest |> skip_fraction() |> rfc3339_offset(),
         {:ok, datetime} <-
           to_datetime("#{year}-#{month}-#{day}T#{hour}:#{minute}:#{second}#{offset}") do
      not leap_second? or
        {datetime.month, datetime.day, datetime.hour, datetime.minute} in [
          {6, 30, 23, 59},
          {12, 31, 23, 59}
        ]
    else
      :error -> false
    end
  end

  defp rfc3339?(_text), do: false

  defp skip_fraction(<<?., digit, rest::binary>>) when digit in ?0..?9, do: skip_digits(rest)
  defp skip_fraction(rest), do: rest

  defp skip_digits(<<digit, rest::binary>>) when digit in ?0..?9, do: skip_digits(rest)
  defp skip_digits(rest), do: rest

  defp rfc3339_offset(offset) when offset in ["Z", "z"], do: {:ok, "Z"}
  defp rfc3339_offset("-00:00"), do: {:ok, "+00:00"}

  # Elixir 1.18 accepts a sign in place of a digit here, such as "+-1:00".
  defp rfc3339_offset(<<sign, h1, h2, ?:, m1, m2>> = offset)
       when sign in [?+, ?-] and h1 in ?0..?9 and h2 in ?0..?9 and m1 in ?0..?9 and m2 in ?0..?9,
       do: {:ok, offset}

  defp rfc3339_offset(_rest), do: :error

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

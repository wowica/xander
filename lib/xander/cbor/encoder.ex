defmodule Xander.CBOR.Encoder do
  @moduledoc false

  # Encodes Elixir terms as CBOR data items as specified by RFC 8949, using
  # preferred serialization (RFC 8949 §4.1). Use `Xander.CBOR.encode/2`.

  import Bitwise

  alias Xander.CBOR.Tag

  @max_argument 0xFFFF_FFFF_FFFF_FFFF

  @spec encode(term(), keyword()) :: binary()
  def encode(value, opts) do
    key_order =
      case Keyword.validate!(opts, deterministic: false)[:deterministic] do
        false -> :as_is
        true -> :bytewise
        :length_first -> :length_first
        other -> raise ArgumentError, "invalid :deterministic option: #{inspect(other)}"
      end

    value
    |> item(key_order)
    |> IO.iodata_to_binary()
  end

  # Integers outside the 64-bit argument range become bignums (RFC 8949 §3.4.3).
  defp item(int, _order) when is_integer(int) and int >= 0 and int <= @max_argument,
    do: head(0, int)

  defp item(int, _order) when is_integer(int) and int < 0 and int >= -@max_argument - 1,
    do: head(1, -1 - int)

  defp item(int, _order) when is_integer(int) and int > 0,
    do: [head(6, 2), byte_string(:binary.encode_unsigned(int))]

  defp item(int, _order) when is_integer(int),
    do: [head(6, 3), byte_string(:binary.encode_unsigned(-1 - int))]

  defp item(float, _order) when is_float(float), do: float(float)
  defp item(false, _order), do: <<0xF4>>
  defp item(true, _order), do: <<0xF5>>
  defp item(nil, _order), do: <<0xF6>>
  defp item(:__undefined__, _order), do: <<0xF7>>
  defp item(atom, _order) when is_atom(atom), do: text_string(Atom.to_string(atom))
  defp item(text, _order) when is_binary(text), do: text_string(text)

  defp item(list, order) when is_list(list),
    do: [head(4, length(list)) | Enum.map(list, &item(&1, order))]

  defp item(tuple, order) when is_tuple(tuple), do: item(Tuple.to_list(tuple), order)
  defp item(%Tag{} = tag, order), do: tag(tag, order)

  # RFC 8949 §3.4.1 and §3.4.5.3
  defp item(%DateTime{} = datetime, _order),
    do: [head(6, 0), text_string(date_time(datetime))]

  defp item(%URI{} = uri, _order), do: [head(6, 32), text_string(URI.to_string(uri))]

  defp item(%module{}, _order),
    do: raise(ArgumentError, "cannot encode #{inspect(module)} structs as CBOR")

  defp item(map, order) when is_map(map), do: map(map, order)
  defp item(value, _order), do: raise(ArgumentError, "cannot encode #{inspect(value)} as CBOR")

  defp tag(%Tag{tag: :bytes, value: bytes}, _order) when is_binary(bytes), do: byte_string(bytes)
  defp tag(%Tag{tag: :float, value: :inf}, _order), do: <<0xF9, 0x7C, 0x00>>
  defp tag(%Tag{tag: :float, value: :"-inf"}, _order), do: <<0xF9, 0xFC, 0x00>>
  defp tag(%Tag{tag: :float, value: :nan}, _order), do: <<0xF9, 0x7E, 0x00>>

  # Simple values 24 to 31 are reserved and have no well-formed encoding.
  defp tag(%Tag{tag: :simple, value: value}, _order) when value in 0..23, do: <<7::3, value::5>>
  defp tag(%Tag{tag: :simple, value: value}, _order) when value in 32..255, do: <<0xF8, value>>

  defp tag(%Tag{tag: number, value: content}, order)
       when is_integer(number) and number >= 0 and number <= @max_argument,
       do: [head(6, number), item(content, order)]

  defp tag(tag, _order), do: raise(ArgumentError, "cannot encode #{inspect(tag)} as CBOR")

  # RFC 3339 §5.6 has years 0000 to 9999. The negative years are not valid there,
  # but text with them is decoded to a DateTime unless in strict mode, so they are
  # encoded too. Other years would not be decoded to a DateTime again.
  defp date_time(datetime) do
    case DateTime.to_iso8601(datetime) do
      <<_year::binary-size(4), ?-, _::binary>> = text ->
        text

      <<?-, _year::binary-size(4), ?-, _::binary>> = text ->
        text

      text ->
        raise ArgumentError, "cannot encode #{text} as CBOR, its year is not in -9999..9999"
    end
  end

  # Without a deterministic key order, entries are emitted in the order the
  # map is enumerated.
  defp map(map, :as_is) do
    entries = Enum.map(map, fn {key, value} -> [item(key, :as_is), item(value, :as_is)] end)

    if map_size(map) > 1 and may_collide?(Map.keys(map), nil) do
      keys = Enum.map(entries, fn [key, _value] -> IO.iodata_to_binary(key) end)

      # The keys are only sorted to find the duplicate one.
      if map_size(Map.from_keys(keys, nil)) != map_size(map) do
        keys |> Enum.sort() |> Enum.map(&{&1, nil}) |> reject_duplicate_keys!()
      end
    end

    [head(5, map_size(map)) | entries]
  end

  # RFC 8949 §4.2.1 (bytewise) and §4.2.3 (length-first) map key ordering.
  defp map(map, order) do
    entries =
      map
      |> Enum.map(fn {key, value} -> {IO.iodata_to_binary(item(key, order)), value} end)
      |> Enum.sort_by(&sort_key(&1, order))

    reject_duplicate_keys!(entries)

    [head(5, map_size(map)) | Enum.map(entries, fn {key, value} -> [key, item(value, order)] end)]
  end

  defp sort_key({encoded_key, _value}, :bytewise), do: encoded_key
  defp sort_key({encoded_key, _value}, :length_first), do: {byte_size(encoded_key), encoded_key}

  # Whether distinct keys might encode to the same bytes. This is a cheap check
  # that avoids comparing the encoded keys of most maps. It has no false negatives:
  # nothing else is encoded like a 64-bit integer, a float or a byte string, and
  # distinct texts, or distinct atoms, always have distinct encodings. `seen` is the
  # kind of the other keys so far.
  defp may_collide?([key | keys], seen)
       when is_integer(key) and key >= -@max_argument - 1 and key <= @max_argument,
       do: may_collide?(keys, seen)

  defp may_collide?([key | keys], seen) when is_float(key), do: may_collide?(keys, seen)
  defp may_collide?([%Tag{tag: :bytes} | keys], seen), do: may_collide?(keys, seen)

  defp may_collide?([key | keys], seen) when is_binary(key) and seen in [nil, :text],
    do: may_collide?(keys, :text)

  defp may_collide?([key | keys], seen) when is_atom(key) and seen in [nil, :atom],
    do: may_collide?(keys, :atom)

  defp may_collide?([key | keys], nil) when not is_binary(key) and not is_atom(key),
    do: may_collide?(keys, :other)

  defp may_collide?([_key | _keys], _seen), do: true
  defp may_collide?([], _seen), do: false

  # Distinct Elixir terms may encode to the same CBOR, e.g. :a and "a".
  defp reject_duplicate_keys!([{key, _}, {key, _} | _rest]),
    do: raise(ArgumentError, "map has more than one key encoded as 0x#{Base.encode16(key)}")

  defp reject_duplicate_keys!([_entry | rest]), do: reject_duplicate_keys!(rest)
  defp reject_duplicate_keys!([]), do: :ok

  defp byte_string(bytes), do: [head(2, byte_size(bytes)), bytes]

  defp text_string(text) do
    if String.valid?(text, :fast_ascii) do
      [head(3, byte_size(text)), text]
    else
      raise ArgumentError,
            "cannot encode #{inspect(text)} as a CBOR text string, it is not valid UTF-8"
    end
  end

  # Preferred serialization: the shortest argument that holds the value.
  defp head(mt, value) when value < 24, do: <<mt::3, value::5>>
  defp head(mt, value) when value < 0x100, do: <<mt::3, 24::5, value::8>>
  defp head(mt, value) when value < 0x10000, do: <<mt::3, 25::5, value::16>>
  defp head(mt, value) when value < 0x100000000, do: <<mt::3, 26::5, value::32>>
  defp head(mt, value), do: <<mt::3, 27::5, value::64>>

  # Preferred serialization of floats: the shortest of binary16, binary32 and
  # binary64 that preserves the value (RFC 8949 §4.1).
  defp float(float) do
    <<sign::1, exponent::11, mantissa::52>> = double = <<float::float-64>>

    with :error <- to_half(sign, exponent, mantissa),
         :error <- to_single(sign, exponent, mantissa) do
      <<0xFB, double::binary>>
    end
  end

  # Zero
  defp to_half(sign, 0, 0), do: <<0xF9, sign::1, 0::15>>
  # Subnormal binary64 values are below the binary16 range.
  defp to_half(_sign, 0, _mantissa), do: :error

  defp to_half(sign, exponent, mantissa) do
    to_smaller_float(0xF9, sign, exponent - 1023, mantissa, 5, 10)
  end

  defp to_single(_sign, 0, _mantissa), do: :error

  defp to_single(sign, exponent, mantissa) do
    to_smaller_float(0xFA, sign, exponent - 1023, mantissa, 8, 23)
  end

  # Re-encodes a finite, non-zero binary64 value (unbiased exponent, 52-bit
  # mantissa) in a format with the given exponent and mantissa widths, if that
  # format holds the exact same value.
  defp to_smaller_float(initial_byte, sign, exponent, mantissa, exponent_bits, mantissa_bits) do
    bias = (1 <<< (exponent_bits - 1)) - 1
    min_exponent = 1 - bias
    dropped_bits = 52 - mantissa_bits

    cond do
      # Normal number: the low bits of the mantissa must be zero.
      exponent >= min_exponent and exponent <= bias and
          (mantissa &&& (1 <<< dropped_bits) - 1) == 0 ->
        <<initial_byte, sign::1, exponent + bias::size(exponent_bits),
          mantissa >>> dropped_bits::size(mantissa_bits)>>

      # Subnormal number: the significand, including the implicit leading
      # bit, is shifted right and no set bits may be shifted out.
      exponent < min_exponent and exponent >= min_exponent - mantissa_bits ->
        significand = 1 <<< 52 ||| mantissa
        shift = dropped_bits + min_exponent - exponent

        if (significand &&& (1 <<< shift) - 1) == 0 do
          <<initial_byte, sign::1, 0::size(exponent_bits),
            significand >>> shift::size(mantissa_bits)>>
        else
          :error
        end

      true ->
        :error
    end
  end
end

defmodule Xander.CBOR do
  @moduledoc """
  Concise Binary Object Representation (CBOR), as specified by
  [RFC 8949](https://www.rfc-editor.org/rfc/rfc8949.html).

  Cardano nodes exchange CBOR messages, and this module encodes and decodes
  them.

  ## Data model

  | CBOR                                   | Elixir                                             |
  | -------------------------------------- | -------------------------------------------------- |
  | unsigned and negative integers         | `integer()`                                        |
  | bignums (tags 2 and 3)                 | `integer()`                                        |
  | byte strings                           | `%Xander.CBOR.Tag{tag: :bytes, value: binary()}`   |
  | text strings                           | `String.t()`                                       |
  | arrays                                 | `list()`                                           |
  | maps                                   | `map()`                                            |
  | standard date/time strings (tag 0)     | `DateTime.t()`                                     |
  | URIs (tag 32)                          | `URI.t()`                                          |
  | other tags                             | `%Xander.CBOR.Tag{tag: number, value: content}`    |
  | `false`, `true`, `null`, `undefined`   | `false`, `true`, `nil`, `:__undefined__`           |
  | floats                                 | `float()`                                          |
  | Infinity, -Infinity, NaN               | `%Xander.CBOR.Tag{tag: :float, value: :inf \\| :"-inf" \\| :nan}` |
  | other simple values                    | `%Xander.CBOR.Tag{tag: :simple, value: 0..255}`    |

  When encoding, atoms other than the ones above are encoded as text strings
  and tuples are encoded as arrays.

  ## Decoding

  Decoding returns the first data item in the input, along with any input that
  follows it, and accepts every well-formed data item, including
  indefinite-length items and arguments that are longer than needed.

  Input that is not well-formed returns one of the following reasons
  ([RFC 8949 Appendix F](https://www.rfc-editor.org/rfc/rfc8949.html#appendix-F)):

    * `:unexpected_end_of_input` - the input is cut short, so more bytes are
      needed to complete the data item.
    * `:reserved_additional_information` - additional information 28, 29 or 30.
    * `:invalid_simple_value` - a simple value below 32 in two bytes.
    * `:invalid_indefinite_length` - additional information 31 with major
      type 0, 1 or 6.
    * `:invalid_indefinite_string_chunk` - a chunk of an indefinite-length
      string that is not a definite-length string of the same major type.
    * `:unexpected_break` - a "break" stop code outside of an indefinite-length
      array, map or string, or in place of a map value.
    * `:invalid_input` - the input is not a binary.

  Some input is well-formed, but is not decoded, because the runtime can't
  represent it or because decoding it would use too much memory:

    * `:bignum_too_large` - a bignum of more than 131,072 bytes.
    * `:nesting_too_deep` - arrays, maps and tags nested more than 131,072 levels
      deep.

  Validity checks ([RFC 8949 §5.3](https://www.rfc-editor.org/rfc/rfc8949.html#section-5.3))
  are only made in strict mode. By default, the last entry wins when a map has
  duplicate keys, text strings are not checked for valid UTF-8, and tags with
  invalid content are returned as `%Xander.CBOR.Tag{}` structs. With
  `strict: true`, these return `:duplicate_map_key`, `:invalid_utf8` or
  `{:invalid_tag_content, tag_number}` instead. Strict mode checks the content
  of tags 0 to 5, 24, 32 to 34 and 36.

  ### Date/time strings

  Tag 0 is decoded to a `DateTime` in UTC, with the fraction of the second cut
  off after microseconds. Text that `DateTime.from_iso8601/1` does not accept, or
  that has a year outside of -9999..9999 in UTC, is returned as
  `%Xander.CBOR.Tag{tag: 0, value: text}`.

  Strict mode accepts only the date-times of
  [RFC 3339 §5.6](https://www.rfc-editor.org/rfc/rfc3339.html#section-5.6), except
  for those with a year outside of -9999..9999 in UTC. Some that it accepts have
  no `DateTime`, so these are also returned as `%Xander.CBOR.Tag{tag: 0, value: text}`:
  a lowercase `t` or `z`, the offset `-00:00` and leap seconds. A second of 60 is
  accepted as a leap second at 23:59:60 UTC on June 30 and December 31 of any year.

  ## Encoding

  Encoding uses preferred serialization ([RFC 8949 §4.1](https://www.rfc-editor.org/rfc/rfc8949.html#section-4.1)):
  arguments are as short as possible, floats use the shortest format that
  preserves their value and every item is encoded with a definite length.

  A text string that is not valid UTF-8 raises `ArgumentError`, also when it was
  returned by `decode/2` without strict mode. A map with keys that encode to the
  same bytes, such as `%{:a => 1, "a" => 2}`, raises `ArgumentError` as well.

  A `DateTime` with a year outside of -9999..9999 raises `ArgumentError`. Negative
  years are not valid in tag 0, and other decoders may reject them. They are
  encoded because `decode/2` returns them when not in strict mode, and for text
  such as `0000-01-01T00:00:00+01:00` also in strict mode.

  Map entries are emitted in the order the map is enumerated. Pass
  `deterministic: true` to sort map keys as required by the core deterministic
  encoding requirements ([RFC 8949 §4.2.1](https://www.rfc-editor.org/rfc/rfc8949.html#section-4.2.1)),
  or `deterministic: :length_first` for the length-first ordering of
  [RFC 8949 §4.2.3](https://www.rfc-editor.org/rfc/rfc8949.html#section-4.2.3),
  also known as RFC 7049 canonical CBOR.
  """

  alias Xander.CBOR.Decoder
  alias Xander.CBOR.Encoder

  @type error ::
          :unexpected_end_of_input
          | :reserved_additional_information
          | :invalid_simple_value
          | :invalid_indefinite_length
          | :invalid_indefinite_string_chunk
          | :unexpected_break
          | :invalid_input
          | :bignum_too_large
          | :nesting_too_deep
          | :duplicate_map_key
          | :invalid_utf8
          | {:invalid_tag_content, non_neg_integer()}

  @doc """
  Encodes an Elixir term as a CBOR data item.

  Raises `ArgumentError` for terms that have no CBOR representation, such as
  PIDs or structs other than the ones listed in the moduledoc, for text that is
  not valid UTF-8, for maps with keys that encode to the same bytes and for a
  `DateTime` with a year outside of -9999..9999. See "Encoding" in the module
  documentation.

  ## Options

    * `:deterministic` - `false` (default), `true` or `:length_first`. See
      "Encoding" in the module documentation.

  ## Examples

      iex> Xander.CBOR.encode([1, [2, 3]])
      <<0x82, 0x01, 0x82, 0x02, 0x03>>

      iex> Xander.CBOR.encode(%{"a" => 1, "b" => [2, 3]})
      <<0xA2, 0x61, 0x61, 0x01, 0x61, 0x62, 0x82, 0x02, 0x03>>

      iex> Xander.CBOR.encode(%Xander.CBOR.Tag{tag: :bytes, value: <<1, 2, 3, 4>>})
      <<0x44, 0x01, 0x02, 0x03, 0x04>>

      iex> Xander.CBOR.encode(1.5)
      <<0xF9, 0x3E, 0x00>>

      iex> Xander.CBOR.encode(%{10 => 0, -1 => 0, 100 => 0}, deterministic: true)
      <<0xA3, 0x0A, 0x00, 0x18, 0x64, 0x00, 0x20, 0x00>>

  """
  @spec encode(term(), keyword()) :: binary()
  def encode(value, opts \\ []), do: Encoder.encode(value, opts)

  @doc """
  Decodes the CBOR data item at the start of `binary`.

  Returns `{:ok, value, rest}`, where `rest` holds the bytes that follow the
  data item, or `{:error, reason}` when the input is not a well-formed data
  item (or not a valid one, in strict mode), or when it has a bignum that is too
  large or is nested too deep. It does not raise for any binary.

  ## Options

    * `:strict` - when `true`, rejects data items that are well-formed but not
      valid. Defaults to `false`. See "Decoding" in the module documentation.

  ## Examples

      iex> Xander.CBOR.decode(<<0x82, 0x01, 0x82, 0x02, 0x03>>)
      {:ok, [1, [2, 3]], ""}

      iex> Xander.CBOR.decode(<<0x44, 0x01, 0x02, 0x03, 0x04, 0xFF>>)
      {:ok, %Xander.CBOR.Tag{tag: :bytes, value: <<1, 2, 3, 4>>}, <<0xFF>>}

      iex> Xander.CBOR.decode(<<0xD8, 0x18, 0x45, 0x64, 0x49, 0x45, 0x54, 0x46>>)
      {:ok, %Xander.CBOR.Tag{tag: 24, value: %Xander.CBOR.Tag{tag: :bytes, value: "dIETF"}}, ""}

      iex> Xander.CBOR.decode(<<0x83, 0x01, 0x02>>)
      {:error, :unexpected_end_of_input}

      iex> Xander.CBOR.decode(<<0xA2, 0x01, 0x02, 0x01, 0x03>>)
      {:ok, %{1 => 3}, ""}

      iex> Xander.CBOR.decode(<<0xA2, 0x01, 0x02, 0x01, 0x03>>, strict: true)
      {:error, :duplicate_map_key}

  """
  @spec decode(binary(), keyword()) :: {:ok, term(), binary()} | {:error, error()}
  def decode(binary, opts \\ []), do: Decoder.decode(binary, opts)
end

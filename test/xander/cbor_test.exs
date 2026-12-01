defmodule Xander.CBORTest do
  use ExUnit.Case, async: true

  import Bitwise

  alias Xander.CBOR
  alias Xander.CBOR.Tag

  doctest Xander.CBOR

  defp hex(string), do: string |> String.replace(" ", "") |> Base.decode16!(case: :mixed)
  defp bytes(binary), do: %Tag{tag: :bytes, value: binary}

  defp float_from_bits(bits) do
    <<value::float-64>> = <<bits::64>>
    value
  end

  @inf %Tag{tag: :float, value: :inf}
  @neg_inf %Tag{tag: :float, value: :"-inf"}
  @nan %Tag{tag: :float, value: :nan}

  # RFC 8949 Appendix A. Every one of these is in preferred serialization, so
  # encoding the decoded value gives back the same bytes.
  @round_trip_examples [
    {"00", 0},
    {"01", 1},
    {"0a", 10},
    {"17", 23},
    {"1818", 24},
    {"1819", 25},
    {"1864", 100},
    {"1903e8", 1000},
    {"1a000f4240", 1_000_000},
    {"1b000000e8d4a51000", 1_000_000_000_000},
    {"1bffffffffffffffff", 18_446_744_073_709_551_615},
    {"c249010000000000000000", 18_446_744_073_709_551_616},
    {"3bffffffffffffffff", -18_446_744_073_709_551_616},
    {"c349010000000000000000", -18_446_744_073_709_551_617},
    {"20", -1},
    {"29", -10},
    {"3863", -100},
    {"3903e7", -1000},
    {"f90000", 0.0},
    {"f93c00", 1.0},
    {"fb3ff199999999999a", 1.1},
    {"f93e00", 1.5},
    {"f97bff", 65504.0},
    {"fa47c35000", 100_000.0},
    {"fa7f7fffff", 3.4028234663852886e+38},
    {"fb7e37e43c8800759c", 1.0e+300},
    {"f90001", 5.960464477539063e-8},
    {"f90400", 0.00006103515625},
    {"f9c400", -4.0},
    {"fbc010666666666666", -4.1},
    {"f97c00", @inf},
    {"f97e00", @nan},
    {"f9fc00", @neg_inf},
    {"f4", false},
    {"f5", true},
    {"f6", nil},
    {"f7", :__undefined__},
    {"f0", %Tag{tag: :simple, value: 16}},
    {"f8ff", %Tag{tag: :simple, value: 255}},
    {"c074323031332d30332d32315432303a30343a30305a", ~U[2013-03-21 20:04:00Z]},
    {"c11a514b67b0", %Tag{tag: 1, value: 1_363_896_240}},
    {"c1fb41d452d9ec200000", %Tag{tag: 1, value: 1_363_896_240.5}},
    {"d74401020304", %Tag{tag: 23, value: %Tag{tag: :bytes, value: <<1, 2, 3, 4>>}}},
    {"d818456449455446", %Tag{tag: 24, value: %Tag{tag: :bytes, value: "dIETF"}}},
    {"d82076687474703a2f2f7777772e6578616d706c652e636f6d", URI.new!("http://www.example.com")},
    {"40", %Tag{tag: :bytes, value: ""}},
    {"4401020304", %Tag{tag: :bytes, value: <<1, 2, 3, 4>>}},
    {"60", ""},
    {"6161", "a"},
    {"6449455446", "IETF"},
    {"62225c", "\"\\"},
    {"62c3bc", "ü"},
    {"63e6b0b4", "水"},
    {"64f0908591", "\u{10151}"},
    {"80", []},
    {"83010203", [1, 2, 3]},
    {"8301820203820405", [1, [2, 3], [4, 5]]},
    {"98190102030405060708090a0b0c0d0e0f101112131415161718181819", Enum.to_list(1..25)},
    {"a0", %{}},
    {"a201020304", %{1 => 2, 3 => 4}},
    {"a26161016162820203", %{"a" => 1, "b" => [2, 3]}},
    {"826161a161626163", ["a", %{"b" => "c"}]},
    {"a56161614161626142616361436164614461656145",
     %{"a" => "A", "b" => "B", "c" => "C", "d" => "D", "e" => "E"}}
  ]

  # RFC 8949 Appendix A examples that are not in preferred serialization:
  # non-finite floats in 32 and 64 bits, and indefinite-length items.
  @decode_only_examples [
    {"fa7f800000", @inf},
    {"fa7fc00000", @nan},
    {"faff800000", @neg_inf},
    {"fb7ff0000000000000", @inf},
    {"fb7ff8000000000000", @nan},
    {"fbfff0000000000000", @neg_inf},
    {"5f42010243030405ff", %Tag{tag: :bytes, value: <<1, 2, 3, 4, 5>>}},
    {"7f657374726561646d696e67ff", "streaming"},
    {"9fff", []},
    {"9f018202039f0405ffff", [1, [2, 3], [4, 5]]},
    {"9f01820203820405ff", [1, [2, 3], [4, 5]]},
    {"83018202039f0405ff", [1, [2, 3], [4, 5]]},
    {"83019f0203ff820405", [1, [2, 3], [4, 5]]},
    {"9f0102030405060708090a0b0c0d0e0f101112131415161718181819ff", Enum.to_list(1..25)},
    {"bf61610161629f0203ffff", %{"a" => 1, "b" => [2, 3]}},
    {"826161bf61626163ff", ["a", %{"b" => "c"}]},
    {"bf6346756ef563416d7421ff", %{"Fun" => true, "Amt" => -2}}
  ]

  describe "RFC 8949 Appendix A examples" do
    test "decode to the expected values" do
      for {encoded, expected} <- @round_trip_examples ++ @decode_only_examples do
        assert {:ok, decoded, ""} = CBOR.decode(hex(encoded))
        assert decoded === expected, "decoding #{encoded}: #{inspect(decoded)}"
      end
    end

    test "encode to the expected bytes" do
      for {encoded, value} <- @round_trip_examples do
        assert CBOR.encode(value) == hex(encoded), "encoding #{inspect(value)}"
        assert CBOR.encode(value, deterministic: true) == hex(encoded)
      end
    end

    test "negative zero is decoded and encoded with its sign" do
      negative_zero = float_from_bits(0x8000_0000_0000_0000)

      assert {:ok, decoded, ""} = CBOR.decode(hex("f98000"))
      assert <<decoded::float-64>> == <<negative_zero::float-64>>
      assert CBOR.encode(negative_zero) == hex("f98000")
    end

    test "every truncation of an example needs more input" do
      for {encoded, _value} <- @round_trip_examples ++ @decode_only_examples,
          binary = hex(encoded),
          size <- 0..(byte_size(binary) - 1) do
        assert CBOR.decode(binary_part(binary, 0, size)) == {:error, :unexpected_end_of_input},
               "decoding the first #{size} bytes of #{encoded}"
      end
    end
  end

  # RFC 8949 Appendix F.1
  @not_well_formed [
    # End of input in a head
    {"18", :unexpected_end_of_input},
    {"19", :unexpected_end_of_input},
    {"1a", :unexpected_end_of_input},
    {"1b", :unexpected_end_of_input},
    {"19 01", :unexpected_end_of_input},
    {"1a 01 02", :unexpected_end_of_input},
    {"1b 01 02 03 04 05 06 07", :unexpected_end_of_input},
    {"38", :unexpected_end_of_input},
    {"58", :unexpected_end_of_input},
    {"78", :unexpected_end_of_input},
    {"98", :unexpected_end_of_input},
    {"9a 01 ff 00", :unexpected_end_of_input},
    {"b8", :unexpected_end_of_input},
    {"d8", :unexpected_end_of_input},
    {"f8", :unexpected_end_of_input},
    {"f9 00", :unexpected_end_of_input},
    {"fa 00 00", :unexpected_end_of_input},
    {"fb 00 00 00", :unexpected_end_of_input},
    # Definite-length strings with short data
    {"41", :unexpected_end_of_input},
    {"61", :unexpected_end_of_input},
    {"5a ff ff ff ff 00", :unexpected_end_of_input},
    {"5b ff ff ff ff ff ff ff ff 01 02 03", :unexpected_end_of_input},
    {"7a ff ff ff ff 00", :unexpected_end_of_input},
    {"7b 7f ff ff ff ff ff ff ff 01 02 03", :unexpected_end_of_input},
    # Definite-length maps and arrays not closed with enough items
    {"81", :unexpected_end_of_input},
    {"81 81 81 81 81 81 81 81 81", :unexpected_end_of_input},
    {"82 00", :unexpected_end_of_input},
    {"a1", :unexpected_end_of_input},
    {"a2 01 02", :unexpected_end_of_input},
    {"a1 00", :unexpected_end_of_input},
    {"a2 00 00 00", :unexpected_end_of_input},
    # Tag number not followed by tag content
    {"c0", :unexpected_end_of_input},
    # Indefinite-length strings not closed by a "break" stop code
    {"5f 41 00", :unexpected_end_of_input},
    {"7f 61 00", :unexpected_end_of_input},
    # Indefinite-length maps and arrays not closed by a "break" stop code
    {"9f", :unexpected_end_of_input},
    {"9f 01 02", :unexpected_end_of_input},
    {"bf", :unexpected_end_of_input},
    {"bf 01 02 01 02", :unexpected_end_of_input},
    {"81 9f", :unexpected_end_of_input},
    {"9f 80 00", :unexpected_end_of_input},
    {"9f 9f 9f 9f 9f ff ff ff ff", :unexpected_end_of_input},
    {"9f 81 9f 81 9f 9f ff ff ff", :unexpected_end_of_input},
    # Subkind 1: reserved additional information values
    {"1c", :reserved_additional_information},
    {"1d", :reserved_additional_information},
    {"1e", :reserved_additional_information},
    {"3c", :reserved_additional_information},
    {"3d", :reserved_additional_information},
    {"3e", :reserved_additional_information},
    {"5c", :reserved_additional_information},
    {"5d", :reserved_additional_information},
    {"5e", :reserved_additional_information},
    {"7c", :reserved_additional_information},
    {"7d", :reserved_additional_information},
    {"7e", :reserved_additional_information},
    {"9c", :reserved_additional_information},
    {"9d", :reserved_additional_information},
    {"9e", :reserved_additional_information},
    {"bc", :reserved_additional_information},
    {"bd", :reserved_additional_information},
    {"be", :reserved_additional_information},
    {"dc", :reserved_additional_information},
    {"dd", :reserved_additional_information},
    {"de", :reserved_additional_information},
    {"fc", :reserved_additional_information},
    {"fd", :reserved_additional_information},
    {"fe", :reserved_additional_information},
    # Subkind 2: reserved two-byte encodings of simple values
    {"f8 00", :invalid_simple_value},
    {"f8 01", :invalid_simple_value},
    {"f8 18", :invalid_simple_value},
    {"f8 1f", :invalid_simple_value},
    # Subkind 3: indefinite-length string chunks not of the correct type
    {"5f 00 ff", :invalid_indefinite_string_chunk},
    {"5f 21 ff", :invalid_indefinite_string_chunk},
    {"5f 61 00 ff", :invalid_indefinite_string_chunk},
    {"5f 80 ff", :invalid_indefinite_string_chunk},
    {"5f a0 ff", :invalid_indefinite_string_chunk},
    {"5f c0 00 ff", :invalid_indefinite_string_chunk},
    {"5f e0 ff", :invalid_indefinite_string_chunk},
    {"7f 41 00 ff", :invalid_indefinite_string_chunk},
    # Subkind 3: indefinite-length string chunks not definite length
    {"5f 5f 41 00 ff ff", :invalid_indefinite_string_chunk},
    {"7f 7f 61 00 ff ff", :invalid_indefinite_string_chunk},
    # Subkind 4: break occurring on its own outside of an indefinite-length item
    {"ff", :unexpected_break},
    # Subkind 4: break occurring in a definite-length array or map or a tag
    {"81 ff", :unexpected_break},
    {"82 00 ff", :unexpected_break},
    {"a1 ff", :unexpected_break},
    {"a1 ff 00", :unexpected_break},
    {"a1 00 ff", :unexpected_break},
    {"a2 00 00 ff", :unexpected_break},
    {"9f 81 ff", :unexpected_break},
    {"9f 82 9f 81 9f 9f ff ff ff ff", :unexpected_break},
    # Subkind 4: break in an indefinite-length map in a value position
    {"bf 00 ff", :unexpected_break},
    {"bf 00 00 00 ff", :unexpected_break},
    # Subkind 5: major type 0, 1, 6 with additional information 31
    {"1f", :invalid_indefinite_length},
    {"3f", :invalid_indefinite_length},
    {"df", :invalid_indefinite_length}
  ]

  describe "decode/2 with data items that are not well-formed" do
    test "returns an error for each RFC 8949 Appendix F.1 example" do
      for {encoded, reason} <- @not_well_formed do
        assert CBOR.decode(hex(encoded)) == {:error, reason}, "decoding #{encoded}"
        assert CBOR.decode(hex(encoded), strict: true) == {:error, reason}
      end
    end

    test "returns an error for a break in a tag or a nested indefinite-length string" do
      assert CBOR.decode(hex("c0 ff")) == {:error, :unexpected_break}
      assert CBOR.decode(hex("7f 7f ff ff")) == {:error, :invalid_indefinite_string_chunk}
      assert CBOR.decode(hex("5f 5c")) == {:error, :reserved_additional_information}
      assert CBOR.decode(hex("5f 58")) == {:error, :unexpected_end_of_input}
    end

    test "returns an error for an array or map announcing more items than the input holds" do
      assert CBOR.decode(hex("9b ffffffffffffffff 00")) == {:error, :unexpected_end_of_input}
      assert CBOR.decode(hex("bb ffffffffffffffff 00 00")) == {:error, :unexpected_end_of_input}
    end

    test "returns an error for input that is not a binary" do
      assert CBOR.decode(nil) == {:error, :invalid_input}
      assert CBOR.decode(~c"abc") == {:error, :invalid_input}
      assert CBOR.decode(<<1::3>>) == {:error, :invalid_input}
    end
  end

  describe "decode/2 with data that the runtime can't represent" do
    # 32(text), where the text has the given bytes.
    defp uri(text), do: <<0xD8, 32, 0x79, byte_size(text)::16, text::binary>>

    # URI.new/1 raises for such text.
    test "keeps a URI that is not valid UTF-8, and rejects it when strict" do
      for text <- [<<0xFF>>, "http://" <> <<0xFF>>, "http://a/" <> <<0xC3>>, <<0xED, 0xA0, 0x80>>] do
        assert CBOR.decode(uri(text)) == {:ok, %Tag{tag: 32, value: text}, ""}
        assert CBOR.decode(uri(text), strict: true) == {:error, :invalid_utf8}
      end

      # An indefinite-length string, with one character split across two chunks.
      assert CBOR.decode(hex("d820 7f 61c3 ff")) == {:ok, %Tag{tag: 32, value: <<0xC3>>}, ""}
      assert CBOR.decode(hex("d820 7f 61c3 61bc ff")) == CBOR.decode(uri("ü"))
    end

    test "returns a result for each date/time and URI of random bytes" do
      :rand.seed(:exsss, {1, 2, 3})

      for _ <- 1..2_000, tag <- [<<0xC0>>, <<0xD8, 32>>], strict? <- [false, true] do
        text = :rand.bytes(:rand.uniform(20))
        binary = <<tag::binary, 0x78, byte_size(text), text::binary>>
        assert tuple_size(CBOR.decode(binary, strict: strict?)) in [2, 3]
      end
    end

    # A date/time or URI of any length, tagged with the given tag number.
    defp tagged_text(number, text),
      do: <<0xD8, number, 0x7A, byte_size(text)::32, text::binary>>

    test "keeps a date/time with a UTC year outside of -9999..9999, and rejects it when strict" do
      for text <- [
            "9999-12-31T23:59:59-01:00",
            "-9999-01-01T00:00:00+01:00",
            "9999-12-31T00:01:00-23:59",
            "9999-12-31t23:59:59-01:00"
          ] do
        binary = tagged_text(0, text)
        assert CBOR.decode(binary) == {:ok, %Tag{tag: 0, value: text}, ""}
        assert CBOR.decode(binary, strict: true) == {:error, {:invalid_tag_content, 0}}
        assert CBOR.encode(%Tag{tag: 0, value: text}) == <<0xC0, 0x78, byte_size(text)>> <> text
      end
    end

    test "decodes a date/time at the ends of the UTC years -9999..9999" do
      for {text, year} <- [
            {"9999-12-31T23:59:59Z", 9999},
            {"9999-12-31T22:59:59-01:00", 9999},
            {"-9999-01-01T00:00:00Z", -9999},
            {"-9999-01-01T01:00:00+01:00", -9999}
          ] do
        assert {:ok, %DateTime{year: ^year} = datetime, ""} = CBOR.decode(tagged_text(0, text))
        assert CBOR.decode(CBOR.encode(datetime)) == {:ok, datetime, ""}
      end
    end

    # Before OTP 29, URI.new/1 raises a SystemLimitError for such a port.
    test "returns a result for a URI with a port of many digits" do
      text = "http://a:" <> String.duplicate("9", 1_300_000)
      binary = tagged_text(32, text)
      assert CBOR.decode(binary) == {:ok, %Tag{tag: 32, value: text}, ""}
      assert CBOR.decode(binary, strict: true) == {:error, {:invalid_tag_content, 32}}
    end

    @date_times [
      "2013-03-21T20:04:00Z",
      "2013-03-21T20:04:00.25+02:00",
      "2016-12-31T23:59:60Z",
      "1990-12-31T15:59:60.5-08:00",
      "9999-12-31T23:59:59-00:01",
      "9999-12-31T23:59:59.999999999Z",
      "-9999-01-01T00:00:00+00:01",
      "0000-01-01T00:00:00+23:59",
      "-0001-12-31T23:59:59-23:59",
      "2023-02-29T00:00:00Z",
      "2024-02-29t24:00:00z",
      "1985-13-32T23:60:00-24:00",
      "2013-03-21 20:04:00,123Z"
    ]

    @uris [
      "http://www.example.com",
      "https://user:pass@[2001:db8::1]:65535/a/b?c=d#e",
      "ipfs://bafy/%C3%BC?x=%zz",
      "urn:isbn:0451450523",
      "//host:80//path",
      "file:///a:b",
      "mailto:a@b.c",
      "?#",
      "http://[::1%25eth0]:99999999999999999999/"
    ]

    # Text close to the given one: a few of its characters are replaced, removed,
    # doubled or inserted, or its parts are swapped.
    defp mutate(text, alphabet) do
      Enum.reduce(1..:rand.uniform(4), text, fn _, text ->
        at = :rand.uniform(byte_size(text) + 1) - 1
        <<before::binary-size(^at), rest::binary>> = text
        char = Enum.random(alphabet)

        case {:rand.uniform(7), rest} do
          {1, <<_, rest::binary>>} -> before <> rest
          {2, rest} -> before <> <<char>> <> rest
          {3, <<c, rest::binary>>} -> before <> <<c, c>> <> rest
          {4, rest} -> rest <> before
          {_, <<_, rest::binary>>} -> before <> <<char>> <> rest
          {_, ""} -> before <> <<char>>
        end
      end)
    end

    # Half of these are dates that a DateTime has, with a random offset.
    defp random_date_time do
      year = Enum.random([-9999, -1, 0, 1, 1972, 2016, 2024, 9998, 9999])
      {month, day} = Enum.random([{1, 1}, {2, 28}, {2, 29}, {2, 30}, {6, 30}, {12, 31}, {13, 1}])
      time = Enum.random(["00:00:00", "23:59:59", "23:59:60", "22:59:60", "12:30:15", "24:00:00"])
      fraction = Enum.random(["", "", ".0", ".5", ",5", ".1234567", "."])

      offset =
        Enum.random(~w(Z Z z +00:00 -00:00 +00:01 -01:00 +23:59 -23:59 +24:00 +0100) ++ [""])

      separator = Enum.random(["T", "T", "T", "t", " "])
      sign = if year < 0, do: "-", else: Enum.random(["", "", "", "+"])

      pad = fn number, size -> String.pad_leading("#{abs(number)}", size, "0") end

      "#{sign}#{pad.(year, 4)}-#{pad.(month, 2)}-#{pad.(day, 2)}#{separator}#{time}#{fraction}#{offset}"
    end

    defp check_tagged_text(number, text) do
      binary = tagged_text(number, text)

      assert {:ok, value, ""} = CBOR.decode(binary), "decoding #{inspect(text)}"

      case CBOR.decode(binary, strict: true) do
        {:ok, strict_value, ""} ->
          assert strict_value === value, "decoding #{inspect(text)} in strict mode"

        {:error, reason} ->
          assert reason in [{:invalid_tag_content, number}, :invalid_utf8]
      end

      case value do
        %DateTime{} -> assert CBOR.decode(CBOR.encode(value)) === {:ok, value, ""}
        %URI{} -> :ok
        %Tag{} -> assert value == %Tag{tag: number, value: text}
      end
    end

    test "returns a result for each date/time and URI that is close to a real one" do
      :rand.seed(:exsss, {1, 2, 3})
      date_alphabet = ~c"0123456789+-:.,TtZz " ++ [0xC3, 0xFF, 0]
      uri_alphabet = ~c"0123456789abz:/?#[]@%+-._~ \\\"<>^`{|}" ++ [0xC3, 0xBC, 0xFF, 0]

      for _ <- 1..1_000 do
        check_tagged_text(0, random_date_time())
        check_tagged_text(0, mutate(random_date_time(), date_alphabet))
        check_tagged_text(0, mutate(Enum.random(@date_times), date_alphabet))
        check_tagged_text(32, mutate(Enum.random(@uris), uri_alphabet))
      end

      for text <- @date_times, do: check_tagged_text(0, text)
      for text <- @uris, do: check_tagged_text(32, text)
    end

    defp bignum(tag, bytes), do: <<tag, 0x5A, byte_size(bytes)::32, bytes::binary>>

    # An integer of about 512 kB and more raises a SystemLimitError.
    test "returns an error for a bignum that is too large" do
      for tag <- [0xC2, 0xC3], size <- [131_073, 524_280, 524_288, 1_000_000] do
        binary = bignum(tag, :binary.copy(<<0xFF>>, size))
        assert CBOR.decode(binary) == {:error, :bignum_too_large}
        assert CBOR.decode(binary, strict: true) == {:error, :bignum_too_large}
      end

      # The size is of all the chunks together.
      chunk = <<0x5A, 70_000::32, 0::size(70_000)-unit(8)>>
      binary = <<0xC2, 0x5F, chunk::binary, chunk::binary, 0xFF>>
      assert CBOR.decode(binary) == {:error, :bignum_too_large}
    end

    test "decodes a bignum of the largest size" do
      bytes = :binary.copy(<<0xFF>>, 131_072)
      value = :binary.decode_unsigned(bytes)
      assert CBOR.decode(bignum(0xC2, bytes)) == {:ok, value, ""}
      assert CBOR.decode(bignum(0xC3, bytes)) == {:ok, -1 - value, ""}
    end
  end

  describe "decode/2 with deeply nested data" do
    @max_depth 131_072

    # {head of an array, map or tag with one nested item, what follows the item}
    @nesting [
      {<<0x81>>, ""},
      {<<0x9B, 1::64>>, ""},
      {<<0x9F>>, <<0xFF>>},
      # The nested item is the value and then the key of a map.
      {<<0xA1, 0x00>>, ""},
      {<<0xBF, 0x00>>, <<0xFF>>},
      {<<0xA1>>, <<0x00>>},
      {<<0xBF>>, <<0x00, 0xFF>>},
      {<<0xC6>>, ""},
      {<<0xD9, 0xD9, 0xF7>>, ""}
    ]

    defp nest({head, tail}, depth, item),
      do: :binary.copy(head, depth) <> item <> :binary.copy(tail, depth)

    test "decodes arrays, maps and tags that are nested up to the limit" do
      for nesting <- @nesting, opts <- [[], [strict: true]] do
        assert {:ok, _value, <<7>>} = CBOR.decode(nest(nesting, @max_depth, <<0>>) <> <<7>>, opts)
      end

      # A string is not a level, and an empty array or map is one.
      nesting = hd(@nesting)
      assert {:ok, _value, ""} = CBOR.decode(nest(nesting, @max_depth, hex("5f 41 00 ff")))
      assert {:ok, _value, ""} = CBOR.decode(nest(nesting, @max_depth - 1, <<0x80>>))
      assert {:error, :nesting_too_deep} = CBOR.decode(nest(nesting, @max_depth, <<0x80>>))
      assert {:error, :nesting_too_deep} = CBOR.decode(nest(nesting, @max_depth, <<0xBF, 0xFF>>))
    end

    test "returns an error for arrays, maps and tags that are nested more" do
      for nesting <- @nesting, opts <- [[], [strict: true]] do
        assert CBOR.decode(nest(nesting, @max_depth + 1, <<0>>), opts) ==
                 {:error, :nesting_too_deep}
      end
    end

    test "counts arrays, maps and tags together" do
      heads = Enum.map_join(@nesting, fn {head, _tail} -> head end)
      levels = length(@nesting)
      nested = :binary.copy(heads, div(@max_depth, levels) + 1)

      assert CBOR.decode(nested <> <<0x80>>) == {:error, :nesting_too_deep}

      shallow = :binary.copy(heads, div(@max_depth, levels))
      assert CBOR.decode(shallow) == {:error, :unexpected_end_of_input}
    end

    test "returns an error for a lot of nesting without reading all of it" do
      for byte <- [0x81, 0x9F, 0xC6] do
        assert CBOR.decode(:binary.copy(<<byte>>, 5_000_000)) == {:error, :nesting_too_deep}
      end
    end

    test "does not count items that are next to each other" do
      nested = nest(hd(@nesting), @max_depth - 1, <<0>>)
      assert {:ok, [_, _, _], ""} = CBOR.decode(<<0x83>> <> nested <> nested <> nested)
      assert {:ok, map, ""} = CBOR.decode(<<0xA1>> <> nested <> nested)
      assert map_size(map) == 1

      # More items than the limit, at the same level.
      assert {:ok, list, ""} =
               CBOR.decode(<<0x9A, 200_000::32>> <> :binary.copy(<<0x80>>, 200_000))

      assert length(list) == 200_000
    end

    test "input that is cut short below the limit needs more input" do
      for nesting <- @nesting, opts <- [[], [strict: true]] do
        binary = nest(nesting, 100, <<0x42, 0, 0>>)

        for size <- 0..(byte_size(binary) - 1) do
          assert CBOR.decode(binary_part(binary, 0, size), opts) ==
                   {:error, :unexpected_end_of_input}
        end
      end

      for {head, _tail} = nesting <- @nesting do
        binary = nest(nesting, @max_depth, <<0x42, 0, 0>>)
        heads = byte_size(head) * @max_depth

        for size <- (heads - 3)..(heads + 2) do
          assert CBOR.decode(binary_part(binary, 0, size)) ==
                   {:error, :unexpected_end_of_input}
        end
      end
    end
  end

  describe "decode/2" do
    test "returns the input that follows the first data item" do
      assert CBOR.decode(hex("01 02 03")) == {:ok, 1, hex("02 03")}
      assert CBOR.decode(hex("81 01 ff")) == {:ok, [1], hex("ff")}
    end

    test "accepts arguments that are longer than needed" do
      assert CBOR.decode(hex("1800")) == {:ok, 0, ""}
      assert CBOR.decode(hex("1b0000000000000001")) == {:ok, 1, ""}
      assert CBOR.decode(hex("3b0000000000000000")) == {:ok, -1, ""}
      assert CBOR.decode(hex("5800")) == {:ok, bytes(""), ""}
      assert CBOR.decode(hex("9a00000001 01")) == {:ok, [1], ""}
      assert CBOR.decode(hex("d9 0001 00")) == {:ok, %Tag{tag: 1, value: 0}, ""}
    end

    test "decodes bignums with leading zeroes and empty bignums" do
      assert CBOR.decode(hex("c2 43 000001")) == {:ok, 1, ""}
      assert CBOR.decode(hex("c3 43 000001")) == {:ok, -2, ""}
      assert CBOR.decode(hex("c2 40")) == {:ok, 0, ""}
      assert CBOR.decode(hex("c3 40")) == {:ok, -1, ""}
      assert CBOR.decode(hex("c2 5f 41 01 41 00 ff")) == {:ok, 256, ""}
    end

    test "decodes binary16, binary32 and binary64 floats" do
      assert CBOR.decode(hex("f9 3555")) === {:ok, 0.333251953125, ""}
      assert CBOR.decode(hex("f9 03ff")) === {:ok, 0.00006097555160522461, ""}
      assert CBOR.decode(hex("f9 8001")) === {:ok, -5.960464477539063e-8, ""}
      assert CBOR.decode(hex("fa 00000001")) === {:ok, 1.401298464324817e-45, ""}
      assert CBOR.decode(hex("fa 3f800000")) === {:ok, 1.0, ""}
      assert CBOR.decode(hex("fb 0000000000000001")) === {:ok, 5.0e-324, ""}
      assert CBOR.decode(hex("f9 7c01")) == {:ok, @nan, ""}
      assert CBOR.decode(hex("fa ffc00001")) == {:ok, @nan, ""}
    end

    test "keeps tags with an unknown tag number" do
      assert CBOR.decode(hex("d9 0102 82 01 02")) == {:ok, %Tag{tag: 258, value: [1, 2]}, ""}

      assert CBOR.decode(hex("d8 79 80")) == {:ok, %Tag{tag: 121, value: []}, ""}

      assert CBOR.decode(hex("db ffffffffffffffff 00")) ==
               {:ok, %Tag{tag: 0xFFFF_FFFF_FFFF_FFFF, value: 0}, ""}
    end

    test "decodes nested tags" do
      assert CBOR.decode(hex("d9 d9f7 c2 41 01")) == {:ok, %Tag{tag: 55799, value: 1}, ""}
    end

    test "decodes deeply nested arrays" do
      depth = 10_000
      binary = :binary.copy(<<0x81>>, depth) <> <<0x80>>
      expected = Enum.reduce(1..depth, [], fn _, acc -> [acc] end)

      assert CBOR.decode(binary) == {:ok, expected, ""}
    end

    test "decodes map keys of any type" do
      assert CBOR.decode(hex("a3 4101 01 8102 02 a0 03")) ==
               {:ok, %{bytes(<<1>>) => 1, [2] => 2, %{} => 3}, ""}
    end

    test "rejects unknown options" do
      assert_raise ArgumentError, fn -> CBOR.decode(hex("00"), stric: true) end
    end
  end

  describe "decode/2 validity checks" do
    test "keeps the last entry of duplicate map keys unless strict" do
      for encoded <- ["a2 01 02 01 03", "bf 01 02 01 03 ff"] do
        assert CBOR.decode(hex(encoded)) == {:ok, %{1 => 3}, ""}
        assert CBOR.decode(hex(encoded), strict: true) == {:error, :duplicate_map_key}
      end
    end

    test "distinguishes keys that are different in the generic data model" do
      # 1, 1.0, "a" and h'61' are distinct map keys
      binary = hex("a4 01 00 f93c00 00 6161 00 4161 00")

      assert {:ok, map, ""} = CBOR.decode(binary, strict: true)
      assert map_size(map) == 4
    end

    test "accepts invalid UTF-8 in text strings unless strict" do
      assert CBOR.decode(hex("62 c0ae")) == {:ok, <<0xC0, 0xAE>>, ""}
      assert CBOR.decode(hex("62 c0ae"), strict: true) == {:error, :invalid_utf8}
      assert CBOR.decode(hex("63 eda080"), strict: true) == {:error, :invalid_utf8}
      assert CBOR.decode(hex("62 c3bc"), strict: true) == {:ok, "ü", ""}
    end

    test "requires every chunk of an indefinite-length text string to be valid UTF-8 when strict" do
      # The two bytes of "ü" split across two chunks
      binary = hex("7f 61c3 61bc ff")

      assert CBOR.decode(binary) == {:ok, "ü", ""}
      assert CBOR.decode(binary, strict: true) == {:error, :invalid_utf8}
      assert CBOR.decode(hex("7f 62c3bc 6161 ff"), strict: true) == {:ok, "üa", ""}
    end

    test "keeps tags with invalid content unless strict" do
      invalid = [
        # date/time that is not a text string or not an RFC 3339 date-time
        {"c0 01", 0, 1},
        {"c0 69 796573746572646179", 0, "yesterday"},
        # epoch-based date/time that is not a number
        {"c1 6161", 1, "a"},
        # bignums that are not byte strings
        {"c2 6161", 2, "a"},
        {"c3 01", 3, 1},
        # decimal fractions and bigfloats that are not [exponent, mantissa]
        {"c4 81 01", 4, [1]},
        {"c5 82 6161 01", 5, ["a", 1]},
        {"c4 01", 4, 1},
        # encoded CBOR data items that are not well-formed byte strings
        {"d818 01", 24, 1},
        {"d818 41 ff", 24, bytes(<<0xFF>>)},
        {"d818 42 0102", 24, bytes(<<1, 2>>)},
        # URIs, base64url, base64 and MIME messages that are not valid text
        {"d820 63 612062", 32, "a b"},
        {"d820 01", 32, 1},
        {"d821 64 41513d3d", 33, "AQ=="},
        {"d821 41 00", 33, bytes(<<0>>)},
        {"d822 62 4151", 34, "AQ"},
        {"d822 64 41523d3d", 34, "AR=="},
        {"d824 41 00", 36, bytes(<<0>>)}
      ]

      for {encoded, number, content} <- invalid do
        assert CBOR.decode(hex(encoded)) == {:ok, %Tag{tag: number, value: content}, ""},
               "decoding #{encoded}"

        assert CBOR.decode(hex(encoded), strict: true) ==
                 {:error, {:invalid_tag_content, number}},
               "decoding #{encoded} in strict mode"
      end
    end

    test "accepts tags with valid content when strict" do
      valid = [
        {"c0 74 323031332d30332d32315432303a30343a30305a", ~U[2013-03-21 20:04:00Z]},
        {"c1 1a514b67b0", %Tag{tag: 1, value: 1_363_896_240}},
        {"c1 f97c00", %Tag{tag: 1, value: @inf}},
        {"c4 82 21 196ab3", %Tag{tag: 4, value: [-2, 27315]}},
        {"c5 82 20 03", %Tag{tag: 5, value: [-1, 3]}},
        {"c4 82 21 c2 49 010000000000000000", %Tag{tag: 4, value: [-2, 0x1_0000_0000_0000_0000]}},
        {"d5 a1 01 4101", %Tag{tag: 21, value: %{1 => bytes(<<1>>)}}},
        {"d818 42 8100", %Tag{tag: 24, value: bytes(<<0x81, 0x00>>)}},
        {"d821 64 41514944", %Tag{tag: 33, value: "AQID"}},
        {"d821 62 4151", %Tag{tag: 33, value: "AQ"}},
        {"d822 64 41513d3d", %Tag{tag: 34, value: "AQ=="}},
        {"d824 60", %Tag{tag: 36, value: ""}},
        {"d9d9f7 01", %Tag{tag: 55799, value: 1}},
        {"d90102 82 01 02", %Tag{tag: 258, value: [1, 2]}}
      ]

      for {encoded, expected} <- valid do
        assert CBOR.decode(hex(encoded), strict: true) == {:ok, expected, ""},
               "decoding #{encoded}"
      end
    end

    test "rejects bignums where a tag needs an integer of major type 0 or 1 when strict" do
      cases = [
        {"c1 c2 41 01", 1, 1},
        {"c1 c3 41 01", 1, -2},
        {"c1 d802 41 01", 1, 1},
        {"d801 c2 41 01", 1, 1},
        {"c1 c2 5f 41 01 ff", 1, 1},
        {"c4 82 c2 41 01 02", 4, [1, 2]},
        {"c5 82 c3 41 01 02", 5, [-2, 2]},
        {"c4 9802 c2 41 01 02", 4, [1, 2]},
        {"c4 990002 c2 41 01 02", 4, [1, 2]},
        {"c5 9a00000002 c2 41 01 02", 5, [1, 2]},
        {"c5 9b0000000000000002 c2 41 01 02", 5, [1, 2]},
        {"c4 9f c2 41 01 02 ff", 4, [1, 2]},
        {"c5 9f db0000000000000002 41 01 02 ff", 5, [1, 2]},
        {"c4 82 c2 41 01 c2 41 02", 4, [1, 2]}
      ]

      for {encoded, number, content} <- cases, {prefix, suffix} <- [{"", ""}, {"9f", "ff"}] do
        binary = hex(prefix <> encoded <> suffix)
        tag = %Tag{tag: number, value: content}
        expected = if prefix == "", do: tag, else: [tag]

        assert CBOR.decode(binary) == {:ok, expected, ""}, "decoding #{encoded}"

        assert CBOR.decode(binary, strict: true) == {:error, {:invalid_tag_content, number}},
               "decoding #{encoded} in strict mode"
      end

      # Content that is not well-formed is still reported as such.
      assert CBOR.decode(hex("c1 c2 41"), strict: true) == {:error, :unexpected_end_of_input}

      assert CBOR.decode(hex("c4 82 c2 41 01"), strict: true) ==
               {:error, :unexpected_end_of_input}

      assert CBOR.decode(hex("c4 80 c2 41 01"), strict: true) ==
               {:error, {:invalid_tag_content, 4}}
    end

    test "accepts bignum mantissas and any array head in tags 4 and 5 when strict" do
      cases = [
        {"c4 82 21 c2 41 01", 4, [-2, 1]},
        {"c5 82 1b0000000000000001 c3 41 01", 5, [1, -2]},
        {"c4 9802 3800 02", 4, [-1, 2]},
        {"c4 990002 01 02", 4, [1, 2]},
        {"c5 9a00000002 01 02", 5, [1, 2]},
        {"c5 9b0000000000000002 01 c2 41 02", 5, [1, 2]},
        {"c4 9f 01 02 ff", 4, [1, 2]},
        {"c5 9f 01 c2 41 02 ff", 5, [1, 2]},
        {"c1 00", 1, 0},
        {"c1 20", 1, -1},
        {"c1 3bffffffffffffffff", 1, -18_446_744_073_709_551_616},
        {"c1 f93e00", 1, 1.5},
        {"c1 f97e00", 1, @nan}
      ]

      for {encoded, number, content} <- cases do
        expected = {:ok, %Tag{tag: number, value: content}, ""}
        assert CBOR.decode(hex(encoded)) === expected, "decoding #{encoded}"
        assert CBOR.decode(hex(encoded), strict: true) === expected, "decoding #{encoded}"
      end
    end

    test "accepts RFC 3339 date/time strings that have a DateTime when strict" do
      cases = [
        {"2013-03-21T20:04:00Z", ~U[2013-03-21 20:04:00Z]},
        {"1985-04-12T23:20:50.52Z", ~U[1985-04-12 23:20:50.52Z]},
        {"1996-12-19T16:39:57-08:00", ~U[1996-12-20 00:39:57Z]},
        {"1937-01-01T12:00:27.87+00:20", ~U[1937-01-01 11:40:27.87Z]},
        {"2013-03-21T20:04:00.123456789Z", ~U[2013-03-21 20:04:00.123456Z]},
        {"2024-02-29T00:00:00+23:59", ~U[2024-02-28 00:01:00Z]},
        {"0000-01-01T00:00:00Z", ~U[0000-01-01 00:00:00Z]},
        {"0000-01-01T00:00:00+01:00", ~U[-0001-12-31 23:00:00Z]},
        {"9999-12-31T23:59:59Z", ~U[9999-12-31 23:59:59Z]}
      ]

      for {text, datetime} <- cases, opts <- [[], [strict: true]] do
        binary = tagged_text(0, text)
        assert CBOR.decode(binary, opts) === {:ok, datetime, ""}, "decoding #{text}"
      end
    end

    test "accepts RFC 3339 date/time strings that have no DateTime when strict" do
      for text <- [
            # leap seconds
            "2016-12-31T23:59:60Z",
            "1990-12-31T23:59:60Z",
            "1990-12-31T15:59:60-08:00",
            "2017-01-01T05:29:60.25+05:30",
            "2015-06-30T23:59:60Z",
            "2015-07-01T08:59:60+09:00",
            # lowercase
            "2013-03-21t20:04:00Z",
            "2013-03-21T20:04:00z",
            "2013-03-21t20:04:00.5z",
            "2016-12-31t23:59:60z",
            # unknown local offset
            "2013-03-21T20:04:00-00:00"
          ],
          opts <- [[], [strict: true]] do
        assert CBOR.decode(tagged_text(0, text), opts) == {:ok, %Tag{tag: 0, value: text}, ""},
               "decoding #{text}"
      end
    end

    test "rejects date/time strings that are not valid in RFC 3339 when strict" do
      for text <- [
            "",
            "2013-03-21",
            "2013-03-21T",
            "20:04:00Z",
            # separator, fraction, sign, offset
            "2013-03-21 20:04:00Z",
            "2013-03-21_20:04:00Z",
            "2013-03-21T20:04:00,5Z",
            "2013-03-21T20:04:00.Z",
            "2013-03-21T20:04:00.5.5Z",
            "+2013-03-21T20:04:00Z",
            "-2013-03-21T20:04:00Z",
            "-0000-01-01T00:00:00Z",
            "2013-03-21T20:04:00",
            "2013-03-21T20:04:00.5",
            "2013-03-21T20:04:00+01",
            "2013-03-21T20:04:00+0100",
            "2013-03-21T20:04:00+01:00:00",
            "2013-03-21T20:04:00+24:00",
            "2013-03-21T20:04:00+00:60",
            "2013-03-21T20:04:00+1 :00",
            "2013-03-21T20:04:00+-1:00",
            "2013-03-21T20:04:00-00:+0",
            "2013-03-21t20:04:00-+1:00",
            "2013-03-21T20:04:00ZZ",
            "2013-03-21T20:04:00Z ",
            " 2013-03-21T20:04:00Z",
            # format
            "20130321T200400Z",
            "2013-3-21T20:04:00Z",
            "12013-03-21T20:04:00Z",
            "013-03-21T20:04:00Z",
            "2013-03-21T20:04Z",
            "2013-W12-4T20:04:00Z",
            "2013/03/21T20:04:00Z",
            "２013-03-21T20:04:00Z",
            # ranges
            "2013-00-21T20:04:00Z",
            "2013-13-21T20:04:00Z",
            "2013-03-00T20:04:00Z",
            "2013-02-30T20:04:00Z",
            "2013-02-29t20:04:00z",
            "1900-02-29T20:04:00Z",
            "2013-04-31t20:04:00z",
            "2013-03-21T24:00:00Z",
            "2013-03-21t20:60:00z",
            "2013-03-21T20:04:61Z",
            "2013-03-21T20:04:99z",
            # second 60 where there is no leap second
            "2013-03-21T20:04:60Z",
            "2013-03-21T23:59:60Z",
            "2016-12-31T23:58:60Z",
            "2016-12-31T22:59:60Z",
            "2016-12-31T23:59:60+01:00",
            "2016-12-30T23:59:60Z",
            "2015-06-31T23:59:60Z",
            "2016-13-31T23:59:60Z",
            "2016-12-31T23:59:60",
            "2016-12-31 23:59:60Z"
          ] do
        assert CBOR.decode(tagged_text(0, text), strict: true) ==
                 {:error, {:invalid_tag_content, 0}},
               "decoding #{text}"
      end
    end

    test "decodes date/time strings that are not valid in RFC 3339 unless strict" do
      for {text, datetime} <- [
            {"2013-03-21 20:04:00Z", ~U[2013-03-21 20:04:00Z]},
            {"2013-03-21T20:04:00,5Z", ~U[2013-03-21 20:04:00.5Z]},
            {"+2013-03-21T20:04:00Z", ~U[2013-03-21 20:04:00Z]},
            {"-2013-03-21T20:04:00Z", ~U[-2013-03-21 20:04:00Z]},
            {"2013-03-21T20:04:00+0100", ~U[2013-03-21 19:04:00Z]}
          ] do
        assert CBOR.decode(tagged_text(0, text)) === {:ok, datetime, ""}
      end
    end

    test "decodes date/time strings with an offset as UTC" do
      # 0("2013-03-21T22:04:00+02:00")
      binary = <<0xC0, 0x78, 25>> <> "2013-03-21T22:04:00+02:00"

      assert CBOR.decode(binary) == {:ok, ~U[2013-03-21 20:04:00Z], ""}
    end
  end

  describe "encode/2" do
    test "uses the shortest argument for integers, lengths and tag numbers" do
      cases = [
        {23, "17"},
        {24, "1818"},
        {255, "18ff"},
        {256, "190100"},
        {65_535, "19ffff"},
        {65_536, "1a00010000"},
        {4_294_967_295, "1affffffff"},
        {4_294_967_296, "1b0000000100000000"},
        {-24, "37"},
        {-25, "3818"},
        {-256, "38ff"},
        {-257, "390100"},
        {-65_537, "3a00010000"},
        {-4_294_967_297, "3b0000000100000000"},
        {String.duplicate("a", 24), "7818" <> String.duplicate("61", 24)},
        {bytes(:binary.copy(<<0>>, 256)), "590100" <> String.duplicate("00", 256)},
        {List.duplicate(0, 24), "9818" <> String.duplicate("00", 24)},
        {%Tag{tag: 258, value: []}, "d9010280"},
        {%Tag{tag: 0x1_0000_0000, value: 0}, "db000000010000000000"}
      ]

      for {value, encoded} <- cases do
        assert CBOR.encode(value) == hex(encoded), "encoding #{inspect(value)}"
      end
    end

    test "encodes integers beyond 64 bits as bignums" do
      assert CBOR.encode(0x1_0000_0000_0000_0000_0000) == hex("c2 4b 0100000000000000000000")
      assert CBOR.encode(-0x1_0000_0000_0000_0000_0001) == hex("c3 4b 0100000000000000000000")
    end

    test "encodes floats in the shortest format that preserves their value" do
      cases = [
        # RFC 8949 §4.1 and §4.2.1
        {5.5, "f94580"},
        {5555.5, "fa45ad9c00"},
        {1_000_000.5, "fa49742408"},
        # binary16 limits
        {65505.0, "fa477fe100"},
        {65536.0, "fa47800000"},
        {6.103515625e-5, "f90400"},
        {6.097555160522461e-5, "f903ff"},
        {1.7881393432617188e-7, "f90003"},
        {2.9802322387695312e-8, "fa33000000"},
        {-5.960464477539063e-8, "f98001"},
        # binary32 limits
        {1.401298464324817e-45, "fa00000001"},
        {1.1754942106924411e-38, "fa007fffff"},
        {1.1754943508222875e-38, "fa00800000"},
        {7.006492321624085e-46, "fb3690000000000000"},
        {3.402823669209385e+38, "fb47f0000000000000"},
        {0.1, "fb3fb999999999999a"},
        {5.0e-324, "fb0000000000000001"},
        {1.7976931348623157e+308, "fb7fefffffffffffff"}
      ]

      for {float, encoded} <- cases do
        assert CBOR.encode(float) == hex(encoded), "encoding #{float}"
        assert CBOR.decode(hex(encoded)) === {:ok, float, ""}
      end
    end

    test "encodes simple values" do
      assert CBOR.encode(%Tag{tag: :simple, value: 0}) == hex("e0")
      assert CBOR.encode(%Tag{tag: :simple, value: 19}) == hex("f3")
      assert CBOR.encode(%Tag{tag: :simple, value: 32}) == hex("f820")
      assert CBOR.encode(:__undefined__) == hex("f7")
    end

    test "encodes atoms as text strings and tuples as arrays" do
      assert CBOR.encode(:query) == hex("65 7175657279")
      assert CBOR.encode({1, "a"}) == hex("82 01 6161")
      assert CBOR.encode(a: 1) == hex("81 82 6161 01")
    end

    test "encodes date/times with fractional seconds" do
      datetime = DateTime.from_naive!(~N[2013-03-21 20:04:00.250], "Etc/UTC")

      assert CBOR.encode(datetime) == <<0xC0, 0x78, 24>> <> "2013-03-21T20:04:00.250Z"
    end

    test "sorts map keys bytewise when deterministic (RFC 8949 §4.2.1)" do
      keys = [10, 100, -1, "z", "aa", [100], [-1], false]
      map = Map.new(keys, &{&1, 0})

      expected = hex("a8 0a00 186400 2000 617a00 62616100 81186400 812000 f400")

      assert CBOR.encode(map, deterministic: true) == expected
    end

    test "sorts map keys length-first when deterministic: :length_first (RFC 8949 §4.2.3)" do
      keys = [10, -1, false, 100, "z", [-1], "aa", [100]]
      map = Map.new(keys, &{&1, 0})

      expected = hex("a8 0a00 2000 f400 186400 617a00 812000 62616100 81186400")

      assert CBOR.encode(map, deterministic: :length_first) == expected
    end

    test "sorts the keys of nested maps when deterministic" do
      map = %{"b" => %{"aa" => 1, "z" => 2}, "a" => [%{-1 => 0, 1 => 0}]}

      assert CBOR.encode(map, deterministic: true) ==
               hex("a2 6161 81a2 0100 2000 6162 a2 617a02 62616101")

      assert CBOR.encode(map, deterministic: :length_first) ==
               hex("a2 6161 81a2 0100 2000 6162 a2 617a02 62616101")
    end

    test "sorts the keys of maps with more than 32 keys when deterministic" do
      map = Map.new(0..99, &{&1, &1})

      assert {:ok, ^map, ""} = CBOR.decode(CBOR.encode(map))

      assert CBOR.encode(map, deterministic: true) ==
               IO.iodata_to_binary([
                 hex("b864"),
                 Enum.map(0..99, &[CBOR.encode(&1), CBOR.encode(&1)])
               ])
    end

    test "raises when map keys encode to the same bytes" do
      maps = [
        %{:a => 1, "a" => 2},
        %{1 => 0, :a => 1, "b" => 2, "a" => 2},
        %{[1] => 1, {1} => 2},
        %{{:a} => 1, ["a"] => 2},
        %{%{a: 1} => 1, %{"a" => 1} => 2},
        %{0x1_0000_0000_0000_0000 => 1, %Tag{tag: 2, value: bytes(<<1, 0::64>>)} => 2},
        %{false => 1, %Tag{tag: :simple, value: 20} => 2},
        %{%Tag{tag: :simple, value: 22} => 1, nil => 2, 1 => 1},
        %{
          ~U[2013-03-21 20:04:00Z] => 1,
          %Tag{tag: 0, value: "2013-03-21T20:04:00Z"} => 2
        },
        %{URI.new!("http://a") => 1, %Tag{tag: 32, value: "http://a"} => 2},
        %{%Tag{tag: 258, value: [:a]} => 1, %Tag{tag: 258, value: ["a"]} => 2},
        Map.merge(Map.new(1..100, &{&1, &1}), %{:a => 1, "a" => 2})
      ]

      for map <- maps,
          value <- [map, [map], %{"x" => map}, %{map => 1}, %Tag{tag: 121, value: {map}}],
          opts <- [[], [deterministic: true], [deterministic: :length_first]] do
        assert_raise ArgumentError, ~r/more than one key/, fn -> CBOR.encode(value, opts) end
      end
    end

    # The order of the keys of a map with more than 32 entries depends on their hashes.
    test "raises when keys of a large map encode to the same bytes, whatever their order" do
      for n <- 1..50 do
        integers = Map.new(1..40, &{&1 + n, 0})

        for keys <- [
              [:"key#{n}", "key#{n}"],
              [false, %Tag{tag: :simple, value: 20}],
              [true, %Tag{tag: :simple, value: 21}],
              [nil, %Tag{tag: :simple, value: 22}],
              [[n], {n}]
            ] do
          map = Map.merge(integers, Map.new(keys, &{&1, 0}))
          assert_raise ArgumentError, ~r/more than one key/, fn -> CBOR.encode(map) end
          assert map |> Map.delete(hd(keys)) |> CBOR.encode() |> is_binary()
        end
      end
    end

    test "encodes maps with keys of several types that encode to different bytes" do
      maps = [
        %{:a => 1, "b" => 2},
        %{:a => 1, "b" => 2, bytes("a") => 3},
        %{[1] => 1, {2} => 2, [1, 2] => 3},
        %{1 => 1, 1.0 => 2, "1" => 3, bytes("1") => 4},
        %{nil => 1, "nil" => 2},
        %{0x1_0000_0000_0000_0000 => 1, 0x1_0000_0000_0000_0001 => 2, -1 => 3},
        %{{:a} => 1, :a => 2}
      ]

      for map <- maps do
        expected =
          for {key, value} <- Enum.to_list(map), into: <<0xA0 + map_size(map)>> do
            CBOR.encode(key) <> CBOR.encode(value)
          end

        assert CBOR.encode(map) == expected
        assert {:ok, decoded, ""} = CBOR.decode(expected, strict: true)
        assert map_size(decoded) == map_size(map)
      end
    end

    test "raises for text that is not valid UTF-8" do
      for text <- [<<0xFF>>, "a" <> <<0xC3>>, <<0xC0, 0xAE>>, <<0xED, 0xA0, 0x80>>],
          value <- [
            text,
            [text],
            {1, text},
            %{text => 1},
            %{1 => text},
            %Tag{tag: 0, value: text},
            %Tag{tag: 121, value: [text]},
            %URI{path: text}
          ],
          opts <- [[], [deterministic: true], [deterministic: :length_first]] do
        assert_raise ArgumentError, ~r/not valid UTF-8/, fn -> CBOR.encode(value, opts) end
      end
    end

    test "does not check the UTF-8 of byte strings" do
      assert CBOR.encode(bytes(<<0xFF>>)) == hex("41ff")
      assert CBOR.encode(%{bytes(<<0xFF>>) => bytes(<<0xC3>>)}) == hex("a1 41ff 41c3")
    end

    test "encodes valid UTF-8 in text strings and atoms" do
      assert CBOR.encode("ü") == hex("62 c3bc")
      assert CBOR.encode(:ü) == hex("62 c3bc")
      assert CBOR.encode(:erlang.binary_to_atom(<<0xFC>>, :latin1)) == hex("62 c3bc")
      assert CBOR.encode(<<0>>) == hex("61 00")
    end

    test "raises for date/times with a year outside of -9999..9999" do
      for year <- [10_000, 123_456, -10_000, -123_456], value <- [:utc, :offset] do
        datetime = %{~U[2013-03-21 20:04:00Z] | year: year}

        datetime =
          if value == :utc,
            do: datetime,
            else: %{datetime | utc_offset: 3600, zone_abbr: "CET", time_zone: "Europe/Paris"}

        assert_raise ArgumentError, ~r/its year is not in/, fn -> CBOR.encode(datetime) end
        assert_raise ArgumentError, fn -> CBOR.encode([%{1 => datetime}], deterministic: true) end
      end
    end

    test "encodes date/times with each year that decode/2 returns" do
      for {text, size} <- [
            {"0000-01-01T00:00:00Z", 0x74},
            {"9999-12-31T23:59:59Z", 0x74},
            {"-0001-12-31T23:00:00Z", 0x75},
            {"-9999-01-01T00:00:00Z", 0x75}
          ] do
        binary = <<0xC0, size>> <> text
        assert {:ok, %DateTime{} = datetime, ""} = CBOR.decode(binary)
        assert CBOR.encode(datetime) == binary
      end

      # Also what strict mode returns.
      binary = <<0xC0, 0x78, 25>> <> "0000-01-01T00:00:00+01:00"
      assert {:ok, datetime, ""} = CBOR.decode(binary, strict: true)
      assert CBOR.encode(datetime) == <<0xC0, 0x75>> <> "-0001-12-31T23:00:00Z"
    end

    test "raises for terms that have no CBOR representation" do
      for value <- [
            self(),
            make_ref(),
            fn -> :ok end,
            <<1::3>>,
            ~D[2013-03-21],
            %Tag{tag: :bytes, value: 1},
            %Tag{tag: :float, value: 1.0},
            %Tag{tag: :simple, value: 24},
            %Tag{tag: :simple, value: 31},
            %Tag{tag: :simple, value: 256},
            %Tag{tag: -1, value: 0},
            %Tag{tag: 0x1_0000_0000_0000_0000, value: 0},
            %Tag{tag: :other, value: 0},
            [1 | 2]
          ] do
        assert_raise ArgumentError, fn -> CBOR.encode(value) end
      end
    end

    test "rejects invalid options" do
      assert_raise ArgumentError, fn -> CBOR.encode(1, deterministic: :yes) end
      assert_raise ArgumentError, fn -> CBOR.encode(1, determinstic: true) end
    end
  end

  describe "round trips" do
    test "random data items survive encoding and decoding" do
      :rand.seed(:exsss, {1, 2, 3})

      for _ <- 1..2_000 do
        value = random_item(3)

        for opts <- [[], [deterministic: true], [deterministic: :length_first]] do
          encoded = CBOR.encode(value, opts)
          assert {:ok, decoded, ""} = CBOR.decode(encoded, strict: true)
          assert decoded === value, "round trip of #{inspect(value)} with #{inspect(opts)}"
          assert CBOR.encode(decoded, opts) == encoded
        end
      end
    end
  end

  defp random_item(depth) do
    case :rand.uniform(if depth > 0, do: 12, else: 8) do
      1 -> random_integer()
      2 -> random_float()
      3 -> bytes(:crypto.strong_rand_bytes(:rand.uniform(40) - 1))
      4 -> random_text()
      5 -> Enum.random([false, true, nil, :__undefined__, @inf, @neg_inf, @nan])
      6 -> %Tag{tag: :simple, value: Enum.random(Enum.concat(0..19, 32..255))}
      7 -> random_integer()
      8 -> random_text()
      9 -> Enum.map(1..:rand.uniform(6), fn _ -> random_item(depth - 1) end)
      10 -> Map.new(1..:rand.uniform(6), fn _ -> {random_key(), random_item(depth - 1)} end)
      11 -> %Tag{tag: random_tag_number(), value: random_item(depth - 1)}
      12 -> []
    end
  end

  # Map keys are kept to types for which Elixir and CBOR agree on equality.
  defp random_key do
    case :rand.uniform(4) do
      1 -> random_integer()
      2 -> random_text()
      3 -> bytes(:crypto.strong_rand_bytes(:rand.uniform(5)))
      4 -> [random_integer()]
    end
  end

  defp random_integer do
    Enum.random([
      :rand.uniform(30) - 15,
      :rand.uniform(70_000) - 35_000,
      :rand.uniform(0x1_0000_0000_0000_0000) - 1,
      -:rand.uniform(0x1_0000_0000_0000_0000),
      :rand.uniform(1 <<< 100) + 0xFFFF_FFFF_FFFF_FFFF,
      -:rand.uniform(1 <<< 100) - 0x1_0000_0000_0000_0000
    ])
  end

  # Random bit patterns in binary16, binary32 and binary64, skipping the
  # non-finite values that decode to %Tag{}.
  defp random_float do
    bits =
      case :rand.uniform(3) do
        1 -> <<0xF9, :rand.uniform(0x10000) - 1::16>>
        2 -> <<0xFA, :rand.uniform(0x1_0000_0000) - 1::32>>
        3 -> <<0xFB, :rand.uniform(0x1_0000_0000_0000_0000) - 1::64>>
      end

    case CBOR.decode(bits) do
      {:ok, float, ""} when is_float(float) -> float
      {:ok, %Tag{tag: :float}, ""} -> random_float()
    end
  end

  defp random_text do
    1..:rand.uniform(10)
    |> Enum.map(fn _ ->
      Enum.random([?a..?z, 0xA0..0x2FF, 0x4E00..0x9FFF, 0x10000..0x1F64F]) |> Enum.random()
    end)
    |> List.to_string()
  end

  # Tags 0, 2, 3 and 32 decode to Elixir types, and tags 1, 4, 5, 24 and 33 to
  # 36 restrict their content, so they are left out here.
  defp random_tag_number do
    Enum.random([21, 22, 23, 30, 121, 258, 1280, 55799, 0xFFFF_FFFF_FFFF_FFFF])
  end
end

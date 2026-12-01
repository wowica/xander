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

    test "raises when deterministic map keys encode to the same bytes" do
      assert_raise ArgumentError, ~r/more than one key/, fn ->
        CBOR.encode(%{:a => 1, "a" => 2}, deterministic: true)
      end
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

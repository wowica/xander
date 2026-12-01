defmodule Xander.Query.ResponseTest do
  use ExUnit.Case

  alias Xander.CBOR
  alias Xander.Query.Response

  doctest Xander.Query.Response

  # Parses fixed bytes, so that these tests do not depend on the encoder.
  defp parse(hex) do
    payload = hex |> String.replace(" ", "") |> Base.decode16!(case: :lower)
    Response.parse_response(<<0::32, 1::1, 7::15, byte_size(payload)::16, payload::binary>>)
  end

  @hash "a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f90"

  describe "parse_response/1 with the reply to" do
    test "get_current_tip" do
      # [4, [123456789, h'...32 bytes...']]
      assert parse("82 04 82 1a075bcd15 5820" <> @hash) == {:ok, {123_456_789, @hash}}
      # A slot in 8 bytes: 2^32.
      assert parse("82 04 82 1b0000000100000000 5820" <> @hash) == {:ok, {4_294_967_296, @hash}}
      assert parse("82 04 82 00 5820" <> @hash) == {:ok, {0, @hash}}
      # The array and the hash have an indefinite length.
      assert parse("82 04 9f 1a075bcd15 5f 5820" <> @hash <> "ff ff") ==
               {:ok, {123_456_789, @hash}}
    end

    # It looks like a block height, but it has a hash.
    test "get_current_tip for slot 1" do
      assert parse("82 04 82 01 5820" <> @hash) == {:ok, {1, @hash}}
    end

    test "get_current_tip at the origin" do
      assert parse("82 04 80") == {:ok, []}
    end

    test "get_current_block_height" do
      # [4, [1, 11223344]]
      assert parse("82 04 82 01 1a00ab4130") == {:ok, 11_223_344}
      assert parse("82 04 82 01 00") == {:ok, 0}
      assert parse("82 04 9f 01 1a00ab4130 ff") == {:ok, 11_223_344}
    end

    test "get_current_block_height at the origin" do
      assert parse("82 04 81 00") == {:ok, 0}
    end

    test "get_epoch_number" do
      # [4, [512]]
      assert parse("82 04 81 190200") == {:ok, 512}
      assert parse("82 04 81 00") == {:ok, 0}
      assert parse("82 04 9f 190200 ff") == {:ok, 512}
    end

    test "get_current_era" do
      # [4, 6]
      assert parse("82 04 06") == {:ok, 6}
    end

    test "another query" do
      # A byte string, also with an indefinite length.
      tag = %CBOR.Tag{tag: :bytes, value: <<1, 2, 3>>}
      assert parse("82 04 43010203") == {:ok, tag}
      assert parse("82 04 5f 4101 420203 ff") == {:ok, tag}
      # Arrays that are no tip, block height or epoch.
      assert parse("82 04 82 02 05") == {:ok, [2, 5]}
      assert parse("82 04 83 01 02 03") == {:ok, [1, 2, 3]}
      assert parse("82 04 62 6869") == {:ok, "hi"}
      assert parse("82 04 f6") == {:ok, nil}
    end
  end

  describe "parse_response/1 returns an error for" do
    test "an incomplete payload" do
      reply = "820482011a00ab4130"

      for size <- 0..(div(byte_size(reply), 2) - 1) do
        assert parse(binary_part(reply, 0, size * 2)) == {:error, :error_decoding_cbor}
      end

      # A hash that is cut short.
      assert parse("82 04 82 00 5820 a1b2") == {:error, :error_decoding_cbor}
      # An indefinite-length array that does not end.
      assert parse("82 04 9f 190200") == {:error, :error_decoding_cbor}
    end

    test "a payload that is not well-formed" do
      # A break, reserved additional information, and a tag with an indefinite length.
      # The break alone used to raise.
      for hex <- ["ff", "82 04 ff", "1c", "82 04 fc", "82 04 df", "82 04 a1 01 ff"] do
        assert parse(hex) == {:error, :error_decoding_cbor}
      end
    end

    test "bytes after the reply" do
      for reply <- [
            "82 04 06",
            "82 04 82 01 1a00ab4130",
            "82 04 81 190200",
            "82 04 82 00 5820" <> @hash,
            # Not a reply either.
            "81 01"
          ],
          rest <- ["00", "ff", "82 04 06", "a1"] do
        assert parse(reply <> rest) == {:error, :error_decoding_cbor}
      end

      # Tag 0 of a boolean, and a byte.
      assert parse("82 04 c0f5 00") == {:error, :error_decoding_cbor}
      # A second segment after the reply, with its own header.
      assert parse("82 04 06 00000000 8007 0003 82 04 06") == {:error, :error_decoding_cbor}
    end

    test "a message that is not a response" do
      # MsgAcquired, MsgFailure [2, 0], MsgQuery, MsgRelease, MsgDone, an integer and text.
      # A response is [4, result], so [4] and [4, 1, 2] are not one.
      for hex <-
            ["81 01", "82 02 00", "82 03 06", "81 05", "81 07", "06", "62 6869"] ++
              ["80", "81 04", "83 04 01 02", "a0"] do
        assert parse(hex) == {:error, :invalid_cbor}
      end
    end

    test "nil and other input that has no header" do
      assert Response.parse_response(nil) == {:error, :invalid_input}
      assert Response.parse_response(:closed) == {:error, :invalid_input}
      assert Response.parse_response("") == {:error, :invalid_format}
      assert Response.parse_response(<<0::56>>) == {:error, :invalid_format}
    end
  end
end

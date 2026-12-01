defmodule Xander.ChainSync.ResponseTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Xander.CBOR
  alias Xander.ChainSync.Response

  alias Xander.ChainSync.Response.{
    AwaitReply,
    Block,
    Header,
    IntersectFound,
    IntersectNotFound,
    RollBackward,
    RollForward
  }

  @encoded_cbor_data_tag 24

  describe "decode/1" do
    test "decodes AwaitReply response" do
      cbor_data = CBOR.encode([1])

      assert {:ok, %AwaitReply{}} = Response.decode(cbor_data)
    end

    test "decodes RollForward response with header and tip" do
      # Conway era header
      block_number = 12345
      block_body_size = 6789

      header_content = [
        7,
        [[[block_number, 1, 2, 3, 4, 5, block_body_size, 7, 8, 9], []], [], [], %{}, []]
      ]

      header_bytes = CBOR.encode(header_content)

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{
          tag: :bytes,
          value: header_bytes
        }
      }

      # Build tip block
      slot_number = 54321
      block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [slot_number, %CBOR.Tag{tag: :bytes, value: block_bytes}],
        100
      ]

      cbor_data = CBOR.encode([2, header, tip])

      assert {:ok, %RollForward{header: parsed_header, tip: parsed_tip}} =
               Response.decode(cbor_data)

      assert %Header{
               block_number: ^block_number,
               block_body_size: ^block_body_size,
               bytes: ^header_bytes
             } = parsed_header

      assert %Block{
               slot_number: ^slot_number,
               bytes: ^block_bytes
             } = parsed_tip

      assert parsed_tip.hash == Base.encode16(block_bytes, case: :lower)
    end

    test "decodes RollBackward response with point and tip" do
      # Build point
      point_slot_number = 11111
      point_block_bytes = :crypto.strong_rand_bytes(32)

      point = [
        point_slot_number,
        %CBOR.Tag{tag: :bytes, value: point_block_bytes}
      ]

      # Build tip block
      tip_slot_number = 22222
      tip_block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [tip_slot_number, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
        200
      ]

      cbor_data = CBOR.encode([3, point, tip])

      assert {:ok, %RollBackward{point: parsed_point, tip: parsed_tip}} =
               Response.decode(cbor_data)

      assert %Block{
               slot_number: ^point_slot_number,
               bytes: ^point_block_bytes
             } = parsed_point

      assert parsed_point.hash == Base.encode16(point_block_bytes, case: :lower)

      assert %Block{
               slot_number: ^tip_slot_number,
               bytes: ^tip_block_bytes
             } = parsed_tip
    end

    test "decodes RollBackward with empty point (origin)" do
      # Empty point represents origin
      point = []

      # Build tip block
      tip_slot_number = 33333
      tip_block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [tip_slot_number, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
        300
      ]

      cbor_data = CBOR.encode([3, point, tip])

      assert {:ok, %RollBackward{point: parsed_point, tip: parsed_tip}} =
               Response.decode(cbor_data)

      # Empty point returns empty map
      assert parsed_point == %{}

      assert %Block{slot_number: ^tip_slot_number} = parsed_tip
    end

    test "decodes IntersectFound response" do
      # Build point
      point_slot_number = 44444
      point_block_bytes = :crypto.strong_rand_bytes(32)

      point = [
        point_slot_number,
        %CBOR.Tag{tag: :bytes, value: point_block_bytes}
      ]

      # Build tip block
      tip_slot_number = 55555
      tip_block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [tip_slot_number, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
        400
      ]

      cbor_data = CBOR.encode([5, point, tip])

      assert {:ok, %IntersectFound{point: parsed_point, tip: parsed_tip}} =
               Response.decode(cbor_data)

      assert %Block{
               slot_number: ^point_slot_number,
               bytes: ^point_block_bytes
             } = parsed_point

      assert %Block{
               slot_number: ^tip_slot_number,
               bytes: ^tip_block_bytes
             } = parsed_tip
    end

    test "decodes IntersectNotFound response with tip" do
      tip = [[150_000_000, %CBOR.Tag{tag: :bytes, value: <<7::256>>}], 400]

      assert {:ok, %IntersectNotFound{tip: %Block{slot_number: 150_000_000, bytes: <<7::256>>}}} =
               Response.decode(CBOR.encode([6, tip]))
    end

    test "decodes a tip at the origin as a tip with no slot and no hash" do
      tip = [[], 0]

      assert {:ok, %RollBackward{point: point, tip: tip1}} =
               Response.decode(CBOR.encode([3, [], tip]))

      assert {:ok, %IntersectFound{tip: tip2}} = Response.decode(CBOR.encode([5, [], tip]))
      assert {:ok, %IntersectNotFound{tip: tip3}} = Response.decode(CBOR.encode([6, tip]))
      assert [point, tip1, tip2, tip3] == [%{}, %{}, %{}, %{}]
    end

    test "returns an error for each malformed shape" do
      tip = [[1, %CBOR.Tag{tag: :bytes, value: <<1::256>>}], 1]
      block = fn bytes -> %CBOR.Tag{tag: 24, value: %CBOR.Tag{tag: :bytes, value: bytes}} end

      header = fn body -> CBOR.encode([7, [[body, []], [], [], %{}, []]]) end

      for {message, error} <- [
            # The header is not a tag with bytes.
            {[2, 1, tip], :invalid_header},
            {[2, %CBOR.Tag{tag: 24, value: "text"}, tip], :invalid_header},
            {[2, %CBOR.Tag{tag: 25, value: %CBOR.Tag{tag: :bytes, value: ""}}, tip],
             :invalid_header},
            # The block is invalid, or is cut off.
            {[2, block.(<<0xFF>>), tip], {:invalid_block, :unexpected_break}},
            {[2, block.(<<0x82, 0x07>>), tip], {:invalid_block, :unexpected_end_of_input}},
            {[2, block.(<<>>), tip], {:invalid_block, :unexpected_end_of_input}},
            # The block number and the slot are not integers.
            {[2, block.(header.(["1", 20, 2, 3, 4, 5, 4, 7, 8, 9])), tip], :unsupported_era},
            {[2, block.(header.([1, "20", 2, 3, 4, 5, 4, 7, 8, 9])), tip], :unsupported_era},
            # The tip has a different shape.
            {[3, [], 1], :invalid_tip},
            {[3, [], []], :invalid_tip},
            {[3, [], [[1, 2], 1]], :invalid_tip},
            {[3, [], [[], "0"]], :invalid_tip},
            {[3, [], [[], -1]], :invalid_tip},
            {[3, [], [[-1, %CBOR.Tag{tag: :bytes, value: <<1::256>>}], 1]], :invalid_tip},
            {[3, [], [[1, %CBOR.Tag{tag: :bytes, value: <<1::248>>}], 1]], :invalid_tip},
            {[6, 1], :invalid_tip},
            # The point has a different shape.
            {[3, 1, tip], :invalid_point},
            {[3, [1], tip], :invalid_point},
            {[3, [1, 2], tip], :invalid_point},
            {[3, ["1", %CBOR.Tag{tag: :bytes, value: <<1::256>>}], tip], :invalid_point},
            {[3, [-1, %CBOR.Tag{tag: :bytes, value: <<1::256>>}], tip], :invalid_point},
            {[3, [1, %CBOR.Tag{tag: :bytes, value: ""}], tip], :invalid_point},
            {[3, [1, %CBOR.Tag{tag: :bytes, value: <<1::248>>}], tip], :invalid_point},
            {[5, [1, %CBOR.Tag{tag: :bytes, value: <<1::264>>}], tip], :invalid_point},
            {[5, %{}, tip], :invalid_point}
          ] do
        capture_log(fn ->
          assert Response.decode(CBOR.encode(message)) == {:error, error}
        end)
      end
    end

    # These made the decoder raise, and that stopped the process.
    test "returns an error for a message with a URI or a bignum that can't be decoded" do
      uri = <<0xD8, 32, 0x61, 0xFF>>
      assert {:error, :unknown_response} = Response.decode(<<0x81, uri::binary>>)
      assert {:error, :invalid_point} = Response.decode(<<0x83, 3, uri::binary, 0x82, 0x80, 0>>)
      assert {:error, :invalid_tip} = Response.decode(<<0x83, 3, 0x80, uri::binary>>)

      bignum = <<0xC3, 0x5A, 600_000::32, :binary.copy(<<0xFF>>, 600_000)::binary>>

      assert {:error, {:invalid_cbor, :bignum_too_large}} =
               Response.decode(<<0x81, bignum::binary>>)
    end

    test "tells invalid CBOR from incomplete CBOR" do
      for bytes <- [<<0x1C>>, <<0x82, 0x03, 0x1E>>, <<0xFF>>, <<0x82, 0x03, 0xFF>>] do
        assert {:error, {:invalid_cbor, _reason}} = Response.decode(bytes)
      end

      message = CBOR.encode([3, [], [[], 0]])

      for size <- 0..(byte_size(message) - 1) do
        assert Response.decode(binary_part(message, 0, size)) == {:error, :incomplete_cbor_data}
      end
    end

    test "returns error for unknown response type" do
      cbor_data = CBOR.encode([99, "some", "data"])

      assert {:error, :unknown_response} = Response.decode(cbor_data)
    end

    test "returns error for incomplete CBOR data" do
      # Incomplete array (says 3 items but only has 2)
      incomplete_cbor = <<0x83, 0x01, 0x02>>

      assert {:error, :incomplete_cbor_data} = Response.decode(incomplete_cbor)
    end
  end

  describe "parse_response/1" do
    test "parses a valid multiplexed response" do
      # Create the CBOR payload (AwaitReply)
      cbor_payload = CBOR.encode([1])

      # Wrap in multiplexer format: timestamp (4 bytes) + mode/protocol (2 bytes) + size (2 bytes) + payload
      timestamp = <<0, 0, 0, 0>>
      mode_and_protocol = <<0, 2>>
      size = <<byte_size(cbor_payload)::big-16>>
      multiplexed_response = timestamp <> mode_and_protocol <> size <> cbor_payload

      assert {:ok, %AwaitReply{}} = Response.parse_response(multiplexed_response)
    end

    test "parses a multiplexed RollForward response" do
      block_number = 99999
      block_body_size = 88888

      header_content = [
        7,
        [[[block_number, 1, 2, 3, 4, 5, block_body_size, 7, 8, 9], []], [], [], %{}, []]
      ]

      header_bytes = CBOR.encode(header_content)

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{
          tag: :bytes,
          value: header_bytes
        }
      }

      # Build tip
      slot_number = 77777
      block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [slot_number, %CBOR.Tag{tag: :bytes, value: block_bytes}],
        500
      ]

      cbor_payload = CBOR.encode([2, header, tip])

      # Wrap in multiplexer format
      timestamp = <<0, 0, 0, 0>>
      mode_and_protocol = <<0, 2>>
      size = <<byte_size(cbor_payload)::big-16>>
      multiplexed_response = timestamp <> mode_and_protocol <> size <> cbor_payload

      assert {:ok, %RollForward{header: parsed_header, tip: parsed_tip}} =
               Response.parse_response(multiplexed_response)

      assert parsed_header.block_number == block_number
      assert parsed_header.block_body_size == block_body_size
      assert parsed_tip.slot_number == slot_number
    end

    test "returns error for invalid multiplexed format" do
      # Message too short (< 8 bytes)
      short_message = <<0, 0, 0, 0, 0>>

      assert {:error, "Failed to parse response"} = Response.parse_response(short_message)
    end

    test "returns error for nil input" do
      assert {:error, "Failed to parse response"} = Response.parse_response(nil)
    end
  end

  describe "era-aware header parsing" do
    defp roll_forward(era_index, header_body),
      do: roll_forward_of(CBOR.encode([era_index, [[header_body, []], [], [], %{}, []]]))

    defp roll_forward_of(header_bytes) do
      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{tag: :bytes, value: header_bytes}
      }

      tip = [[1, %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}], 1]
      CBOR.encode([2, header, tip])
    end

    # Babbage and Conway use the 10-field header body, with block_body_size at index 6.
    defp babbage_header_body(block_number, block_body_size),
      do: [block_number, 1, 2, 3, 4, 5, block_body_size, 7, 8, 9]

    # Alonzo uses the 15-field Shelley header body, with block_body_size at index 7.
    defp alonzo_header_body(block_number, block_body_size),
      do: [block_number, 1, 2, 3, 4, 5, 6, block_body_size, 8, 9, 10, 11, 12, 6, 0]

    defp roll_forward_for_era(era_index, block_number, block_body_size),
      do: roll_forward(era_index, babbage_header_body(block_number, block_body_size))

    defp alonzo_roll_forward(block_number, block_body_size),
      do: roll_forward(5, alonzo_header_body(block_number, block_body_size))

    test "decodes an alonzo era block (era index 5)" do
      assert {:ok, %RollForward{header: header}} =
               Response.decode(alonzo_roll_forward(6_236_060, 64_024))

      assert %Header{era: :alonzo, block_number: 6_236_060, block_body_size: 64_024} = header
    end

    test "rejects a block number, slot or size that is not an unsigned integer" do
      for {era_index, header_body, size_index} <- [
            {5, alonzo_header_body(10, 4), 7},
            {6, babbage_header_body(10, 4), 6},
            {7, babbage_header_body(10, 4), 6}
          ],
          index <- [0, 1, size_index] do
        decode_with = fn value ->
          Response.decode(roll_forward(era_index, List.replace_at(header_body, index, value)))
        end

        assert {:ok, %RollForward{}} = decode_with.(0)

        capture_log(fn ->
          for value <- [-1, "1", nil, 1.0, [], %CBOR.Tag{tag: :bytes, value: <<1>>}] do
            assert decode_with.(value) == {:error, :unsupported_era},
                   "era #{era_index}, field #{index}: #{inspect(value)}"
          end
        end)
      end
    end

    test "rejects an alonzo era block with a babbage header body" do
      log =
        capture_log(fn ->
          assert {:error, :unsupported_era} = Response.decode(roll_forward_for_era(5, 1, 1))
        end)

      assert log =~ "Could not parse block"
    end

    test "decodes a babbage era block (era index 6)" do
      assert {:ok, %RollForward{header: header}} =
               Response.decode(roll_forward_for_era(6, 13_012, 4))

      assert %Header{era: :babbage, block_number: 13_012, block_body_size: 4} = header
    end

    test "decodes a conway era block (era index 7)" do
      assert {:ok, %RollForward{header: header}} =
               Response.decode(roll_forward_for_era(7, 2_000_000, 1234))

      assert %Header{era: :conway, block_number: 2_000_000, block_body_size: 1234} = header
    end

    test "decodes the slot and the hash of the block" do
      for {era_index, header_body} <- [
            {5, alonzo_header_body(10, 4)},
            {6, babbage_header_body(10, 4)},
            {7, babbage_header_body(10, 4)}
          ] do
        assert {:ok, %RollForward{header: header}} =
                 Response.decode(roll_forward(era_index, header_body))

        # The hash of the header: [header_body, body_signature].
        expected_hash =
          [header_body, []]
          |> CBOR.encode()
          |> Xander.Blake2b.hash256()
          |> Base.encode16(case: :lower)

        assert %Header{slot_number: 1, hash: ^expected_hash} = header
      end
    end

    # One value can have several encodings in CBOR, and a decoded value does not
    # tell which one the node sent. The hash is of the bytes that the node sent.
    test "hashes the original bytes of a header that is not in the shortest encoding" do
      for {era, era_index, size} <- [{:alonzo, 5, 15}, {:babbage, 6, 10}, {:conway, 7, 10}],
          {name, raw_header} <- raw_headers(size) do
        # A decoded header does not give these bytes again.
        {:ok, header, ""} = CBOR.decode(raw_header)
        assert CBOR.encode(header) != raw_header, "#{name} is the shortest encoding"

        # [era_index, [header, bodies, witness sets, auxiliary data, invalid transactions]]
        block = <<0x82, era_index, 0x85, raw_header::binary, 0x80, 0x80, 0xA0, 0x80>>

        assert {:ok, %RollForward{header: header}} = Response.decode(roll_forward_of(block))
        assert %Header{era: ^era, block_number: 10, slot_number: 20, block_body_size: 4} = header

        expected_hash = raw_header |> Xander.Blake2b.hash256() |> Base.encode16(case: :lower)
        assert header.hash == expected_hash, "#{era}: #{name}"
      end
    end

    # Encodings of the header [header_body, signature] that are longer than
    # necessary. The header body has the given number of fields.
    defp raw_headers(size) do
      body_size_index = if size == 15, do: 7, else: 6

      # Block number, slot, hash of the previous block, and the other fields,
      # in the shortest encoding: integers below 24 and a byte string.
      hash = <<0x44, 0xAA, 0xBB, 0xCC, 0xDD>>
      fields = [<<10>>, <<20>>, hash | List.duplicate(<<0>>, size - 3)]
      fields = List.replace_at(fields, body_size_index, <<4>>)
      body = fn fields -> <<0x80 + size, Enum.join(fields)::binary>> end
      signature = <<0x42, 0x01, 0x02>>

      with_field = fn index, field ->
        <<0x82, body.(List.replace_at(fields, index, field))::binary, signature::binary>>
      end

      shortest_body = body.(fields)
      <<_array_header, items::binary>> = shortest_body

      [
        {"block number with 1 more byte", with_field.(0, <<0x18, 10>>)},
        {"slot with 2 more bytes", with_field.(1, <<0x19, 20::16>>)},
        {"slot with 4 more bytes", with_field.(1, <<0x1A, 20::32>>)},
        {"block body size with 8 more bytes", with_field.(body_size_index, <<0x1B, 4::64>>)},
        {"last field with 1 more byte", with_field.(size - 1, <<0x18, 0>>)},
        {"byte string with a 1-byte length", with_field.(2, <<0x58, 4, 0xAABBCCDD::32>>)},
        {"byte string with a 4-byte length", with_field.(2, <<0x5A, 4::32, 0xAABBCCDD::32>>)},
        {"indefinite-length byte string",
         with_field.(2, <<0x5F, 0x42, 0xAA, 0xBB, 0x42, 0xCC, 0xDD, 0xFF>>)},
        {"header body with a 1-byte length",
         <<0x82, 0x98, size, items::binary, signature::binary>>},
        {"indefinite-length header body", <<0x82, 0x9F, items::binary, 0xFF, signature::binary>>},
        {"signature with a 2-byte length", <<0x82, shortest_body::binary, 0x59, 2::16, 1, 2>>},
        {"header with a 2-byte length",
         <<0x99, 2::16, shortest_body::binary, signature::binary>>},
        {"indefinite-length header", <<0x9F, shortest_body::binary, signature::binary, 0xFF>>}
      ]
    end

    test "decodes the slot and the hash of a block from the preview network" do
      # Block 2344119 of the preview network.
      block_bytes =
        File.read!(Path.join(__DIR__, "../../fixtures/preview_conway_block_2344119.cbor"))

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{tag: :bytes, value: block_bytes}
      }

      tip = [[1, %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}], 1]

      assert {:ok, %RollForward{header: header}} = Response.decode(CBOR.encode([2, header, tip]))

      assert %Header{
               block_number: 2_344_119,
               slot_number: 55_817_869,
               hash: "042de2dfc51479af9b5947812c9ed21c0b91bb066defaf8aba67439d303639a3"
             } = header
    end

    test "decodes the transactions of a conway era block" do
      tx_hash = :crypto.strong_rand_bytes(32)
      address = <<0x60, 0::size(224)>>

      body = %{
        0 => %CBOR.Tag{tag: 258, value: [[%CBOR.Tag{tag: :bytes, value: tx_hash}, 2]]},
        1 => [%{0 => %CBOR.Tag{tag: :bytes, value: address}, 1 => 1_000_000}],
        2 => 0
      }

      header_bytes =
        CBOR.encode([7, [[babbage_header_body(1, 1), []], [body], [], %{}, []]])

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{tag: :bytes, value: header_bytes}
      }

      tip = [[1, %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}], 1]

      assert {:ok, %RollForward{header: %Header{era: :conway, transactions: [tx]}}} =
               Response.decode(CBOR.encode([2, header, tip]))

      assert %Xander.ChainSync.Transaction{valid?: true, inputs: [input], outputs: [output]} = tx
      assert input.tx_hash == Base.encode16(tx_hash, case: :lower)
      assert input.index == 2
      assert output.address == Xander.Address.encode(address)
      assert output.value == %{lovelace: 1_000_000, assets: %{}}
    end

    test "conway era blocks without transactions have an empty list of transactions" do
      assert {:ok, %RollForward{header: %Header{transactions: []}}} =
               Response.decode(roll_forward_for_era(7, 1, 1))
    end

    test "does not decode the transactions of alonzo and babbage era blocks" do
      assert {:ok, %RollForward{header: %Header{era: :babbage, transactions: nil}}} =
               Response.decode(roll_forward_for_era(6, 1, 1))

      assert {:ok, %RollForward{header: %Header{era: :alonzo, transactions: nil}}} =
               Response.decode(alonzo_roll_forward(1, 1))
    end

    test "returns an error for a conway era block with a malformed transaction body" do
      header_bytes =
        CBOR.encode([7, [[babbage_header_body(1, 1), []], [%{2 => 0}], [], %{}, []]])

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{tag: :bytes, value: header_bytes}
      }

      tip = [[1, %CBOR.Tag{tag: :bytes, value: :crypto.strong_rand_bytes(32)}], 1]

      log =
        capture_log(fn ->
          assert {:error, {:invalid_transactions, {:invalid_transaction_body, 0}}} =
                   Response.decode(CBOR.encode([2, header, tip]))
        end)

      assert log =~ "Could not decode block transactions"
    end

    test "rejects babbage and conway era blocks with a header body that has too few fields" do
      header_body = Enum.drop(babbage_header_body(1, 1), -1)

      log =
        capture_log(fn ->
          for era_index <- [6, 7] do
            assert {:error, :unsupported_era} =
                     Response.decode(roll_forward(era_index, header_body))
          end
        end)

      assert log =~ "Could not parse block"
    end

    test "rejects babbage and conway era blocks with a header body that has too many fields" do
      header_body = babbage_header_body(1, 1) ++ [10]

      log =
        capture_log(fn ->
          for era_index <- [6, 7] do
            assert {:error, :unsupported_era} =
                     Response.decode(roll_forward(era_index, header_body))
          end
        end)

      assert log =~ "Could not parse block"
    end

    test "rejects babbage and conway era blocks with an alonzo header body" do
      log =
        capture_log(fn ->
          for era_index <- [6, 7] do
            assert {:error, :unsupported_era} =
                     Response.decode(roll_forward(era_index, alonzo_header_body(1, 64_024)))
          end
        end)

      assert log =~ "Could not parse block"
    end

    test "rejects blocks from pre-alonzo eras" do
      log =
        capture_log(fn ->
          # Mary
          assert {:error, :unsupported_era} = Response.decode(roll_forward_for_era(4, 1, 1))
        end)

      assert log =~ "Could not parse block"
    end
  end

  describe "parse_header error handling" do
    test "returns error and logs message for unsupported era header format" do
      # Create a header that doesn't match the conway era pattern
      unsupported_header_content = [1, 2, 3]
      header_bytes = CBOR.encode(unsupported_header_content)

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{
          tag: :bytes,
          value: header_bytes
        }
      }

      # Build tip
      block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [12345, %CBOR.Tag{tag: :bytes, value: block_bytes}],
        100
      ]

      cbor_data = CBOR.encode([2, header, tip])

      log =
        capture_log(fn ->
          assert {:error, :unsupported_era} = Response.decode(cbor_data)
        end)

      assert log =~ "Could not parse block"
      assert log =~ "Only alonzo, babbage and conway era formats are currently supported"
    end

    test "returns error for invalid CBOR in header bytes" do
      invalid_inner_cbor = <<0x83, 0x01, 0x02>>

      header = %CBOR.Tag{
        tag: @encoded_cbor_data_tag,
        value: %CBOR.Tag{
          tag: :bytes,
          value: invalid_inner_cbor
        }
      }

      # Build tip
      block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [12345, %CBOR.Tag{tag: :bytes, value: block_bytes}],
        100
      ]

      cbor_data = CBOR.encode([2, header, tip])
      assert {:error, _reason} = Response.decode(cbor_data)
    end
  end

  describe "block hash encoding" do
    test "hash is lowercase hex encoded" do
      # Create a known block bytes value
      block_bytes = <<0xABCDEF1234::40, 0::216>>

      point_slot_number = 1000

      point = [
        point_slot_number,
        %CBOR.Tag{tag: :bytes, value: block_bytes}
      ]

      tip_block_bytes = :crypto.strong_rand_bytes(32)

      tip = [
        [2000, %CBOR.Tag{tag: :bytes, value: tip_block_bytes}],
        100
      ]

      cbor_data = CBOR.encode([5, point, tip])

      assert {:ok, %IntersectFound{point: parsed_point}} = Response.decode(cbor_data)

      # Verify hash is lowercase hex
      assert parsed_point.hash == "abcdef1234" <> String.duplicate("0", 54)
      assert parsed_point.hash == String.downcase(parsed_point.hash)
    end
  end
end

defmodule Xander.ChainSync.ResponseLogTest do
  # Not async: the log level of a module is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Xander.CBOR
  alias Xander.ChainSync.Response

  setup do
    # The test helper only logs errors.
    Logger.put_module_level(Response, :debug)
    on_exit(fn -> Logger.delete_module_level(Response) end)
  end

  test "logs a warning for an unknown message, and not for msgIntersectNotFound" do
    tip = [[150_000_000, %CBOR.Tag{tag: :bytes, value: <<7::256>>}], 400]

    assert capture_log(fn -> Response.decode(CBOR.encode([99])) end) =~ "Unknown response"
    refute capture_log(fn -> Response.decode(CBOR.encode([6, tip])) end) =~ "Unknown response"
  end
end

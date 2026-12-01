defmodule Xander.Handshake.ProposalTest do
  use ExUnit.Case
  alias Xander.CBOR
  alias Xander.Handshake

  # <<45, 150, 74, 9>>
  @mainnet_magic 764_824_073

  # These 16 bits represent the M value (0 for initiator) and the protocol ID (0 for Handshake)
  @protocol_id <<0, 0>>

  describe "version_message/2" do
    test "builds the correct message for versions 10 and up on mainnet" do
      <<_timestamps_lower_32::binary-size(4), @protocol_id, payload_size::binary-size(2),
        payload::binary>> =
        Handshake.Proposal.version_message([10, 11, 12, 13, 14, 15, 16], :mainnet)

      {:ok, message, ""} = CBOR.decode(payload)

      assert payload_size == <<0, 63>>

      assert message == [
               0,
               %{
                 32778 => @mainnet_magic,
                 32779 => @mainnet_magic,
                 32780 => @mainnet_magic,
                 32781 => @mainnet_magic,
                 32782 => @mainnet_magic,
                 32783 => [@mainnet_magic, false],
                 32784 => [@mainnet_magic, false]
               }
             ]
    end

    # Fixed bytes, so that this does not depend on the CBOR codec. They are derived by
    # hand from the CDDL of the node-to-client handshake (msgProposeVersions is
    # [0, {version => [network_magic, query]}]) and RFC 8949:
    #
    #     82            array(2)
    #     00            0 (msgProposeVersions)
    #     a3            map(3)
    #     19 800f       32783 = 0x800f, version 15 with bit 15 set
    #     82 <magic> f4 array(2): the network magic, false
    #     19 8010 ...   the same for version 16
    #     19 8011 ...   the same for version 17
    #
    # The magics are 764824073 = 0x2d964a09 (1a2d964a09, in 4 bytes) for mainnet, 42
    # (182a, in 1 byte) for yaci_devkit, and 1, 2 and 4 (in the initial byte) for
    # preprod, preview and sanchonet.
    test "builds the exact bytes of the message" do
      for {network, hex} <- [
            mainnet: "8200a319800f821a2d964a09f4198010821a2d964a09f4198011821a2d964a09f4",
            preprod: "8200a319800f8201f41980108201f41980118201f4",
            preview: "8200a319800f8202f41980108202f41980118202f4",
            sanchonet: "8200a319800f8204f41980108204f41980118204f4",
            yaci_devkit: "8200a319800f82182af419801082182af419801182182af4"
          ] do
        <<_timestamp::32, @protocol_id, size::16, payload::binary>> =
          Handshake.Proposal.version_message([15, 16, 17], network)

        assert Base.encode16(payload, case: :lower) == hex
        assert size == byte_size(payload)
      end
    end
  end
end

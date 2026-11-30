defmodule Xander.Blake2bTest do
  use ExUnit.Case, async: true

  doctest Xander.Blake2b

  alias Xander.Blake2b

  # The expected hashes are from Python's hashlib.blake2b(data, digest_size=32),
  # and GNU `b2sum -l 256` gives the same ones. They are fixed, so that the test
  # does not depend on another implementation.
  #
  # {size, hash of pattern(size)}, with sizes around the limits of the 64-bit
  # words and of the 128-byte blocks.
  @hashes [
    {0, "0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8"},
    {1, "44e9e1dfd31e4c8c8e05d6db76912790ae9b2f989463f59f709cdd3df7393675"},
    {3, "190618f45b4661056bde7eecb0a90455cfac076ae2dd41226d1f01eb6f951675"},
    {63, "f248179d153fab8279fd562782a5aa20bfedadd7b59ae14ba2126f8fc271455e"},
    {64, "77f402b1e1bc1ffa921c7272c88b70805f70bfaaa7008c468c3b0cf3ae170910"},
    {65, "67770fa0f1690c976318a179d6e7ce6cd471ac3b074cb7f85156529d9704dfbe"},
    {111, "b26fb14db1cd6c35d1581fa1a1268667cc910f9970c0251a4368d183b84ef2cd"},
    {112, "aff0ef4d102e7397b68c31a5ceccd3da67ee7d0bb4afafad1ebd300e9ec927db"},
    {127, "c24e942913d116fedb89526cd1333fb7facab1515f5fdc71049f0ffaab0d7361"},
    {128, "de59074b1862a67966d539f3436dccb93e634fce7e213147f1886b8c04768e19"},
    {129, "f7af8aed559777ede98b180e592afa4e9e3563e46ffd1739b807035215282e6d"},
    {255, "191e8d4c700e128192a227c2d869224728724835c2f0a7e9cc977e1c65440198"},
    {256, "6f5fdbd8e5982c141b3819c384e64b2bc5f275066253a02cba738fcfc36696ef"},
    {257, "316a1ce85246047b4856b51d1b100d53ca7d4bcdb9f30fb36c1e6c251ef53d84"},
    {383, "0673711c5ee7ed9c505f9e1af02ef3e8c638f60422e09894e3773ea8adc86c7b"},
    {384, "2527f6f6da4d0dad9f246287938f8133af3dbffcfd2fa5a33a9fb37ce8805702"},
    {385, "fc28060090e457896e106abec157ca7cd58409888f6198cd2c2707107b8f2b78"},
    {1000, "1e7ab8c272f847d5bcdb182d12e88b14b974b2d674894ae174b0d9d15af295df"},
    {4096, "46dfc7be3a6f33e8721799492cc1a998550eec2d11302a9ca5608f1187d5cc2b"},
    {100_000, "1589dde8d5df3ad63eb96ae9654339f87a2dc87c48ce386c384a6420c36b50a2"}
  ]

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  # Bytes that differ from their neighbours, and from block to block.
  defp pattern(size) do
    for i <- Enum.take(0..size, size), into: <<>> do
      <<rem(i * 167 + div(i, 256) * 13 + 11, 256)>>
    end
  end

  # The hash of the hashes of the inputs of 0 to 1024 bytes.
  defp hash_of_hashes(input) do
    for(size <- 0..1024, into: <<>>, do: size |> input.() |> Blake2b.hash256())
    |> Blake2b.hash256()
    |> hex()
  end

  for {size, hash} <- @hashes do
    test "hashes #{size} bytes" do
      assert hex(Blake2b.hash256(pattern(unquote(size)))) == unquote(hash)
    end
  end

  describe "hashes each size from 0 to 1024 bytes" do
    test "of a pattern" do
      assert hash_of_hashes(&pattern/1) ==
               "737780931951dc95222c2d366a7774431e974129eded3fd04fd32121d60340bd"
    end

    # All the bits set: the additions carry from one half of a word to the other.
    test "of bytes with all the bits set" do
      assert hash_of_hashes(&:binary.copy(<<0xFF>>, &1)) ==
               "4739d663a3548974066918e68dde008e0f95067ebaae5b513ba7ffbfd9d16fd2"
    end

    test "of zeros" do
      assert hash_of_hashes(&:binary.copy(<<0>>, &1)) ==
               "f6444dd421628eed7d6cf52426dbcd63a4d6bf86133f032e25ea573cc4be1648"
    end
  end
end

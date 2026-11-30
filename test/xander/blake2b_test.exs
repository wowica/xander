defmodule Xander.Blake2bTest do
  use ExUnit.Case, async: true

  doctest Xander.Blake2b

  alias Xander.Blake2b

  defp hex(bytes), do: Base.encode16(bytes, case: :lower)

  test "hashes the empty binary" do
    assert hex(Blake2b.hash256("")) ==
             "0e5751c026e543b2e8ab2eb06099daa1d1e5df47778f7787faab45cdf12fe3a8"
  end

  test "returns the same hash as the blake2 package for inputs of any size" do
    # Sizes around the 128-byte block boundaries.
    sizes = [1, 2, 64, 127, 128, 129, 255, 256, 257, 383, 384, 385, 1000, 4096, 100_000]

    for size <- sizes, _ <- 1..3 do
      data = :crypto.strong_rand_bytes(size)
      assert Blake2b.hash256(data) == Blake2.hash2b(data, 32), "size #{size}"
    end
  end
end

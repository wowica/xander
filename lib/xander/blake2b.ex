defmodule Xander.Blake2b do
  @moduledoc """
  Blake2b-256 hash function, as used by Cardano for block and transaction
  hashes.

  Blake2b-256 is not supported by the built-in `:crypto` module, which only
  provides Blake2b-512 (a different hash, not a truncation of it). This
  implementation follows [RFC 7693](https://www.rfc-editor.org/rfc/rfc7693)
  without a key.

  Blake2b works on 64-bit words, which don't fit in a small integer on the
  BEAM. Each word is held as its high and low 32-bit halves instead, so that
  no operation allocates a big integer, and the compression function is
  unrolled at compile time. This makes hashing a block header about 20 times
  faster than with a straightforward implementation.
  """

  import Bitwise

  @m32 0xFFFFFFFF
  @iv [
    0x6A09E667F3BCC908,
    0xBB67AE8584CAA73B,
    0x3C6EF372FE94F82B,
    0xA54FF53A5F1D36F1,
    0x510E527FADE682D1,
    0x9B05688C2B3E6C1F,
    0x1F83D9ABFB41BD6B,
    0x5BE0CD19137E2179
  ]
  @sigma [
    [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15],
    [14, 10, 4, 8, 9, 15, 13, 6, 1, 12, 0, 2, 11, 7, 5, 3],
    [11, 8, 12, 0, 5, 2, 15, 13, 10, 14, 3, 6, 7, 1, 9, 4],
    [7, 9, 3, 1, 13, 12, 11, 14, 2, 6, 5, 10, 4, 0, 15, 8],
    [9, 0, 5, 7, 2, 4, 10, 15, 14, 1, 11, 12, 6, 8, 3, 13],
    [2, 12, 6, 10, 0, 11, 8, 3, 4, 13, 7, 5, 15, 14, 1, 9],
    [12, 5, 1, 15, 14, 13, 4, 10, 0, 7, 6, 3, 9, 2, 8, 11],
    [13, 11, 7, 14, 12, 1, 3, 9, 5, 0, 15, 4, 8, 6, 2, 10],
    [6, 15, 14, 9, 11, 3, 0, 8, 12, 2, 13, 7, 1, 4, 10, 5],
    [10, 2, 8, 4, 7, 6, 1, 5, 15, 11, 9, 14, 3, 12, 13, 0]
  ]

  # State words as {hi, lo} pairs, flattened into a 16-element tuple.
  @h0 for(w <- @iv, do: [w >>> 32, w &&& @m32]) |> List.flatten() |> List.to_tuple()

  @doc """
  Returns the 32-byte Blake2b-256 hash of the given binary.

  ## Examples

      iex> Xander.Blake2b.hash256("abc") |> Base.encode16(case: :lower)
      "bddd813c634239723171ef3fee98579b94964e3bb1cb3e427262c8c068d52319"

  """
  @spec hash256(binary()) :: <<_::256>>
  def hash256(data) when is_binary(data) do
    # Parameter block: digest length 32, key length 0, fanout 1, depth 1.
    h = put_elem(@h0, 1, bxor(elem(@h0, 1), 0x01010020))
    h = blocks(data, h, 0)

    <<elem(h, 1)::little-32, elem(h, 0)::little-32, elem(h, 3)::little-32, elem(h, 2)::little-32,
      elem(h, 5)::little-32, elem(h, 4)::little-32, elem(h, 7)::little-32, elem(h, 6)::little-32>>
  end

  defp blocks(<<block::binary-size(128), rest::binary>>, h, t) when rest != <<>>,
    do: blocks(rest, compress(h, block, t + 128, 0), t + 128)

  defp blocks(last, h, t) do
    size = byte_size(last)
    compress(h, <<last::binary, 0::size((128 - size) * 8)>>, t + size, @m32)
  end

  hv = fn i -> Macro.var(:"vh#{i}", __MODULE__) end
  lv = fn i -> Macro.var(:"vl#{i}", __MODULE__) end
  mh = fn i -> Macro.var(:"mh#{i}", __MODULE__) end
  ml = fn i -> Macro.var(:"ml#{i}", __MODULE__) end

  # Each 64-bit word i of the working vector is held in the variables vh<i>
  # (high half) and vl<i> (low half), and each message word in mh<i> and
  # ml<i>.
  #
  # a = a + b + m (64-bit, as halves)
  add3 = fn ah, al, bh, bl, xh, xl ->
    quote do
      lo = unquote(al) + unquote(bl) + unquote(xl)
      unquote(ah) = unquote(ah) + unquote(bh) + unquote(xh) + (lo >>> 32) &&& @m32
      unquote(al) = lo &&& @m32
    end
  end

  # a = a + b
  add2 = fn ah, al, bh, bl ->
    quote do
      lo = unquote(al) + unquote(bl)
      unquote(ah) = unquote(ah) + unquote(bh) + (lo >>> 32) &&& @m32
      unquote(al) = lo &&& @m32
    end
  end

  # d = rotr64(d xor a, n)
  xrot = fn dh, dl, ah, al, n ->
    case n do
      32 ->
        quote do
          th = bxor(unquote(dh), unquote(ah))
          unquote(dh) = bxor(unquote(dl), unquote(al))
          unquote(dl) = th
        end

      63 ->
        quote do
          th = bxor(unquote(dh), unquote(ah))
          tl = bxor(unquote(dl), unquote(al))
          unquote(dh) = (th <<< 1 ||| tl >>> 31) &&& @m32
          unquote(dl) = (tl <<< 1 ||| th >>> 31) &&& @m32
        end

      n ->
        quote do
          th = bxor(unquote(dh), unquote(ah))
          tl = bxor(unquote(dl), unquote(al))
          unquote(dh) = (th >>> unquote(n) ||| tl <<< unquote(32 - n)) &&& @m32
          unquote(dl) = (tl >>> unquote(n) ||| th <<< unquote(32 - n)) &&& @m32
        end
    end
  end

  # The mixing function G of RFC 7693, section 3.1.
  g = fn a, b, c, d, x, y ->
    [
      add3.(hv.(a), lv.(a), hv.(b), lv.(b), mh.(x), ml.(x)),
      xrot.(hv.(d), lv.(d), hv.(a), lv.(a), 32),
      add2.(hv.(c), lv.(c), hv.(d), lv.(d)),
      xrot.(hv.(b), lv.(b), hv.(c), lv.(c), 24),
      add3.(hv.(a), lv.(a), hv.(b), lv.(b), mh.(y), ml.(y)),
      xrot.(hv.(d), lv.(d), hv.(a), lv.(a), 16),
      add2.(hv.(c), lv.(c), hv.(d), lv.(d)),
      xrot.(hv.(b), lv.(b), hv.(c), lv.(c), 63)
    ]
  end

  rounds =
    for r <- 0..11 do
      s = @sigma |> Enum.at(rem(r, 10)) |> List.to_tuple()
      m = &elem(s, &1)

      [
        g.(0, 4, 8, 12, m.(0), m.(1)),
        g.(1, 5, 9, 13, m.(2), m.(3)),
        g.(2, 6, 10, 14, m.(4), m.(5)),
        g.(3, 7, 11, 15, m.(6), m.(7)),
        g.(0, 5, 10, 15, m.(8), m.(9)),
        g.(1, 6, 11, 12, m.(10), m.(11)),
        g.(2, 7, 8, 13, m.(12), m.(13)),
        g.(3, 4, 9, 14, m.(14), m.(15))
      ]
    end
    |> List.flatten()

  # Message words are little endian 64-bit: low half first.
  m_pattern =
    quote do
      <<unquote_splicing(
          Enum.flat_map(0..15, fn i ->
            [quote(do: unquote(ml.(i)) :: little - 32), quote(do: unquote(mh.(i)) :: little - 32)]
          end)
        )>>
    end

  h_pattern = quote do: {unquote_splicing(Enum.flat_map(0..7, &[hv.(&1), lv.(&1)]))}

  iv_halves = for(w <- @iv, do: [w >>> 32, w &&& @m32]) |> List.flatten() |> List.to_tuple()

  init =
    for i <- 0..7 do
      quote do
        unquote(hv.(i + 8)) = unquote(elem(iv_halves, 2 * i))
        unquote(lv.(i + 8)) = unquote(elem(iv_halves, 2 * i + 1))
      end
    end

  out =
    for i <- 0..7 do
      [
        quote(
          do:
            bxor(
              elem(unquote(Macro.var(:h, nil)), unquote(2 * i)),
              bxor(unquote(hv.(i)), unquote(hv.(i + 8)))
            )
        ),
        quote(
          do:
            bxor(
              elem(unquote(Macro.var(:h, nil)), unquote(2 * i + 1)),
              bxor(unquote(lv.(i)), unquote(lv.(i + 8)))
            )
        )
      ]
    end
    |> List.flatten()

  defp compress(h, block, t, final) do
    unquote(m_pattern) = block
    unquote(h_pattern) = h
    unquote_splicing(init)
    # The byte counter t is below 2^64, so it only goes in v12 (v13 holds
    # the high 64 bits of the counter).
    unquote(lv.(12)) = bxor(unquote(lv.(12)), t &&& @m32)
    unquote(hv.(12)) = bxor(unquote(hv.(12)), t >>> 32)
    unquote(hv.(14)) = bxor(unquote(hv.(14)), final)
    unquote(lv.(14)) = bxor(unquote(lv.(14)), final)
    unquote_splicing(rounds)
    {unquote_splicing(out)}
  end
end

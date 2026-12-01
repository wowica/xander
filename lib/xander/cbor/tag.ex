defmodule Xander.CBOR.Tag do
  @moduledoc """
  Represents CBOR data items that have no direct Elixir equivalent.

  The `:tag` field is either a tag number or one of the atoms below:

    * `%Tag{tag: number, value: content}` - a tag (major type 6) with a
      non-negative integer tag number and its decoded tag content. Tags
      without a native Elixir representation are decoded this way, for
      example `%Tag{tag: 24, value: %Tag{tag: :bytes, value: encoded}}` for an
      encoded CBOR data item ([RFC 8949 §3.4.5.1](https://www.rfc-editor.org/rfc/rfc8949.html#section-3.4.5.1)).

    * `%Tag{tag: :bytes, value: binary}` - a byte string (major type 2). Elixir
      binaries are decoded from and encoded to text strings (major type 3), so
      byte strings are wrapped to tell them apart.

    * `%Tag{tag: :float, value: :inf | :"-inf" | :nan}` - floating-point values
      that Elixir floats cannot represent.

    * `%Tag{tag: :simple, value: 0..255}` - simple values (major type 7) other
      than `false`, `true`, `null` and `undefined`.
  """

  @enforce_keys [:tag, :value]
  defstruct [:tag, :value]

  @type t ::
          %__MODULE__{tag: non_neg_integer(), value: term()}
          | %__MODULE__{tag: :bytes, value: binary()}
          | %__MODULE__{tag: :float, value: :inf | :"-inf" | :nan}
          | %__MODULE__{tag: :simple, value: 0..255}
end

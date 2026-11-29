defmodule Xander.ChainSync.Ledger do
  @moduledoc """
  Provides functionality for chain synchronization intersection points.
  """

  # TODO: Consider re-using Xander.ChainSync.Response.Block since it's the same shape as IntersectionTarget.
  # Leaving it here for now for semantics.
  defmodule IntersectionTarget do
    @moduledoc """
    Represents a chain intersection point with slot number, block hash, and block bytes.
    """
    defstruct [:slot, :block_hash, :block_bytes]

    @type t :: %__MODULE__{
            slot: non_neg_integer(),
            block_hash: String.t(),
            block_bytes: binary()
          }
  end

  # Last block of the Babbage era on each network. Intersecting at this point
  # makes the node stream blocks starting from the first Conway block.
  @conway_boundaries %{
    # First Conway block on mainnet is block 10781331.
    mainnet: {133_660_799, "e757d57eb8dc9500a61c60a39fadb63d9be6973ba96ae337fd24453d4d15c343"},
    # First Conway block on preprod is block 2620290 at slot 68774413.
    preprod: {68_774_372, "36f5b4a370c22fd4a5c870248f26ac72c0ac0ecc34a42e28ced1a4e15136efa4"},
    # First Conway block on preview is block 2344009.
    preview: {55_814_394, "bdd4baa2c81d0500a695f836332193ea06c2ce364e585057142220fc0782144c"}
  }

  @doc """
  Returns the networks for which a Conway era boundary point is known.
  """
  def conway_supported_networks, do: Map.keys(@conway_boundaries)

  @doc """
  Returns the last Babbage era block of the given network as an intersection
  target, so that syncing starts from the first Conway block.
  """
  def conway_boundary_target(network) do
    case Map.fetch(@conway_boundaries, network) do
      {:ok, {slot, block_hash}} -> {:ok, custom_point_target(slot, block_hash)}
      :error -> {:error, {:unsupported_network, network}}
    end
  end

  # Last block of the Alonzo era on each network. Intersecting at this point
  # makes the node stream blocks starting from the first Babbage block.
  @babbage_boundaries %{
    # First Babbage block on mainnet is block 7791699 at slot 72316896.
    mainnet: {72_316_796, "c58a24ba8203e7629422a24d9dc68ce2ed495420bf40d9dab124373655161a20"},
    # First Babbage block on preview is block 13012 at slot 259215.
    preview: {259_180, "0ad91d3bbe350b1cfa05b13dba5263c47c5eca4f97b3a3105eba96416785a487"}
  }

  @doc """
  Returns the networks for which a Babbage era boundary point is known.
  """
  def babbage_supported_networks, do: Map.keys(@babbage_boundaries)

  @doc """
  Returns the last Alonzo era block of the given network as an intersection
  target, so that syncing starts from the first Babbage block.
  """
  def babbage_boundary_target(network) do
    case Map.fetch(@babbage_boundaries, network) do
      {:ok, {slot, block_hash}} -> {:ok, custom_point_target(slot, block_hash)}
      :error -> {:error, {:unsupported_network, network}}
    end
  end

  # Last block of the Mary era on each network. Intersecting at this point
  # makes the node stream blocks starting from the first Alonzo block.
  # Networks that start in the Alonzo era use :origin.
  @alonzo_boundaries %{
    # First Alonzo block on mainnet is block 6236060 at slot 39916975.
    mainnet: {39_916_796, "e72579ff89dc9ed325b723a33624b596c08141c7bd573ecfff56a1f7229e4d09"},
    # Preview starts in the Alonzo era. Its first block is block 0 at slot 0.
    preview: :origin
  }

  @doc """
  Returns the networks for which an Alonzo era boundary point is known.
  """
  def alonzo_supported_networks, do: Map.keys(@alonzo_boundaries)

  @doc """
  Returns the intersection target from which syncing starts at the first
  Alonzo block of the given network: the last Mary era block, or the genesis
  target for networks that start in the Alonzo era.
  """
  def alonzo_boundary_target(network) do
    case Map.fetch(@alonzo_boundaries, network) do
      {:ok, :origin} -> {:ok, genesis_target()}
      {:ok, {slot, block_hash}} -> {:ok, custom_point_target(slot, block_hash)}
      :error -> {:error, {:unsupported_network, network}}
    end
  end

  def custom_point_target(slot_number, block_hash) do
    block_bytes = Base.decode16!(block_hash, case: :lower)

    %IntersectionTarget{slot: slot_number, block_hash: block_hash, block_bytes: block_bytes}
  end

  def genesis_target do
    %IntersectionTarget{slot: nil, block_hash: nil, block_bytes: nil}
  end
end

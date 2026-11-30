# Install Xander from local path
Mix.install([
  {:blake2, "~> 1.0"},
  {:xander, path: Path.expand(".")}
])

logger_level = System.get_env("LOGGER_LEVEL", "warning")
Logger.configure(level: String.to_atom(logger_level))

defmodule FollowDaChain do
  use Xander.ChainSync

  def start_link(opts) do
    initial_state = [
      ## Start of the Conway era (mainnet, preprod and preview).
      sync_from: :conway

      ## Start of the Babbage era (mainnet and preview).
      # sync_from: :babbage

      ## Start of the Alonzo era (mainnet and preview).
      # sync_from: :alonzo

      ## A custom point on the chain: {slot, block_hash}
      # sync_from: {55814394, "bdd4baa2c81d0500a695f836332193ea06c2ce364e585057142220fc0782144c"}

      ## Points of the last blocks handled, in any order, e.g. a checkpoint
      ## stored from the :slot_number and :block_hash of each block. Syncing
      ## resumes after the newest of them that is on the chain (give at most
      ## 1,000 points).
      # sync_from: {:points, [{55814394, "bdd4baa2c81d0500a695f836332193ea06c2ce364e585057142220fc0782144c"}]}
    ]

    opts = Keyword.merge(opts, initial_state)
    Xander.ChainSync.start_link(__MODULE__, opts)
  end

  @impl true
  def handle_block(%{era: :conway, transactions: transactions} = block, state) do
    IO.puts(
      "era: conway, block_number: #{block.block_number}, size: #{block.size}, " <>
        "transactions: #{length(transactions)}"
    )

    Enum.each(transactions, &print_transaction/1)
    {:ok, :next_block, state}
  end

  def handle_block(%{era: era, block_number: block_number, size: size}, state) do
    IO.puts("era: #{era}, block_number: #{block_number}, size: #{size}")
    {:ok, :next_block, state}
  end

  defp print_transaction(tx) do
    status = if tx.valid?, do: "valid", else: "invalid"
    IO.puts("  tx ##{tx.index} #{tx.hash} (#{status})")
    IO.puts("    spends:")
    Enum.each(tx.inputs, &IO.puts("      #{&1.tx_hash}##{&1.index}"))
    IO.puts("    outputs:")
    Enum.each(tx.outputs, &print_output/1)

    if tx.collateral_inputs != [] do
      IO.puts("    collaterals:")
      Enum.each(tx.collateral_inputs, &IO.puts("      #{&1.tx_hash}##{&1.index}"))
    end

    if tx.collateral_return do
      IO.puts("    collateral return:")
      print_output(tx.collateral_return)
    end
  end

  defp print_output(%{index: index, address: address, value: value}) do
    assets =
      for {policy_id, tokens} <- value.assets, {name, quantity} <- tokens do
        " + #{quantity} #{policy_id}.#{name}"
      end

    IO.puts("      ##{index} #{address}: #{value.lovelace} lovelace#{Enum.join(assets)}")
  end

  @impl true
  def handle_rollback(%{slot_number: slot_number, block_hash: block_hash}, state) do
    IO.puts("Rollback to Slot: #{slot_number}, Block Hash: #{block_hash}")
    {:ok, :next_block, state}
  end
end

defmodule CardanoApplication do
  def run do
    children = [
      {FollowDaChain, opts()}
    ]

    {:ok, _} = Supervisor.start_link(children, strategy: :one_for_one)
  end

  defp opts do
    socket_path = System.get_env("CARDANO_NODE_SOCKET_PATH", "/tmp/cardano-node.socket")
    network = System.get_env("CARDANO_NETWORK", "mainnet") |> String.to_atom()
    Xander.Config.default_config!(socket_path, network)
  end
end

CardanoApplication.run()

unless IEx.started?() do
  Process.sleep(:infinity)
end

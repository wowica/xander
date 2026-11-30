# Xander

![CI Status](https://github.com/wowica/xander/actions/workflows/ci.yml/badge.svg)
[![Version](https://img.shields.io/hexpm/v/xander.svg)](https://hex.pm/packages/xander)

<p align="center">
  <img src="assets/xander-logo.png" alt="Xander" width="300">
</p>

Elixir client for Cardano's Ouroboros networking protocol. This library can be used to build Elixir applications that connect to a Cardano node using the Node-to-Client protocol.

⚠️ This project is under active development. See [Xogmios](https://github.com/wowica/xogmios) for a more stable solution to connect to a Cardano node through [Ogmios](https://ogmios.dev/).

## Mini-Protocols currently supported by this library:

- [x] Tx Submission
- [x] Local State Query
  - get_epoch_number
  - get_current_era
  - get_current_block_height
  - get_current_tip
- [x] Chain-Sync (support for Alonzo, Babbage and Conway eras)
  - decoding of transaction inputs, outputs and collateral for Conway blocks

## Quickstart

Below is an example of how to connect to a Cardano node and run a query that returns the current tip of the ledger, similar to a `cardano-cli query tip` command.

```elixir
$ iex
> Mix.install([{:xander, "~> 0.2.0"}])
> # Must be a valid Unix socket path
> # to a fully synced Cardano node
> socket_path = "/path/to/cardano-node.socket"
> config = Xander.Config.default_config!(socket_path)
[
  network: :mainnet,
  path: [socket_path: "/tmp/cardano-node.socket"],
  port: 0,
  type: :socket
]
> {:ok, pid} = Xander.Query.start_link(config)
{:ok, #PID<0.207.0>}
> Xander.Query.run(pid, :get_current_tip)
{:ok,
 {147911158, "b2a4f78539559866281d6089143fa4c99db90b7efc4cf7787777f927967f0c8a"}}
```

For a more detailed description of different ways to use this library, read the following sections:


<details>
  <summary><i>Running Queries via Docker</i></summary>

  ## Running Queries via Docker

  In order to run queries via Docker, you need to build the image first:

  ```
  docker build -t xander .
  ```

  With the image built, you can now connect to either a local Cardano node via a UNIX socket or to a node at Demeter.run.

  #### 1. Connecting via a local UNIX socket

  This assumes you have access to a fully synced Cardano node.

  🚨 **Note:** Socket files mapped via socat/ssh tunnels **DO NOT WORK** when using containers on OS X.

  Run the previously built Docker image with the `-v` argument, which mounts the path of your local socket path to 
  the container's default socket path (`/tmp/cardano-node.socket`):

  ```
  docker run --rm \
    -v /your/local/node.socket:/tmp/cardano-node.socket \
    xander elixir run_queries.exs
  ```

  #### 2. Connecting to a node at Demeter.run

  The demo application can connect to a Cardano node at [Demeter.run](https://demeter.run/) 🪄 

  First, create a Node on Demeter and grab the Node's URL.

  Then, run the Docker image with the `DEMETER_URL` environment variable set to your Node's URL:

  ```bash
  docker run --rm \
    -e DEMETER_URL=https://your-node-at.demeter.run \
    xander elixir run_queries_with_demeter.exs
  ```
</details>

<details>
  <summary><i>Running Queries with native Elixir install</i></summary>
  
  ## Running Queries with native Elixir install

  For those with Elixir already installed, simply run the commands below:

  ```
  # Must set a local unix socket
  elixir run_queries.exs

  # Must set a Demeter URL
  elixir run_queries_with_demeter.exs
  ```

  More information on connection below:

  #### a) Connecting via local UNIX socket

  Run the following command using your own Cardano node's socket path:

  ```bash
  CARDANO_NODE_SOCKET_PATH=/your/cardano/node.socket elixir run_queries.exs
  ```

  The script connects to the preview network by default. To use a different network, set `CARDANO_NETWORK` (`mainnet`, `preprod`, `preview`, `sanchonet` or `yaci_devkit`):

  ```bash
  CARDANO_NETWORK=mainnet CARDANO_NODE_SOCKET_PATH=/your/cardano/node.socket elixir run_queries.exs
  ```

  ##### Setting up Unix socket mapping (optional when no direct access to Cardano node)

  This is useful if you want to run the application on a server different from your Cardano node.

  🚨 **Note:** Socket files mapped via socat/ssh tunnels **DO NOT WORK** when using containers on OS X.

  1. Run socat on the remote server with the following command:

  ```bash
  socat TCP-LISTEN:3002,reuseaddr,fork UNIX-CONNECT:/home/cardano_node/socket/node.socket
  ```

  2. Run socat on the local machine with the following command:

  ```bash
  socat UNIX-LISTEN:/tmp/cardano_node.socket,reuseaddr,fork TCP:localhost:3002
  ```

  3. Start an SSH tunnel from the local machine to the remote server with the following command:

  ```bash
  ssh -N -L 3002:localhost:3002 user@remote-server-ip
  ```

  4. Run the example script:

  ```bash
  CARDANO_NODE_PATH=/tmp/cardano_node.socket elixir run.exs
  ```

  #### b) Connecting via Demeter.run

  To connect to a node at Demeter.run, set `DEMETER_URL` to your Node Demeter URL.

  ```bash
  DEMETER_URL=https://your-node-at.demeter.run elixir run_queries_with_demeter.exs
  ```
</details>

<details>
  <summary><i>Submitting Transactions</i></summary>

  ## Submitting Transactions

  ⚠️ This project does not provide off-chain transaction functionality such as building and signing of transactions.

  In order to submit transactions via Xander, you can either run the `submit_tx.exs` script directly or use Docker. 


  ## Running the script

  This assumes you have Elixir installed. In order to run the script directly, follow the steps below:

  1. Get ahold of the CBOR hex of a valid signed transaction (not covered by this library)
  2. Populate the environment variable `CARDANO_NODE_SOCKET_PATH` with a socket file for a fully synced Cardano node.
  3. Set the environment variable `CARDANO_NETWORK` to the network being used (`mainnet`, `preprod`, `preview`, `sanchonet` or `yaci_devkit`). The default is `preview`.
  4. Run `elixir submit_tx.exs <transaction-CBOR-hex>` providing the CBOR hex as its single argument.

  A successful submission should return the transaction ID. This ID can be used to check the status of the transaction on any Cardano blockchain explorer.

  To sync from the start of the Alonzo era (supported on mainnet and preview), set `sync_from: :alonzo` in `FollowDaChain.start_link/1` and run the same commands. The preview network starts in the Alonzo era, so on preview this syncs from the first block of the chain.

  ## Using Docker

  This assumes you have Docker installed. No Elixir installation is required.

  1. First, build the image:

  ```
  docker build -t xander .
  ```

  2. Get ahold of the CBOR hex of a valid signed transaction (not covered by this library)

  Run the previously built Docker image with the `-v` argument, which mounts the path of your local socket path to 
  the container's default socket path (`/tmp/cardano-node-preview.socket`). Use `-e CARDANO_NETWORK=<network>` if the node is not on the preview network:

  ```
  docker run --rm \
  -v /your/local/preview-node.socket:/tmp/cardano-node-preview.socket \
  xander elixir submit_tx.exs <transaction-CBOR-hex>
  ```

  A successful submission should return the transaction ID. This ID can be used to check the status of the transaction on any Cardano blockchain explorer.
</details>

<details>
  <summary><i>Running ChainSync</i></summary>

  ## Chain Sync

  In order to sync blocks from a Cardano node, you can either run the `run_chain_sync.exs` script directly or use Docker.

  ## Running the script

  This assumes you have Elixir installed. In order to run the script directly, follow the steps below:

  1. Populate the environment variable `CARDANO_NODE_SOCKET_PATH` with a socket file for a fully synced **mainnet** Cardano node.
  2. Run `elixir run_chain_sync.exs`

  Using default settings, this will start syncing from the start of the Conway era. For each block, the block number (height) and block size (in bytes) will be displayed. For Conway blocks, the number of transactions in the block is also displayed, along with the following for each transaction:

  * the transaction hash, and whether the transaction is valid or failed phase 2 (script) validation
  * the inputs it spends (`spends`), as `tx_hash#index`
  * its outputs, with their index, address and value (lovelace and native assets)
  * its collateral inputs (`collaterals`) and collateral return output, when present

  ```
  era: conway, block_number: 2344119, size: 12217, transactions: 1
    tx #0 80395503d02e26e3842c42d2610a41c6404c8c9a8218cf9a39e7ebb429f31a73 (valid)
      spends:
        8fb0bd04b91b16825470d0648dce1c48b9794b2f523942e94801a185c63eca4b#0
        f4627ec3caab1ddf4298f07079b6af97ad5fa415611f552dc8679235291165f3#0
      outputs:
        #0 addr_test1wruy35kumnu7lwsarjycq965mvvfp88ygeg0jzyr9vvry2cfu9u6c: 5000000 lovelace + 1 f848d2dcdcf9efba1d1c89801754db18909ce44650f908832b18322b.4144412048616e646c652053657474696e6773
        #1 addr_test1wruy35kumnu7lwsarjycq965mvvfp88ygeg0jzyr9vvry2cfu9u6c: 39203760 lovelace
        #2 addr_test1qz8576c3ra3wpcvq43ac6tyjavsxg0ljfdmj999auux35r5j2hwax7w5ku9pfzwquc6kkn70u45teq0jrp9khwmh86pqwzg6sz: 9961094326 lovelace
      collaterals:
        8fb0bd04b91b16825470d0648dce1c48b9794b2f523942e94801a185c63eca4b#0
      collateral return:
        #3 addr_test1qz8576c3ra3wpcvq43ac6tyjavsxg0ljfdmj999auux35r5j2hwax7w5ku9pfzwquc6kkn70u45teq0jrp9khwmh86pqwzg6sz: 8947129 lovelace
  ```

  This is enough information to track the balance of each address: a valid transaction spends its inputs and creates its outputs, while an invalid one spends its collateral inputs and creates its collateral return output. `Xander.ChainSync.Transaction.consumed_inputs/1` and `Xander.ChainSync.Transaction.produced_outputs/1` apply these rules.

  Each block passed to `handle_block/2` also has its `:slot_number` and `:block_hash`, the point of the block on the chain. When the connection to the node is lost, ChainSync connects again and resumes from the last block passed to `handle_block/2`, so no block is skipped. If the node's chain does not have that block (for example, because it was rolled back while disconnected), `handle_rollback/2` is called first, with a point that both chains have. This point can be older than the newest point that both chains have, because ChainSync sends only some of its points to the node. The blocks of the node's chain after this point are then passed to `handle_block/2`, also those that were passed before and are still on the chain. Thus `handle_rollback/2` must undo all the blocks after the point. The default `handle_rollback/2` does nothing, so a client that does not implement it keeps blocks that are no longer on the chain, and can receive the same block more than one time. To resume after a restart of the application, store the points of the last blocks and start with `sync_from: {:points, [{slot, block_hash}, ...]}`, in any order. If there are at most 1,000 points, ChainSync sends all of them to the node before the first block or rollback, so it resumes after the newest one that is on the node's chain.

  If you wish to connect with one of the testnets, set `CARDANO_NETWORK` (e.g. `CARDANO_NETWORK=preview`). Syncing from the start of the Conway era (`sync_from: :conway`) is supported on mainnet, preprod and preview. See comments on the `FollowDaChain.start_link/1` function for other points in the chain to start syncing from.

  ```
  CARDANO_NETWORK=preprod CARDANO_NODE_SOCKET_PATH=/path/to/preprod-node.socket elixir run_chain_sync.exs
  ```

  To sync from the start of the Babbage era (supported on mainnet and preview), set `sync_from: :babbage` in `FollowDaChain.start_link/1` and run:

  ```
  CARDANO_NETWORK=mainnet CARDANO_NODE_SOCKET_PATH=/path/to/mainnet-node.socket elixir run_chain_sync.exs
  CARDANO_NETWORK=preview CARDANO_NODE_SOCKET_PATH=/path/to/preview-node.socket elixir run_chain_sync.exs
  ```

  ## Using Docker

  This assumes you have Docker installed. No Elixir installation is required.

  1. First, build the image:

  ```
  docker build -t xander .
  ```

  ```
  docker run --rm -v /your/local/cardano-node.socket:/tmp/cardano-node.socket xander elixir run_chain_sync.exs
  ```

  ## Using Demeter.run
  
  Populate the environment variable `DEMETER_URL` with the URL of a node at Demeter.run and run the `run_chain_sync_with_demeter.exs` script.

  ```
  DEMETER_URL=https://your-node-at.demeter.run elixir run_chain_sync_with_demeter.exs
  ```

  or use Docker:

  ```
  docker run --rm -e DEMETER_URL=https://your-node-at.demeter.run xander elixir run_chain_sync_with_demeter.exs
  ```
</details>

## Testing

The integration tests are built upon [Yaci Devkit](https://github.com/bloxbean/yaci-devkit) and can be run locally with [nektos/act](https://github.com/nektos/act).

For x86_64 (Intel/AMD) chips:

```
act -j integration_test
```

For Apple Silicon (M1/M2/M3) chips:

```
act -j integration_test --container-architecture linux/arm64
```
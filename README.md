# D@D Sovereign Liquidity Pools

A contracts-only Foundry project for Sepolia, chain ID 11155111. Each organization can create its own constant-product market. The pool contract holds the two reserves. Only DLP holders can redeem accounted liquidity. There is no global operator, upgrade path, launch currency, platform fee, trading pause or privileged withdrawal.

**Deployment status** — locally rehearsed. The launch service supplies the confirmed registry address. The authorized Sepolia operator runs the smoke sequence and publishes transaction receipts and verified source links. Local script addresses are simulation results only.

## Build and test

Run from the repository root with Foundry and the pinned Solidity compiler installed.

```sh
forge build
forge fmt --check
FOUNDRY_FUZZ_SEED=0xf890976fd0a2c4bb814930018ff8099b5a2a569b20ac7e2ef19fea66ba17b17f forge test
```

Both build and test support `--offline`. Sources use `^0.8.24` and compile with 0.8.24. The reproducible launch build pins **0.8.26** because the protected Foundry harness uses that exact pragma. Use Shanghai, optimizer enabled with 200 runs and `bytecode_hash = "none"` for verification. The project needs no environment configuration, network, FFI, filesystem cheatcodes or dependency installation for tests.

Vendored as regular source files under `lib/` are the OpenZeppelin Contracts 5.3.0 import closure (ERC20, SafeERC20, ReentrancyGuard, Math and SafeCast) and forge-std 1.9.7 for tests and scripts. Each directory includes its upstream license. All application library calls are internal.

## Create and identify a pool

`DadPoolFactory` has a no-argument, nonpayable constructor. Its `symbol()` is `DPFL` and `totalSupply()` is always zero. It has no balance, approval or transfer API. Its only state-changing entry point is

```solidity
function createPool(
    address tokenA, address tokenB, uint16 swapFeeBps, address feeRecipient,
    bytes32 dadDidHash, string calldata name, string calldata symbol
) external returns (address pool);
```

- Choose two distinct contract addresses. Caller order defines A and B throughout. Creation checks for code, while the organization must assess token behavior. The registry does not certify a reserve.
- Choose 0–100 basis points inclusive, in increments of 0.01%. Choose the pool's permanent local fee destination, or explicitly disable local payments with the zero address. The registry, the pool itself and either reserve contract are excluded as recipients.
- Hash the exact canonical ATProto DID string as UTF-8 with `keccak256(bytes(did))`. Do not include surrounding quotes, whitespace or a newline. Send a nonzero digest. No DID keys, PDS credentials, custody instructions or network calls are involved.
- Provide nonempty directory labels. `listings(pool)` returns the creator, name and symbol. Every LP token has the fixed ERC-20 identity **D@D Liquidity Share** (`DLP`, 18 decimals). The pool exposes `factory`, `tokenA`, `tokenB`, `swapFeeBps`, `feeRecipient` and `dadDidHash` as immutables.
- Index the `PoolCreated` event by pool, DID digest or creator. `allPoolsLength()`, `allPools(i)` and `isPool(pool)` support discovery. Pairs, labels and DID hashes can repeat. The CREATE2 salt is `keccak256(abi.encode(creator, creatorPoolCount[creator]))` using the count immediately before creation. Other creators cannot move the predicted address. Each creation deploys the complete pool bytecode.

**Identity check** — a hash records a claim. Anyone can submit it, so `isPool`, `dadDidHash`, the directory labels and the indexed `PoolCreated` fields do not authenticate a pool. A look-alike registered under another organization's DID differs only in its address and `listings(pool).creator`. The organization should publish the chain ID, verified factory, exact pool address, token order and fee policy via its authenticated DID channel. Clients must match that publication, the registry record and immutable fields. Treat directory labels as untrusted text. The creator and fee recipient have no management rights. A change to economic policy requires a new pool and voluntary migration.

## Liquidity and trades

Amounts use each token's smallest unit. A 6-decimal and an 18-decimal token therefore require different raw amounts for one display unit. Reserve and input limits are `2^112 - 1` raw units per side, including gross swap input added to the existing input reserve. The cap keeps products and fee-weighted quotes within 256 bits.

| Method | Behavior |
| --- | --- |
| `getReserves()` | Returns accounted A and B in creation order. |
| `previewAddLiquidity(maxA, maxB)` | Returns the exact A, B and newly issued user shares at the present state. |
| `addLiquidity(maxA, maxB, minShares, deadline)` | Pulls only required amounts from the caller and mints to the caller. Returns shares. |
| `removeLiquidity(shares, minA, minB, deadline)` | Burns the caller's own shares and sends both pro rata amounts directly to the caller. Returns the amounts the pool paid out. Each minimum is checked against the pro rata amount and against what the caller's balance actually gained. |
| `quoteOut(tokenIn, amountIn)` | Returns a fee-inclusive quote in the opposite asset. A sub-unit quote can be zero. |
| `swap(tokenIn, amountIn, minOut, deadline)` | Pulls exact gross input, pays any local share the token delivers and sends output to the caller. Zero output reverts. |
| `collectExcess(token)` | Pays the caller only the excess of that reserve's actual balance over its recorded reserve. |

Approve the pool itself for the exact expected input amounts. Revoke any leftover allowances after partial use. Choose minimums from an independent assessment of acceptable price and a short Unix deadline. The deadline is inclusive. Zero minimums waive the corresponding protection. Prices can change before inclusion, and same-transaction quotes do not protect against price manipulation. Never use spot reserves as a price oracle.

### Share accounting

Supply begins at zero. The first provider sets the opening ratio. The pool mints `floor(sqrt(A * B))` units in total. Exactly **1,000 raw DLP units** go to `address(0xdead)` and the remainder goes to the provider. A first mint must exceed the lock. The lock cannot transfer or redeem shares, even when impersonated. Transfers into the lock, pool or registry are refused. Other DLP holders can transfer shares and use standard ERC-20 allowances.

For supply `S` and reserves `A,B`, subsequent issuance is `q = min(floor(maxA*S/A), floor(maxB*S/B))`. The pool rejects zero shares and takes `ceil(q*A/S)` and `ceil(q*B/S)`. Unused budgets stay with the user. Redemptions return `floor(q*A/S)` and `floor(q*B/S)`. In a skewed pool, a tiny redemption can round one side to zero. At least one leg pays out because `S² <= A*B`. The initial square root establishes this bound, proportional deposits round costs up, withdrawals round payouts down, and swaps maintain or increase the product.

**Dust policy** — rounding remains in reserves backing existing shares. After the last circulating position exits, the lock owns the entire remaining reserve claim. Its backing varies with price and accumulated fees. It is never swept or reminted. There is no unclaimed fee ledger or unused input trapped by a successful operation.

**Never send assets directly to a pool or the factory.** A direct reserve transfer buys no shares and does not change prices. Anyone can collect such surplus, including before the first mint. This prevents accidental transfers from blocking initialization or stranding reserve dust. There is no recovery guarantee for the sender. Unrelated tokens or forced native currency have no rescue path.

### Swap accounting

For input reserve `x`, output reserve `y`, input `d` and rate `f` in basis points, the contract computes

```text
effective = d * (10_000 - f)
out       = floor(effective * y / (10_000 * x + effective))
local     = 0 if disabled, otherwise floor(d * f / 20_000)
newX      = x + d - local
newY      = y - out
```

The chosen local split is **50% of the fee** when enabled (`LOCAL_FEE_DIVISOR = 2`), paid immediately in the input token. The remaining fee and rounding compound for LPs. When disabled, the full fee compounds. The registry receives zero. The pool emits `Swap` with exact gross input, output and the local payment actually made. `Sync`, `LiquidityAdded`, `LiquidityRemoved` and `ExcessCollected` expose the other accounting changes.

Since `newX >= x + effective / 10_000` and output rounds down, `newX * newY >= x * y`. Every swap checks that inequality on the post-payment reserves. The product can decrease on withdrawals.

**Small trades pay no local share.** `local` is rounded down per swap and no remainder is carried, so it is zero for every input below `20_000 / f` raw units: 667 units at 30 bps, 200 at 100 bps, 20,000 at 1 bp. The truncated part stays in the reserve for LPs. This matters only for low-decimal tokens. With a 2-decimal token at 30 bps, trades under 6.67 tokens pay the recipient nothing. A recipient who needs revenue from small trades should not rely on such a pair.

**Local payment delivery** — the recipient is fixed for the life of the pool, so a payment the input token refuses must not stop trading. The pool calls `transfer(feeRecipient, local)` with a fixed allowance of `LOCAL_FEE_GAS = 300_000` gas and judges the result by its own balance.

| Pool balance after the call | Result |
| --- | --- |
| Lower by exactly `local` | Paid. `Swap.recipientFee = local`. |
| Unchanged (the token reverted, ran out of its allowance, or moved nothing) | The share stays in the input reserve for LPs: `newX = x + d`, a second `Sync` is emitted and `Swap.recipientFee = 0`. The trader's output is unchanged. |
| Anything else | The swap reverts with `InexactTransfer`. |

A refused share is not owed later. There is no ledger and the recipient cannot claim it. Payments resume by themselves once the token accepts the recipient again. A swap that arrives with too little gas to hand the token the whole allowance reverts with `InsufficientGas`, so the gas a trader sends never decides whether the recipient is paid. Swaps with a nonzero local share therefore need a transaction gas limit of roughly 390,000 or more, though they use far less. `eth_estimateGas` returns a limit that passes. A token whose plain transfer costs more than the allowance never pays the recipient. A recipient contract or token hook that burns the allowance adds at most that much gas to each swap.

### Token assumptions

The pool checks inputs, commits reserve and LP effects before token transfers, and guards all reserve-moving entry points with a shared ReentrancyGuard. The one later write is the upward reserve correction for a refused local payment, made under the guard before the output is sent. SafeERC20 accepts successful no-return tokens and rejects false returns. Final balance checks cover changes to the other asset during callbacks. Failures revert the whole operation. What each transfer must satisfy depends on what it protects.

| Transfer | Pool side | Counterparty side |
| --- | --- | --- |
| Deposit and swap input | Credited exactly the amount | Debited exactly the amount |
| Swap output, `collectExcess` | Debited exactly the amount | Credited exactly the amount |
| `removeLiquidity` legs | Debited exactly the amount | Balance gains at least `minA` / `minB`, else `Slippage` |
| Local payment | Debited exactly the amount, or nothing | Not checked |

**Exits stay open when a reserve changes.** If a token that was plain at deposit later charges a fee on the delivered amount, deposits and trades of it revert, as the brief requires. Holders can still redeem both reserves. The pool is debited exactly what the burned shares were owed and the holder bears the token's own charge on that leg. Pass minimums below the pro rata amounts to accept the charge, or zero to exit unconditionally. A caller whose balance does not rise on receipt, such as a contract that forwards tokens in a hook, must also pass zero.

Use stable-balance, honest ERC-20 implementations. Transfer taxes, sender surcharges and inexact deliveries revert. Rebasing, deceptive balance reports, blocklists, transfer pauses and hooks that move additional balances can break trading or withdrawals. A token that debits the pool more than it was asked to send, pauses, or blocks the pool or a holder still stops that holder's exit. A blocked or reverting local recipient loses its share for those swaps and does not stop them. No administrator can bypass a token failure. Assess reserve risk and obtain independent review before entrusting value to any deployment.

## After launch

The contracts-only launch entry is `src/DadPoolFactory.sol:DadPoolFactory` with no arguments, value, owner or initializer. The pool is deployed through `createPool`. Its constructor takes `(address tokenA, address tokenB, uint16 feeBps, address recipient, bytes32 didHash)`. The two test reserves live under `script/` and are used solely for smoke testing. No application address, admin secret, fee wallet, manifest or signer is embedded in the code.

### Sepolia smoke sequence

The authorized operator supplies a Sepolia RPC, its own gas-funded address `OPERATOR`, the organization's actual `DAD_DID` and the selected `FEE_BPS` (0–100). The address must match the signing account and receives all mock units. It gets no administrative privileges. For the existing launch, verify `FACTORY` against the deployment handoff first. The following command simulates without sending.

```sh
DID_HASH=$(cast keccak "$DAD_DID")
forge script script/DeploySepolia.s.sol:DeploySepolia \
  --rpc-url "$SEPOLIA_RPC_URL" --sender "$OPERATOR" \
  --sig "runWithFactory(address,address,bytes32,uint16)" \
  "$FACTORY" "$OPERATOR" "$DID_HASH" "$FEE_BPS"
```

For an independent fresh deployment, the following offline rehearsal includes factory creation. This path is also exercised by `test/Deployment.t.sol`.

```sh
forge script script/DeploySepolia.s.sol:DeploySepolia \
  --offline --chain 11155111 --sig "run(address,bytes32,uint16)" \
  "$OPERATOR" "$DID_HASH" "$FEE_BPS"
```

Only the authorized launch operator should broadcast. Use the reviewed RPC-backed invocation with the operator's secure signing account, `--broadcast --slow --verify` and explorer credentials configured in the operator's own tooling. For a fresh RPC-backed run replace `--offline --chain 11155111` with `--rpc-url "$SEPOLIA_RPC_URL" --sender "$OPERATOR"`. The script refuses other chains.

1. Deploy `MockReserveA` (MRA) and `MockReserveB` (MRB), each with 1,000,000 whole tokens, 18 decimals and a single constructor mint to the operator.
2. Register one pool in MRA/MRB order with the supplied DID hash and fee, local payouts explicitly disabled, and the canonical DLP labels.
3. Approve 10,100 MRA and 10,000 MRB. Seed 10,000 of each, swap 100 MRA for the quoted MRB, then remove all circulating shares. The smoke deadline is 30 minutes from simulation.
4. Save the four confirmed addresses, receipt hashes, event data and block numbers. These are separate transactions. On partial failure, inspect receipts and balances before continuing, clear unneeded approvals and refresh expired deadlines. Avoid concurrent calls from this operator during deployment.

### Confirm results and verify source

Run the read-only check at the final withdrawal block before any further pool activity, using addresses from the receipts and `PoolCreated`. It checks registration, token order, fee, DID, lock, supply, operator balances and allowances. The expected residual backing is exactly 1,010 raw MRA units and 991 raw MRB units for the 1,000 locked raw DLP units.

```sh
forge script script/DeploySepolia.s.sol:DeploySepolia \
  --rpc-url "$SEPOLIA_RPC_URL" --fork-block-number "$FINAL_BLOCK" \
  --sig "checkSmoke((address,address,address,address),address,bytes32,uint16)" \
  "($FACTORY,$MRA,$MRB,$POOL)" "$OPERATOR" "$DID_HASH" "$FEE_BPS"
```

Confirm source matches for the registry, both mock contracts and the factory-created pool on the Sepolia explorer. For any missing match, use the same project and compiler settings. For the smoke pool, first confirm `feeRecipient()` is disabled. The following commands encode its actual constructor arguments.

```sh
LOCAL=$(cast call "$POOL" "feeRecipient()(address)" --rpc-url "$SEPOLIA_RPC_URL")
MOCK_ARGS=$(cast abi-encode "f(address)" "$OPERATOR")
POOL_ARGS=$(cast abi-encode "f(address,address,uint16,address,bytes32)" \
  "$MRA" "$MRB" "$FEE_BPS" "$LOCAL" "$DID_HASH")
forge verify-contract --chain 11155111 --watch "$FACTORY" src/DadPoolFactory.sol:DadPoolFactory
forge verify-contract --chain 11155111 --watch --constructor-args "$MOCK_ARGS" "$MRA" script/MockReserves.sol:MockReserveA
forge verify-contract --chain 11155111 --watch --constructor-args "$MOCK_ARGS" "$MRB" script/MockReserves.sol:MockReserveB
forge verify-contract --chain 11155111 --watch --constructor-args "$POOL_ARGS" "$POOL" src/DadPool.sol:DadPool
```

Publish the confirmed addresses and explorer matches together. No post-launch settings or ownership transfers exist.

## Test coverage

- `Factory.t.sol` covers identity, concurrent registrations, duplicate pairs, invalid configuration, isolation and missing privileged selectors.
- `Liquidity.t.sol` and `Swap.t.sol` cover supply, pro rata rounding, transferable claims, deadlines, slippage, bounds, excess assets, both fee paths and fuzzed accounting.
- `TokenBehavior.t.sol` exercises failed and empty returns, taxes, extra debits, cross-token drift, callbacks, rollback and reentrancy on every transfer leg, including each outcome of the local payment and of an exit.
- `Resilience.t.sol` covers a reserve that starts charging on delivery after deposits (both holders exit, deposits and trades stay rejected, fuzzed partial exits stay backed), a refused local payment (compounds, product never falls, payments resume), a gas-limit sweep showing a short call reverts and never skips the payment, and the rounding threshold of the local share.
- `PoolInvariant.t.sol` maintains a separate four-user ledger and runs both fee policies for 128 sequences of 64 actions each. It checks every swap product, all claims including the lock, exact token conservation, attempted privileged calls and full exit after each sequence. Unexpected handler reverts fail the run.
- `Deployment.t.sol` rehearses both launch paths and wrong-chain and configuration failures. Tests use local state and simulated actors. Independent auditing and live verification remain separate steps.

# CortexFi

A synthetic asset protocol on Stacks that provides exposure to the neurotechnology sector. Users deposit STX as collateral to mint **cNEURO**, a synthetic token tracking a neurotech index. The protocol enforces collateralization ratios, accrues stability fees, and supports permissionless liquidations when vaults fall below the liquidation threshold.

---

## Features

- **Collateralized Debt Positions (Vaults)** — Lock STX to mint cNEURO at a configurable minimum collateral ratio (default 150%).
- **cNEURO Synthetic Token** — SIP-010 compatible fungible token representing neurotech sector exposure.
- **Stability Fees** — Per-block linear fee accrual on outstanding debt (default 2% annually).
- **Liquidation Engine** — Any address can liquidate undercollateralized vaults (below 130% by default) and receive a collateral bonus (default 10%).
- **Oracle Integration** — Dual-price oracle (STX/USD and cNEURO/USD) with a staleness guard (~24 hours at 10-minute blocks).
- **Governance** — Token-gated governor system with two-step transfer. The governor controls all protocol parameters.
- **Protocol Fee Collection** — Mint and redeem fees accumulate in the contract; the governor can withdraw the surplus above locked collateral.

---

## Contract Architecture

### Token

| Token | Symbol | Decimals | Standard |
|-------|--------|----------|----------|
| CortexFi Neurotech Index | cNEURO | 6 | SIP-010 (fungible token) |

### Default Protocol Parameters

| Parameter | Value | Notes |
|-----------|-------|-------|
| Minimum collateral ratio | 15000 bps | 150.00% |
| Liquidation threshold | 13000 bps | 130.00% |
| Liquidation penalty | 1000 bps | 10.00% |
| Stability fee | 200 bps | 2.00% per year |
| Mint fee | 50 bps | 0.50% |
| Redeem fee | 50 bps | 0.50% |
| Oracle staleness limit | 144 blocks | ~24 hours |

---

## Contract Functions

### Read-Only

#### `is-paused`
Returns `bool`. True when the contract is paused and all state-modifying operations are blocked.

#### `get-governor`
Returns the current governor `principal`.

#### `get-oracle-prices`
Returns a tuple `{ stx-usd, neuro-usd, last-update }` with the latest oracle data.

#### `get-protocol-params`
Returns all current governance-controlled protocol parameters as a tuple.

#### `get-vault (vault-id uint)`
Returns `(optional vault)` containing `owner`, `collateral`, `debt`, `last-fee-block`, and `created-at` for the given vault ID.

#### `get-owner-vaults (owner principal)`
Returns the list of vault IDs (up to 10) belonging to the given principal.

#### `get-cneuro-balance (holder principal)`
Returns the cNEURO balance of a principal.

#### `get-gov-balance (holder principal)`
Returns the governance token balance of a principal.

#### `get-total-collateral`
Returns total STX locked across all vaults in micro-STX.

#### `get-total-minted`
Returns total cNEURO minted and outstanding.

#### `get-accumulated-fees`
Returns accumulated protocol fees in micro-STX.

#### `collateral-usd-value (collateral-ustx uint)`
Returns the USD value (PRECISION-scaled) of a given micro-STX collateral amount at the current oracle price.

#### `debt-usd-value (debt-cneuro uint)`
Returns the USD value (PRECISION-scaled) of a given cNEURO debt amount at the current oracle price.

#### `vault-collateral-ratio (vault-id uint)`
Returns `(optional uint)` — the collateralization ratio in basis points for a vault. Returns `none` if debt is zero.

#### `is-liquidatable (vault-id uint)`
Returns `bool`. True when the vault's collateral ratio is below the liquidation threshold.

#### `accrued-fee (vault-id uint)`
Returns the pending stability fee in cNEURO units for a given vault based on blocks elapsed since the last accrual.

#### `get-name` / `get-symbol` / `get-decimals` / `get-total-supply` / `get-balance` / `get-token-uri`
Standard SIP-010 metadata read-only functions.

---

### Public — Oracle Management

#### `update-oracle (stx-usd uint) (neuro-usd uint)`
Updates both oracle prices atomically. Both values must be positive and below `MAX-ORACLE-PRICE`. Callable by the governor, the designated oracle provider, or any approved oracle updater.

| Parameter | Type | Description |
|-----------|------|-------------|
| `stx-usd` | `uint` | STX price in USD, scaled by PRECISION (1e6) |
| `neuro-usd` | `uint` | cNEURO index price in USD, scaled by PRECISION (1e6) |

#### `set-oracle-provider (provider principal)`
Sets the designated oracle provider address. Governor only.

#### `set-oracle-updater (updater principal) (approved bool)`
Adds or removes an address from the oracle updater whitelist. Governor only.

---

### Public — Vault Operations

#### `open-vault (collateral-amount uint)`
Creates a new vault and transfers STX collateral from the caller to the contract. Returns the new `vault-id`. Each address may hold up to 10 vaults.

| Parameter | Type | Description |
|-----------|------|-------------|
| `collateral-amount` | `uint` | micro-STX to deposit as collateral |

#### `deposit-collateral (vault-id uint) (amount uint)`
Adds more STX collateral to an existing vault. Vault owner only.

| Parameter | Type | Description |
|-----------|------|-------------|
| `vault-id` | `uint` | Target vault |
| `amount` | `uint` | micro-STX to add |

#### `withdraw-collateral (vault-id uint) (amount uint)`
Withdraws collateral from a vault. If the vault has outstanding debt, the remaining collateral must still satisfy the minimum collateral ratio after withdrawal. Vault owner only.

| Parameter | Type | Description |
|-----------|------|-------------|
| `vault-id` | `uint` | Target vault |
| `amount` | `uint` | micro-STX to withdraw |

#### `mint-cneuro (vault-id uint) (amount uint)`
Mints cNEURO against a vault's collateral. A mint fee (default 0.50%) is deducted and minted to the protocol treasury. The resulting collateral ratio must meet the minimum. Requires a fresh oracle. Vault owner only.

| Parameter | Type | Description |
|-----------|------|-------------|
| `vault-id` | `uint` | Target vault |
| `amount` | `uint` | Gross cNEURO to mint (fee deducted from this amount) |

Returns `(ok net-amount)` — the cNEURO amount actually received by the caller.

#### `repay-cneuro (vault-id uint) (amount uint)`
Burns cNEURO from the caller to reduce vault debt. Accrued stability fees are settled first. If `amount` exceeds total debt, only the exact debt is burned. Vault owner only.

| Parameter | Type | Description |
|-----------|------|-------------|
| `vault-id` | `uint` | Target vault |
| `amount` | `uint` | cNEURO to repay |

Returns `(ok actual-repaid)`.

#### `close-vault (vault-id uint)`
Repays all outstanding debt (including accrued fees) and returns all collateral to the owner. Deletes the vault record. Vault owner only.

| Parameter | Type | Description |
|-----------|------|-------------|
| `vault-id` | `uint` | Vault to close |

---

### Public — Liquidation

#### `liquidate (vault-id uint)`
Liquidates an undercollateralized vault. The caller must hold enough cNEURO to cover the full vault debt (including accrued fees). On success, the caller receives the equivalent STX value of the debt plus a liquidation bonus (default 10%). Any collateral remaining after the payout is returned to the vault owner. The vault is deleted.

| Parameter | Type | Description |
|-----------|------|-------------|
| `vault-id` | `uint` | Vault to liquidate |

Returns `(ok { payout, remaining })`.

---

### Public — Token Transfer

#### `transfer-cneuro (amount uint) (sender principal) (recipient principal) (memo (optional (buff 34)))`
Transfers cNEURO between principals. `tx-sender` must equal `sender`.

| Parameter | Type | Description |
|-----------|------|-------------|
| `amount` | `uint` | cNEURO to transfer |
| `sender` | `principal` | Sending address (must equal `tx-sender`) |
| `recipient` | `principal` | Receiving address |
| `memo` | `(optional (buff 34))` | Optional memo printed on-chain |

---

### Public — Governance

#### `distribute-gov-tokens (recipient principal) (amount uint)`
Credits governance token balance to an address. For initial distribution. Governor only.

#### `transfer-gov (amount uint) (recipient principal)`
Transfers governance tokens from the caller to another address.

#### `propose-governor (candidate principal)`
Proposes a new governor. Caller must hold at least the governance token threshold (default 1,000,000).

#### `accept-governance`
Finalizes a pending governor transfer. Must be called by the proposed candidate.

#### `set-min-collateral-ratio (new-ratio uint)`
Sets the minimum collateral ratio in basis points. Must be greater than the liquidation threshold. Governor only.

#### `set-liq-threshold (new-threshold uint)`
Sets the liquidation threshold in basis points. Must be below the minimum collateral ratio and above 10000 (100%). Governor only.

#### `set-liq-penalty (new-penalty uint)`
Sets the liquidation penalty in basis points. Maximum 3000 (30%). Governor only.

#### `set-stability-fee (new-fee-bps uint)`
Sets the annual stability fee in basis points. Maximum 2000 (20%). Governor only.

#### `set-mint-fee (new-fee-bps uint)`
Sets the mint fee in basis points. Maximum 500 (5%). Governor only.

#### `set-redeem-fee (new-fee-bps uint)`
Sets the redeem fee in basis points. Maximum 500 (5%). Governor only.

#### `set-governance-threshold (new-threshold uint)`
Sets the minimum governance token balance required to propose a governor change. Governor only.

#### `set-paused (paused bool)`
Pauses or unpauses the contract. When paused, all vault and transfer operations revert. Governor only.

#### `withdraw-fees (recipient principal) (amount uint)`
Transfers surplus STX (contract balance minus locked collateral) to a recipient. Governor only.

---

## Error Codes

| Constant | Code | Meaning |
|----------|------|---------|
| `ERR-NOT-AUTHORIZED` | u100 | Caller is not permitted to perform this action |
| `ERR-PAUSED` | u101 | Contract is paused |
| `ERR-INVALID-AMOUNT` | u102 | Amount is zero or otherwise invalid |
| `ERR-INSUFFICIENT-BALANCE` | u103 | Insufficient token or collateral balance |
| `ERR-VAULT-NOT-FOUND` | u104 | No vault exists for the given ID |
| `ERR-UNDERCOLLATERALIZED` | u105 | Action would leave vault below minimum ratio |
| `ERR-OVERCOLLATERALIZED` | u106 | Reserved |
| `ERR-ORACLE-STALE` | u107 | Oracle price data has not been updated recently enough |
| `ERR-LIQUIDATION-BLOCKED` | u108 | Vault is not eligible for liquidation |
| `ERR-ZERO-PRICE` | u109 | Oracle price is zero |
| `ERR-ALREADY-EXISTS` | u110 | Vault limit (10) reached for this owner |
| `ERR-BELOW-MIN-COLLATERAL` | u111 | Collateral below required minimum |
| `ERR-TRANSFER-FAILED` | u112 | STX or token transfer failed |
| `ERR-INVALID-PARAM` | u113 | Parameter value outside permitted range |

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.0 or later
- Node.js 18+ (for Clarinet's test runner if using TypeScript tests)

### Setup

```bash
# Install Clarinet via Homebrew (macOS/Linux)
brew install clarinet

# Or via the installer script
curl -L https://raw.githubusercontent.com/hirosystems/clarinet/main/scripts/install.sh | sh

# Clone the repository
git clone https://github.com/your-org/cortexfi.git
cd cortexfi

# Verify Clarinet can parse the contract
clarinet check
```

---

## Project Structure

```
cortexfi/
├── contracts/
│   └── cortexfi.clar        # Main contract
├── tests/
│   └── cortexfi_test.ts     # Clarinet unit tests
├── settings/
│   ├── Devnet.toml
│   ├── Testnet.toml
│   └── Mainnet.toml
├── Clarinet.toml
└── README.md
```

---

## Local Development

```bash
# Start the Clarinet console (REPL against a local simulated chain)
clarinet console

# Inside the console — seed the oracle and open a vault
(contract-call? .cortexfi update-oracle u2000000 u5000000)
(contract-call? .cortexfi open-vault u10000000)

# Run the test suite
clarinet test
```

---

## Deployment

### Testnet

1. Configure `settings/Testnet.toml` with your deployer address and mnemonic.
2. Fund the deployer address with testnet STX from the [Stacks faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).
3. Deploy:

```bash
clarinet deployments apply --testnet
```

4. After deployment, initialize the oracle with live prices:

```bash
# Using the Stacks CLI or a custom script
stx call_contract \
  --contract_address <DEPLOYER>.<CONTRACT_NAME> \
  --function_name update-oracle \
  --arguments u<STX_USD_PRICE> u<NEURO_USD_PRICE> \
  --testnet
```

### Mainnet

1. Audit the contract and all governance key management procedures before mainnet deployment.
2. Configure `settings/Mainnet.toml` with your deployer credentials.
3. Deploy:

```bash
clarinet deployments apply --mainnet
```

4. Transfer governorship to a multisig or DAO contract via `propose-governor` and `accept-governance`.
5. Approve oracle updater addresses via `set-oracle-updater`.
6. Distribute initial governance tokens via `distribute-gov-tokens`.

---

## Security Considerations

- **Oracle freshness** — All minting and liquidation operations revert if the oracle has not been updated within `ORACLE-STALENESS-BLOCKS` (144 blocks, ~24 hours). Ensure reliable oracle infrastructure before deploying to production.
- **Governance key custody** — The initial governor is `CONTRACT-OWNER` (the deploying address). Transfer to a secure multisig immediately after deployment.
- **Liquidation bot** — There is no on-chain automated liquidation. External keepers must monitor vault health and call `liquidate` when vaults become undercollateralized.
- **Vault limit** — Each address is capped at 10 concurrent vaults. This is enforced at the contract level.
- **Fee withdrawal** — Only STX in excess of `total-collateral-locked` can be withdrawn as fees, preventing collateral from being drained.

---

## License

MIT
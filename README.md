# aiw3-airdrop

Smart contracts for AIW3 token airdrop, vesting, and liquidity custody, built with Solidity ^0.8.24 and OpenZeppelin libraries.

## Contract Overview

| Contract | File | Purpose |
|----------|------|---------|
| Merkle Airdrop Claim | `MerkleAirdropClaim.sol` | Users claim airdrop tokens with a Merkle proof |
| Category Vesting | `AIW3Vesting.sol` | Linear monthly token release by category |
| Liquidity Vault | `LiquidityVault.sol` | On-chain multi-sig custody for liquidity tokens |

---

## MerkleAirdropClaim — Merkle Airdrop Claim

### Overview

Users prove they are on the whitelist via a Merkle tree and claim their allocated AIW3 tokens in a single transaction. Each address can claim only once.

### Security Design

- **Role separation**: Only `merkleAdmin` can upload or update the Merkle root; the Owner cannot modify the root directly
- **Owner permissions**: Can replace merkleAdmin, pause the contract, and deposit tokens
- **Permanent lock**: `lockWithdrawals()` permanently disables Owner `withdraw`, `setMerkleAdmin`, and `setMerkleRoot` (one-way)
- **Domain-separated leaves**: Merkle leaves bind `chainId` and contract address to prevent cross-chain / cross-deployment replay
- **Reentrancy protection**: Critical functions are guarded with `nonReentrant`

### Merkle Leaf Format

```
leaf = keccak256(bytes.concat(keccak256(abi.encode(chainId, address(this), account, amount))))
```

### Key Functions

| Function | Caller | Description |
|----------|--------|-------------|
| `claim(amount, merkleProof)` | User | Submit proof and claim tokens |
| `verifyProof(account, amount, proof)` | Anyone | Verify a proof on-chain |
| `setMerkleRoot(newRoot)` | merkleAdmin | Upload or update the Merkle root |
| `setMerkleAdmin(newAdmin)` | Owner | Replace the Merkle admin |
| `deposit(amount)` | Owner | Deposit airdrop tokens into the contract |
| `withdraw(to, amount)` | Owner | Withdraw tokens (disabled after lock) |
| `lockWithdrawals()` | Owner | Permanently lock withdraw + merkle config changes |
| `pause()` / `unpause()` | Owner | Pause or resume claiming |

### Constructor Parameters

```solidity
constructor(address token_, address initialOwner, address merkleAdmin_)
```

- `token_`: AIW3 token address
- `initialOwner`: Contract owner (multisig recommended)
- `merkleAdmin_`: Merkle root admin (multisig recommended); defaults to Owner if `address(0)`

---

## AIW3Vesting — Category-Based Vesting

### Overview

Configures vesting schedules across 5 categories. Beneficiaries unlock tokens monthly and actively claim released amounts. Unlocks follow **calendar months**, defaulting to the 1st of each month at 00:00 UTC.

### Token Allocation (1B total supply)

| Category | Enum | Share | Amount | Cliff | Release Schedule |
|----------|------|-------|--------|-------|------------------|
| Agent | 0 | 20% | 200M | None | T+1M ~ T+48M (48 periods) |
| Trading | 1 | 20% | 200M | None | T+1M ~ T+48M (48 periods) |
| Treasury | 2 | 15% | 150M | None | T+1M ~ T+48M (48 periods) |
| Team | 3 | 15% | 150M | 12 months | T+13M ~ T+48M (36 periods) |
| Investors | 4 | 10.5% | 105M | 12 months | T+13M ~ T+48M (36 periods) |

> No release on TGE day; period 1 = the first vestDay strictly after TGE (default: 1st of each month).

### Security Design

- **One-time configuration**: Each category stream can only be configured once and cannot be reconfigured
- **Schedule validation**: `cliffMonths >= scheduleMonths` is rejected to prevent permanently locked funds
- **Beneficiary self-custody**: Only the current beneficiary can change the beneficiary address; the Owner cannot
- **Deposit cap**: `deposit()` cannot exceed remaining funding need; gap accounts for `globalReleased`
- **Pausable**: Owner can pause `release()` operations

### Key Functions

| Function | Caller | Description |
|----------|--------|-------------|
| `configureStream(...)` | Owner | Configure a single category stream |
| `configureDefaultStreams(beneficiaries, start)` | Owner | One-shot configure all 5 default streams |
| `setBeneficiary(category, newBeneficiary)` | Beneficiary | Transfer beneficiary address |
| `deposit(amount)` | Owner | Deposit vesting tokens |
| `release(category)` | Beneficiary | Claim currently releasable tokens |
| `releasable(category)` | Anyone | Query currently claimable amount |
| `vestedAmount(category, timestamp)` | Anyone | Query total vested amount at a given time |
| `getAllStreams()` | Anyone | Batch read all 5 streams and releasable amounts |
| `isFullyFunded()` | Anyone | Whether balance covers outstanding liability (`totalAllocated - globalReleased`) |
| `pause()` / `unpause()` | Owner | Pause or resume releases |

### Constructor Parameters

```solidity
constructor(address token_, address initialOwner)
```

- `token_`: AIW3 token address
- `initialOwner`: Contract owner

---

## LiquidityVault — Liquidity Custody Vault

### Overview

An on-chain multi-signature vault for AIW3 liquidity tokens. Signers deposit tokens and execute withdrawals through a proposal-and-confirm flow. Governance changes (signer set, threshold, per-tx cap) also require multi-sig approval.

### Withdrawal Flow

```
1. Any signer → proposeWithdraw(to, amount)
2. Other signers → confirmWithdraw(id)
3. At threshold → auto transfer (if not expired or cancelled)
```

### Security Design

- **Multi-sig only**: No single Owner; all signers have equal rights
- **Proposal expiry**: Withdraw and governance proposals expire after 7 days (`EXPIRY`)
- **Multi-sig cancel**: Unexecuted withdraw proposals can be cancelled with threshold confirmations
- **Active signer votes only**: Removed signers' confirmations do not count toward execution threshold
- **Per-tx cap**: `maxWithdrawAmount` limits each withdrawal (0 = unlimited)
- **Governance via multi-sig**: Signer/threshold/cap changes require the same threshold
- **Reentrancy protection**: Critical functions are guarded with `nonReentrant`

### Governance Actions

| Action | Function | Description |
|--------|----------|-------------|
| ChangeThreshold | `proposeChangeThreshold(newThreshold)` | Update required confirmation count |
| AddSigner | `proposeAddSigner(newSigner)` | Add a new signer |
| RemoveSigner | `proposeRemoveSigner(signer)` | Remove an existing signer |
| ReplaceSigner | `proposeReplaceSigner(old, new)` | Replace a signer atomically |
| SetMaxWithdraw | `proposeSetMaxWithdraw(newMax)` | Update per-tx withdraw cap |

### Key Functions

| Function | Caller | Description |
|----------|--------|-------------|
| `deposit(amount)` | Signer | Deposit tokens into the vault |
| `proposeWithdraw(to, amount)` | Signer | Create a withdrawal proposal |
| `confirmWithdraw(id)` | Signer | Confirm a withdrawal proposal |
| `cancelWithdraw(id)` | Signer | Confirm cancellation of a proposal |
| `confirmGov(id)` | Signer | Confirm a governance proposal |
| `cancelGov(id)` | Signer | Cancel own unexecuted gov proposal (single confirm) |
| `getRequest(id)` | Anyone | Query withdrawal proposal details |
| `getGovRequest(id)` | Anyone | Query governance proposal details |
| `activeWithdrawConfirmCount(id)` | Anyone | Live confirm count from current signers only |
| `activeGovConfirmCount(id)` | Anyone | Live gov confirm count from current signers only |
| `signers()` / `signerCount()` | Anyone | Query signer list and count |
| `tokenBalance()` | Anyone | Query vault token balance |

### Constructor Parameters

```solidity
constructor(address token_, address[] memory signers_, uint256 threshold_, uint256 maxWithdrawAmount_)
```

- `token_`: AIW3 token address
- `signers_`: Initial multi-sig signer list
- `threshold_`: Confirmations required (`1 <= threshold <= signers.length`)
- `maxWithdrawAmount_`: Per-transaction withdraw cap; `0` = unlimited

---

## Dependencies

- Solidity `^0.8.24`
- OpenZeppelin Contracts:
  - `IERC20` / `SafeERC20`
  - `Ownable`
  - `Pausable`
  - `ReentrancyGuard`
  - `MerkleProof`

## Deployment Recommendations

1. **Use a multisig wallet as Owner** to reduce single-point-of-failure risk
2. **Use a multisig wallet as merkleAdmin**, isolated from the Owner
3. After deploying the airdrop contract, call `lockWithdrawals()` to permanently lock Owner withdrawal and merkle config changes
4. When building the Merkle tree, include `chainId` and deployed contract address in each leaf (see leaf format above)
5. For the vesting contract, call `configureDefaultStreams()` to set up all 5 categories, then fund incrementally via `deposit()`
6. For the liquidity vault, deploy with a multi-sig signer set and a reasonable `maxWithdrawAmount`; fund via signer `deposit()` calls
7. Use separate signer wallets for the liquidity vault; avoid reusing personal hot wallets

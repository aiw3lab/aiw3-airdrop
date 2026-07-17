# aiw3-airdrop

Smart contracts for AIW3 token airdrop and vesting, built with Solidity ^0.8.24 and OpenZeppelin libraries.

## Contract Overview

| Contract | File | Purpose |
|----------|------|---------|
| Merkle Airdrop Claim | `MerkleAirdropClaim.sol` | Users claim airdrop tokens with a Merkle proof |
| Category Vesting | `AIW3Vesting.sol` | Linear monthly token release by category |

---

## MerkleAirdropClaim — Merkle Airdrop Claim

### Overview

Users prove they are on the whitelist via a Merkle tree and claim their allocated AIW3 tokens in a single transaction. Each address can claim only once.

### Security Design

- **Role separation**: Only `merkleAdmin` can upload or update the Merkle root; the Owner cannot modify the root directly
- **Owner permissions**: Can replace merkleAdmin, pause the contract, and deposit tokens
- **Permanent withdrawal lock**: Owner can call `lockWithdrawals()` to permanently disable withdrawals (one-way, builds user trust)
- **Reentrancy protection**: Critical functions are guarded with `nonReentrant`

### Merkle Leaf Format

```
leaf = keccak256(bytes.concat(keccak256(abi.encode(account, amount))))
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
| `lockWithdrawals()` | Owner | Permanently disable Owner withdrawals |
| `pause()` / `unpause()` | Owner | Pause or resume claiming |

### Constructor Parameters

```solidity
constructor(address token_, address initialOwner, address merkleAdmin_)
```

- `token_`: AIW3 token address
- `initialOwner`: Contract owner (multisig recommended)
- `merkleAdmin_`: Merkle root admin; defaults to Owner if `address(0)`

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
- **Beneficiary self-custody**: Only the current beneficiary can change the beneficiary address; the Owner cannot
- **Deposit cap**: `deposit()` cannot exceed the remaining funding need, preventing over-deposit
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
| `isFullyFunded()` | Anyone | Whether contract balance covers all configured allocations |
| `pause()` / `unpause()` | Owner | Pause or resume releases |

### Constructor Parameters

```solidity
constructor(address token_, address initialOwner)
```

- `token_`: AIW3 token address
- `initialOwner`: Contract owner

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
2. After deploying the airdrop contract, call `lockWithdrawals()` to permanently lock Owner withdrawal rights
3. Assign Merkle root upload rights to a separate `merkleAdmin` address, isolated from the Owner
4. For the vesting contract, call `configureDefaultStreams()` to set up all 5 categories, then fund incrementally via `deposit()`

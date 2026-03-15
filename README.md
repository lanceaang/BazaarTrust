# BazaarTrust

BazaarTrust is an on-chain marketplace seller reputation system built in Clarity for the Stacks blockchain. It evaluates seller behavior across three dimensions — fulfillment speed, dispute rate, and counterparty feedback — and distills them into a single, transparent trust score between 0 and 100. Sellers who fall below the suspension threshold are automatically flagged and blocked from receiving new orders until reinstated by a moderator or contract owner.

---

## Table of Contents

- [Features](#features)
- [Architecture Overview](#architecture-overview)
- [Trust Score Algorithm](#trust-score-algorithm)
- [Error Codes](#error-codes)
- [Contract Functions](#contract-functions)
  - [Admin](#admin)
  - [Seller Registration](#seller-registration)
  - [Order Lifecycle](#order-lifecycle)
  - [Disputes](#disputes)
  - [Feedback](#feedback)
  - [Read-Only](#read-only)
- [Installation](#installation)
- [Deployment](#deployment)
- [License](#license)

---

## Features

- Seller registration with on-chain profile tracking
- Full order lifecycle management: pending, shipped, completed, disputed, resolved, and cancelled states
- Fulfillment speed scoring based on Stacks block height elapsed between order creation and shipment
- Dispute system with moderator-controlled resolution and outcome-weighted penalties
- One-per-order buyer feedback with 1-to-5 star ratings and optional comments
- Composite trust score (0-100) recalculated automatically on every state change
- Automatic seller suspension when trust score drops below threshold
- Moderator whitelist managed by the contract owner
- Stateless `preview-trust-score` read-only function for off-chain simulation

---

## Architecture Overview

The contract maintains five data maps:

| Map | Key | Purpose |
|---|---|---|
| `sellers` | `principal` | Seller profile with aggregated stats and trust score |
| `orders` | `order-id (uint)` | Full order record including status and dispute fields |
| `feedback` | `order-id (uint)` | Rating and comment submitted by the buyer |
| `disputes` | `order-id (uint)` | Dispute detail and resolution outcome |
| `moderators` | `principal` | Whitelist of addresses authorized to resolve disputes |

A global `next-order-id` data variable is incremented on every successful `place-order` call.

---

## Trust Score Algorithm

The trust score is a weighted composite of three components, each normalized to a 0-100 scale:

```
trust-score = (speed-score * 30 + dispute-score * 40 + feedback-score * 30) / 100
```

### Fulfillment Speed Score

Scored per order at the moment the buyer confirms receipt, based on blocks elapsed between order creation and `mark-shipped`:

| Blocks elapsed | Score |
|---|---|
| <= 144 (~1 day) | 100 |
| <= 432 (~3 days) | 75 |
| <= 1008 (~7 days) | 50 |
| > 1008 | 20 |

The per-seller speed score is the average of all individual order speed scores. Defaults to 50 when no completed orders exist.

### Dispute Score

Starts at 100 and is reduced by two penalty terms derived from the seller's completed order history:

- `rate-penalty`: `(dispute-count * 100) / completed-orders`, capped at 80
- `lost-penalty`: `(dispute-lost-count * 100) / completed-orders`, capped at 60

```
dispute-score = 100 - (rate-penalty + lost-penalty)
```

Floored at 0. Defaults to 100 when no completed orders exist.

### Feedback Score

Maps the average star rating (1-5) to a 0-100 scale:

```
feedback-score = (average-rating - 1) * 25
```

Defaults to 50 (neutral) when no feedback has been submitted.

### Suspension

A seller is automatically suspended (`suspended: true`) whenever `refresh-trust-score` produces a value below `SUSPENSION-THRESHOLD` (20). Suspended sellers cannot receive new orders until manually reinstated via `set-seller-suspended`.

A seller's trust score is not considered meaningful until they have completed at least `MIN-ORDERS-FOR-SCORE` (3) orders. The `is-seller-trusted` read-only function enforces this minimum alongside the suspension and threshold checks.

---

## Error Codes

| Constant | Code | Meaning |
|---|---|---|
| `ERR-NOT-AUTHORIZED` | u100 | Caller is not permitted to perform this action |
| `ERR-SELLER-NOT-FOUND` | u101 | No seller registered at the given principal |
| `ERR-ORDER-NOT-FOUND` | u102 | No order exists for the given ID |
| `ERR-ORDER-ALREADY-EXISTS` | u103 | Order ID collision (internal guard) |
| `ERR-INVALID-STATUS` | u104 | Current order status does not permit this transition |
| `ERR-ALREADY-REVIEWED` | u105 | Feedback has already been submitted for this order |
| `ERR-SELF-REVIEW` | u106 | Buyer and seller cannot be the same principal |
| `ERR-INVALID-RATING` | u107 | Rating is outside the allowed 1-5 range |
| `ERR-ORDER-NOT-COMPLETE` | u108 | Feedback requires a completed or resolved order |
| `ERR-DISPUTE-EXISTS` | u109 | A dispute is already open on this order |
| `ERR-NO-DISPUTE` | u110 | No dispute record found for this order |
| `ERR-SELLER-SUSPENDED` | u111 | Seller is currently suspended |
| `ERR-INVALID-PARAM` | u112 | A provided parameter value is out of range |
| `ERR-NOT-REGISTERED` | u113 | Caller has not registered as a seller |
| `ERR-ALREADY-REGISTERED` | u114 | Caller is already registered as a seller |

---

## Contract Functions

### Admin

#### `add-moderator`

```clarity
(define-public (add-moderator (moderator principal)))
```

Adds a principal to the moderator whitelist. Only the contract owner may call this function.

| Parameter | Type | Description |
|---|---|---|
| `moderator` | `principal` | Address to grant moderator privileges |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if the caller is not the contract owner.

---

#### `remove-moderator`

```clarity
(define-public (remove-moderator (moderator principal)))
```

Deactivates a moderator entry, revoking dispute resolution privileges. Only the contract owner may call this function.

| Parameter | Type | Description |
|---|---|---|
| `moderator` | `principal` | Address to revoke moderator privileges from |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if the caller is not the contract owner.

---

#### `set-seller-suspended`

```clarity
(define-public (set-seller-suspended (seller principal) (suspended bool)))
```

Manually overrides the suspension status of a registered seller. Available to the contract owner and active moderators. Use this to reinstate a seller who has been auto-suspended or to manually suspend one regardless of score.

| Parameter | Type | Description |
|---|---|---|
| `seller` | `principal` | Target seller address |
| `suspended` | `bool` | `true` to suspend, `false` to reinstate |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if the caller lacks privileges, `ERR-SELLER-NOT-FOUND` if the seller is not registered.

---

### Seller Registration

#### `register-seller`

```clarity
(define-public (register-seller))
```

Registers `tx-sender` as a seller. Initializes all stats to zero, sets an initial trust score of 50 (neutral), and records the current block height as `registered-at`. A principal may only register once.

Returns `(ok true)` on success, `ERR-ALREADY-REGISTERED` if the caller is already registered.

---

### Order Lifecycle

#### `place-order`

```clarity
(define-public (place-order (seller principal)))
```

Called by a buyer to create a new order with the specified seller. The seller must be registered and not suspended. A principal cannot place an order with themselves.

| Parameter | Type | Description |
|---|---|---|
| `seller` | `principal` | Address of the registered seller |

Returns `(ok order-id)` where `order-id` is the newly assigned uint identifier. Returns `ERR-SELF-REVIEW` if buyer equals seller, `ERR-SELLER-NOT-FOUND` if unregistered, `ERR-SELLER-SUSPENDED` if the seller is suspended.

---

#### `mark-shipped`

```clarity
(define-public (mark-shipped (order-id uint)))
```

Called by the seller to record shipment confirmation. The order must be in `PENDING` status. Records the current block height as `shipped-at` and transitions the order to `SHIPPED`.

| Parameter | Type | Description |
|---|---|---|
| `order-id` | `uint` | ID of the order to mark as shipped |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if caller is not the seller, `ERR-ORDER-NOT-FOUND` if the order does not exist, `ERR-INVALID-STATUS` if the order is not pending.

---

#### `confirm-receipt`

```clarity
(define-public (confirm-receipt (order-id uint)))
```

Called by the buyer to confirm receipt of a shipped order. Transitions the order to `COMPLETED`, calculates the fulfillment speed score for this order, and triggers a trust score refresh on the seller.

| Parameter | Type | Description |
|---|---|---|
| `order-id` | `uint` | ID of the order being confirmed |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if caller is not the buyer, `ERR-INVALID-STATUS` if the order is not in `SHIPPED` status.

---

#### `cancel-order`

```clarity
(define-public (cancel-order (order-id uint)))
```

Cancels a pending order. Either the buyer or the seller may cancel. Only orders in `PENDING` status can be cancelled. Increments the seller's `cancelled-orders` counter but does not affect the trust score directly.

| Parameter | Type | Description |
|---|---|---|
| `order-id` | `uint` | ID of the order to cancel |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if caller is neither buyer nor seller, `ERR-INVALID-STATUS` if the order is not pending.

---

### Disputes

#### `raise-dispute`

```clarity
(define-public (raise-dispute (order-id uint) (reason (string-ascii 256))))
```

Opens a dispute on a shipped order. Either the buyer or the seller may raise a dispute. Only one dispute per order is permitted. Increments the seller's `dispute-count` and immediately triggers a trust score refresh.

| Parameter | Type | Description |
|---|---|---|
| `order-id` | `uint` | ID of the disputed order |
| `reason` | `string-ascii 256` | Brief description of the dispute reason |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if caller is not a party to the order, `ERR-INVALID-STATUS` if the order is not shipped, `ERR-DISPUTE-EXISTS` if a dispute is already open.

---

#### `resolve-dispute`

```clarity
(define-public (resolve-dispute (order-id uint) (outcome (string-ascii 64)) (notes (string-ascii 256))))
```

Resolves an open dispute. Only the contract owner or an active moderator may call this function. The order is transitioned to `RESOLVED` and counted as a completed order. If `outcome` is `"buyer-win"`, the seller's `dispute-lost-count` is incremented, incurring an additional trust score penalty. Accepted outcome values are `"seller-win"`, `"buyer-win"`, and `"split"`.

| Parameter | Type | Description |
|---|---|---|
| `order-id` | `uint` | ID of the disputed order |
| `outcome` | `string-ascii 64` | Resolution verdict: `"seller-win"`, `"buyer-win"`, or `"split"` |
| `notes` | `string-ascii 256` | Moderator notes stored on the order record |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if caller lacks moderator privileges, `ERR-INVALID-STATUS` if the order is not disputed, `ERR-NO-DISPUTE` if no dispute record exists.

---

### Feedback

#### `submit-feedback`

```clarity
(define-public (submit-feedback (order-id uint) (rating uint) (comment (string-ascii 512))))
```

Allows the buyer to submit a star rating and optional comment for a completed or resolved order. Only one feedback submission is allowed per order. Updates the seller's cumulative feedback totals and triggers a trust score refresh.

| Parameter | Type | Description |
|---|---|---|
| `order-id` | `uint` | ID of the completed or resolved order |
| `rating` | `uint` | Integer star rating between 1 and 5 (inclusive) |
| `comment` | `string-ascii 512` | Optional text comment (may be empty string) |

Returns `(ok true)` on success, `ERR-NOT-AUTHORIZED` if caller is not the buyer, `ERR-INVALID-RATING` if rating is outside 1-5, `ERR-ORDER-NOT-COMPLETE` if the order is not in a final state, `ERR-ALREADY-REVIEWED` if feedback was already submitted.

---

### Read-Only

#### `get-seller-profile`

```clarity
(define-read-only (get-seller-profile (seller principal)))
```

Returns the full seller profile map entry as an optional tuple, or `none` if the seller is not registered.

---

#### `get-trust-score`

```clarity
(define-read-only (get-trust-score (seller principal)))
```

Returns `(ok uint)` with the seller's current trust score (0-100), or `ERR-SELLER-NOT-FOUND` if the seller is not registered.

---

#### `get-order`

```clarity
(define-read-only (get-order (order-id uint)))
```

Returns the full order record as an optional tuple, or `none` if the order does not exist.

---

#### `get-feedback`

```clarity
(define-read-only (get-feedback (order-id uint)))
```

Returns the feedback entry for the given order as an optional tuple, or `none` if no feedback has been submitted.

---

#### `get-dispute`

```clarity
(define-read-only (get-dispute (order-id uint)))
```

Returns the dispute record for the given order as an optional tuple, or `none` if no dispute was raised.

---

#### `is-seller-trusted`

```clarity
(define-read-only (is-seller-trusted (seller principal)))
```

Returns `(ok true)` if the seller meets all three credibility criteria: not suspended, trust score at or above the suspension threshold (20), and at least 3 completed orders on record. Returns `(ok false)` if any criterion fails, or `ERR-SELLER-NOT-FOUND` if the seller is not registered.

---

#### `get-next-order-id`

```clarity
(define-read-only (get-next-order-id))
```

Returns the next order ID that will be assigned. Useful for off-chain indexers tracking new order events without relying on event emission.

---

#### `preview-trust-score`

```clarity
(define-read-only (preview-trust-score
    (completed-orders   uint)
    (dispute-count      uint)
    (dispute-lost-count uint)
    (total-speed-score  uint)
    (speed-count        uint)
    (total-feedback     uint)
    (feedback-count     uint)))
```

Runs the trust score calculation against arbitrary inputs without touching contract state. Useful for front-ends or off-chain tooling to simulate how a seller's score would change under hypothetical scenarios.

| Parameter | Type | Description |
|---|---|---|
| `completed-orders` | `uint` | Hypothetical completed order count |
| `dispute-count` | `uint` | Hypothetical total disputes raised |
| `dispute-lost-count` | `uint` | Hypothetical disputes resolved against seller |
| `total-speed-score` | `uint` | Cumulative speed score across all scored orders |
| `speed-count` | `uint` | Number of orders with a recorded speed score |
| `total-feedback` | `uint` | Sum of all star ratings received |
| `feedback-count` | `uint` | Number of individual feedback submissions |

Returns a `uint` trust score between 0 and 100.

---

## Installation

### Prerequisites

- [Clarinet](https://github.com/hirosystems/clarinet) v2.x or later
- [Node.js](https://nodejs.org/) v18 or later (optional, for integration tests)
- [Stacks CLI](https://docs.hiro.so/stacks-cli) (for mainnet/testnet deployment)

### Install Clarinet

Using Homebrew on macOS:

```bash
brew install clarinet
```

Or download the latest binary from the [Clarinet releases page](https://github.com/hirosystems/clarinet/releases) and add it to your `PATH`.

Verify installation:

```bash
clarinet --version
```

### Clone and Initialize

```bash
git clone https://github.com/your-org/bazaartrust.git
cd bazaartrust
```

If starting a new Clarinet project from scratch:

```bash
clarinet new bazaartrust
cd bazaartrust
```

Place the contract source file at:

```
contracts/bazaartrust.clar
```

Register it in `Clarinet.toml`:

```toml
[contracts.bazaartrust]
path = "contracts/bazaartrust.clar"
clarity_version = 3
epoch = "3.1"
```

### Check and Test

Validate the contract:

```bash
clarinet check
```

Run the interactive console against a local simulated chain:

```bash
clarinet console
```

Inside the console you can call any function directly:

```clarity
(contract-call? .bazaartrust register-seller)
(contract-call? .bazaartrust get-seller-profile tx-sender)
```

Run the automated test suite (if tests are present in `tests/`):

```bash
clarinet test
```

---

## Deployment

### Testnet

1. Ensure you have a funded testnet wallet. Obtain STX from the [Stacks testnet faucet](https://explorer.hiro.so/sandbox/faucet?chain=testnet).

2. Configure your deployment plan. Clarinet generates one automatically:

```bash
clarinet deployments generate --testnet
```

This creates a file at `deployments/default.testnet-plan.yaml`. Review it before proceeding.

3. Deploy using your testnet account:

```bash
clarinet deployments apply --testnet
```

You will be prompted to sign with your private key or a connected wallet.

4. Verify deployment on the [Hiro Explorer (testnet)](https://explorer.hiro.so/?chain=testnet) by searching for your deployer address.

### Mainnet

1. Ensure your deployer wallet holds sufficient STX to cover transaction fees.

2. Generate the mainnet deployment plan:

```bash
clarinet deployments generate --mainnet
```

3. Review the generated plan at `deployments/default.mainnet-plan.yaml`.

4. Apply the deployment:

```bash
clarinet deployments apply --mainnet
```

Confirm the transaction on the [Hiro Explorer (mainnet)](https://explorer.hiro.so/).

### Post-Deployment Steps

After deployment, perform these initialization steps using the contract owner wallet:

1. Add at least one moderator so disputes can be resolved:

```clarity
(contract-call? 'SP...CONTRACT.bazaartrust add-moderator 'SP...MODERATOR-ADDRESS)
```

2. Verify the contract is queryable:

```clarity
(contract-call? 'SP...CONTRACT.bazaartrust get-next-order-id)
```

3. Confirm that the deploying address is recognized as the contract owner by attempting a moderator add — it should succeed without returning `ERR-NOT-AUTHORIZED`.

---

## License

This project is released under the MIT License. See `LICENSE` for details.
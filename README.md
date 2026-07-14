# MilestoneEscrow

A minimal, security-focused escrow contract for freelance agreements. A client funds an agreement in any ERC20 token, the freelancer delivers, and the contract enforces a strict delivery state machine that decides who gets paid: direct approval, refund, timeout auto-release, or an arbiter split. One contract manages any number of independent agreements.

## State machine

```
Funded --cancel---------> Refunded   (terminal, client aborts before delivery)
Funded --markDelivered--> Delivered --approve-------> Released   (terminal)
                          Delivered --refund--------> Refunded   (terminal)
                          Delivered --autoRelease---> Released   (terminal, after review window)
                          Delivered --raiseDispute--> Disputed
                          Disputed  --resolveDispute-> Resolved  (terminal)
```

Any call that does not match an arrow above reverts with `InvalidState`. Terminal states cannot be left, so funds can never be released, refunded, or resolved twice.

## Functions and roles

| Function | Caller | From state | To state | Effect |
|---|---|---|---|---|
| `createAgreement(freelancer, arbiter, token, amount, reviewWindow)` | client (anyone) | - | Funded | Pulls `amount` via `safeTransferFrom`, returns the agreement id |
| `cancel(id)` | client | Funded | Refunded | Client aborts before delivery and recovers the funds |
| `markDelivered(id)` | freelancer | Funded | Delivered | Records `deliveredAt`, starts the review window |
| `approve(id)` | client | Delivered | Released | Pays the full amount to the freelancer |
| `refund(id)` | client | Delivered | Refunded | Returns the full amount to the client |
| `autoRelease(id)` | anyone | Delivered | Released | Pays the freelancer once `block.timestamp > deliveredAt + reviewWindow` |
| `raiseDispute(id)` | client or freelancer | Delivered | Disputed | Freezes the flow, hands control to the arbiter |
| `resolveDispute(id, freelancerBps)` | arbiter | Disputed | Resolved | Splits the escrow: `freelancerBps` / 10000 to the freelancer, remainder to the client |

## Running

```bash
forge build
forge test
forge test -vvv     # verbose traces
forge coverage
```

## Design notes

- **Checks-Effects-Interactions.** Every fund-moving function sets the terminal state before any token transfer, so even a token that calls back into the contract observes the final state and cannot replay the payout.
- **ReentrancyGuard.** All fund-moving functions are `nonReentrant` as a second, independent layer on top of CEI. The test suite includes a malicious ERC20 whose `transfer` re-enters the escrow; it cannot drain anything.
- **Symmetric liveness.** Auto-release protects the freelancer from a silent client (after the review window anyone can release), and `cancel` protects the client from a freelancer who never delivers (recover funds while still Funded). Neither party can freeze the other's money indefinitely.
- **Fee-on-transfer safe accounting.** Because one contract pools many agreements' balances, `createAgreement` records the amount that *actually arrived* (measured by the balance delta across `safeTransferFrom`), not the requested amount. A fee-on-transfer or rebasing token therefore cannot make one agreement's payout dip into another agreement's escrow.
- **Neutral arbiter.** `createAgreement` rejects an arbiter equal to either party and a freelancer equal to the client, so a dispute cannot be self-resolved.
- **Arbiter split in basis points.** `resolveDispute(id, freelancerBps)` supports any split from 0 (full refund) to 10000 (full payment), enabling partial settlements.
- **Funds conservation invariant.** A fuzz test asserts for every `bps` in [0, 10000] and a wide range of amounts that `freelancerPayout + clientPayout == amount` and no wei is left stuck in the contract.
- **Strict access control.** Custom errors (`NotClient`, `NotFreelancer`, `NotArbiter`, `NotParty`) gate every transition to the exact role allowed to trigger it.

## Stack

Solidity 0.8.26, Foundry, OpenZeppelin (SafeERC20, ReentrancyGuard). 27 tests, all green, including two 1024-run fuzz suites.

> Note: a `reviewWindow` of 0 makes a delivery auto-releasable in the next block, skipping client review. Callers should set a sane window; a marketplace front-end would enforce a minimum.

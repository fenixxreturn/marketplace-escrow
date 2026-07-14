# MilestoneEscrow

A minimal, security-focused escrow contract for freelance agreements. A client funds an agreement in any ERC20 token, the freelancer delivers, and the contract enforces a strict delivery state machine that decides who gets paid: direct approval, refund, timeout auto-release, or an arbiter split. One contract manages any number of independent agreements.

## State machine

```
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
- **Auto-release protects the freelancer.** A client who goes silent after delivery cannot freeze the money forever: after the review window anyone can trigger the release. The client's counterweight is the window itself, during which they can approve, refund, or dispute.
- **Arbiter split in basis points.** `resolveDispute(id, freelancerBps)` supports any split from 0 (full refund) to 10000 (full payment), enabling partial settlements.
- **Funds conservation invariant.** A fuzz test asserts for every `bps` in [0, 10000] and a wide range of amounts that `freelancerPayout + clientPayout == amount` and no wei is left stuck in the contract.
- **Strict access control.** Custom errors (`NotClient`, `NotFreelancer`, `NotArbiter`, `NotParty`) gate every transition to the exact role allowed to trigger it.

## Stack

Solidity 0.8.26, Foundry, OpenZeppelin (SafeERC20, ReentrancyGuard). 21 tests, all green, including two 1024-run fuzz suites.

# Midnight Managed Account

A contract for delegating position management on [Morpho Midnight](https://github.com/morpho-org/midnight) while keeping the positions under the owner's control.

Midnight grants an authorized address full control over the owner's Midnight state, including the ability to withdraw to arbitrary addresses. The owner authorizes MMA on Midnight. MMA restricts what operators can do through owner-configured markets, rate limits and withdrawal destinations. The owner can still act directly on Midnight.

![General scheme](assets/general_scheme.png)

## Roles

- **Owner** holds the Midnight positions and configures markets, exit policies, limits, operators, freezers and the treasury.
- **Operators** manage positions within those rules. They cannot change their own permissions or limits.
- **Freezers** can pause the account or disable individual operators. Only the owner can restore access.
- **Treasury** holds liquid assets and grants MMA an ERC-20 allowance. It defaults to the owner. Revoking the allowance cuts off treasury funding. A rollover is funded by the new loan and remains possible until paused or disabled separately.

The account deploys paused with no operators, permissions or limits configured. During a pause, active operators can only call `repay`, `supplyCollateral` and an explicitly enabled `exitBorrow`. Disabling an operator blocks all their operations, including these three.

## Contracts

| File | Purpose |
|---|---|
| [MidnightManagedAccount.sol](src/MidnightManagedAccount.sol) | Operator actions, treasury funding and Midnight callbacks |
| [MidnightManagedAccountLimits.sol](src/MidnightManagedAccountLimits.sol) | Owner and freezer controls, market and exit policies, refilling limits |
| [LimitKeys.sol](src/LimitKeys.sol) | Derives the `bytes32` keys that identify each limit |

## How to choose an operation

Midnight trades units of face value. A borrower might receive 98 loan tokens now and owe 100 at maturity. Midnight offsets a purchase against existing debt and a sale against existing credit before opening a position on the other side. MMA separates those actions so each has its own policy.

| Intent | Operator call | Required limits |
|---|---|---|
| Open or increase debt | `borrow` | Face units per market, per market and operator, and per loan token across markets. Net proceeds per market and receiver |
| Open or increase credit | `lend` | Assets spent per market, per market and operator, and per loan token across markets |
| Sell existing credit | `exitLend` | Face units per market, per market and operator, and per loan token across markets. Net proceeds per market and receiver |
| Buy back existing debt | `exitBorrow` | Assets spent from the market's shared repayment limit |
| Refinance the full debt | `roll` | Newly issued face units per directed market pair and per loan token across markets |
| Redeem available credit at face value | `withdraw` | Assets per market and receiver |
| Repay debt at face value | `repay` | Assets from the market's shared repayment limit |
| Add collateral | `supplyCollateral` | Assets per market and collateral token |
| Remove collateral | `withdrawCollateral` | Assets per market, collateral token and receiver |

### Opening positions

Use `setMarketConfig(marketId, maxDebt, maxBorrowRate, minLendRate, enabled)` to allow opening positions. Rates are per second, scaled by 1e18. The debt ceiling applies to total outstanding debt after borrowing. The borrowing ceiling uses actual proceeds and the lending floor accounts for pending fees.

**Migration from v0.1.** Close the owner's existing credit with `exitLend` or `withdraw` before borrowing in that market. Close existing debt with `exitBorrow` or `repay` before lending. An order cannot cross zero. The owner must configure secondary exits separately even when borrowing and lending are already enabled.

### Secondary exits

The owner calls `setExitConfig(marketId, minExitLendPrice, exitBorrowEnabled)`. Both permissions default to off and remain independent of market enablement. This lets the owner disable new positions while keeping exits available. Both secondary trades require an unexpired market and a matching offer.

- `exitLend` takes a buy offer and sells at most the owner's current credit after fees and losses. A price of `0.95e18` requires at least 95 loan tokens per 100 units sold, after settlement fees. Zero disables sales. The operator can specify a stricter `minAssetsOut`. Configure `exitLendUnits(id)`, `exitLendUnits(id, operator)`, `tokenExitLendUnits(loanToken)` and `exitLendAssetsOut(id, receiver)`. Borrowing rates and limits do not apply.
- `exitBorrow` takes a sell offer for at most the outstanding debt. The treasury pays at most the lesser of the operator's `maxAssetsIn` and direct repayment at par, including fees. Enable the flag and configure `repayAssets(id)`. Buying back 100 units for 98 tokens consumes 98 of the same budget used by `repay`. Lending yield and lending limits do not apply.

A minimum sale price bounds the discount to face value. It does not track a live market price or guarantee a buyer. Direct `withdraw` depends on available repaid liquidity. Direct `repay` requires treasury funding. Both remain available after maturity subject to their normal permissions.

### Midnight rollovers

Use `roll(fromMarket, offer, ratifierData, toCollateralIndex, maxUnits)` to refinance all outstanding debt into a later, unexpired Midnight market. The source must have exactly one active collateral. Its token must match the selected destination collateral, even if the indices differ. Both markets must use the same loan token. The destination can have existing debt and must have no outstanding credit.

1. Enable the destination with `setMarketConfig`. Review its oracle, collateral parameters, debt ceiling and maximum borrowing rate. The source can be disabled for new positions.
2. Configure `rollUnits(fromId, toId)` to authorize that direction and `tokenRollUnits(loanToken)` to bound aggregate refinancing. Both limits charge the full new face debt and are shared by all operators. A configured route can be used immediately. Remove its limit to revoke it.
3. Supply a buy offer with enough liquidity for the entire repayment. The operator's `maxUnits` caps the additional debt. At a net price of 0.98, refinancing 1,000,000 tokens requires about 1,020,408.16 new units, rounded up to token precision. Size the limits, debt ceiling and collateral accordingly.

MMA calculates the units that yield exactly the source debt after fees and rounding. Midnight sends the proceeds to MMA. In `onSell`, MMA repays the source and moves all its collateral directly into the destination position. Midnight checks destination health before returning. Any failure reverts the entire transaction, including limit consumption.

The rate check covers only the added time. It runs from the source maturity, or from now if the source has matured, to the destination maturity. A roll repays the source at face value, so rolling early pays interest twice for the rest of the source term. Early rolls therefore need a cheaper offer to pass.

The operator cannot choose an external receiver. The roll uses no treasury allowance or ordinary borrow, repay or collateral budgets. It can still execute after source maturity if the debt remains, but unpaid debt is then exposed to liquidation. A roll requires a suitable offer and sufficient collateral.

### Optional Morpho Blue fallback

[BlueFallbackRolling](https://github.com/morpho-org/midnight/blob/719fe585e4a7a70883ef2fe19640db036e487437/src/periphery/blue-fallback-rolling/BlueFallbackRolling.sol) is a separate Midnight periphery contract. The owner authorizes it on **both** Midnight and Blue and uses its `setConfig` to select the markets, execution window, caller incentive and minimum roll amount. Anyone can execute an eligible roll with one matching active collateral. The resulting Blue borrow has a variable rate and may include a caller incentive. MMA's pause and limits do not control this route. Disable the configuration separately to revoke it.

## Rate limits

Each required limit must be configured using `setLimit(key, maxAmount, refillPerSecond)`. A new limit starts full. A zero maximum denies the operation, so receiver-specific keys also act as allowlists. Remaining capacity refills continuously up to the maximum.

```
available = min(balance + refillPerSecond * elapsed, maxAmount)
```

Borrow limits measure gross face units. Repayments, buybacks and rollovers never restore borrowing capacity. Otherwise repeated borrowing and immediate repayment could transfer the discount to a cooperating maker even with zero debt at the end. Separate rollover limits allow refinancing when ordinary borrowing capacity is exhausted.

## Callback safety

MMA records a single-use expectation in transient storage. Treasury-funded `onBuy` and `onRepay` callbacks must match the expected payment kind, market, owner, units and spending cap. The separate `onSell` expectation binds the destination ID, exact proceeds, new units, source market and collateral movement. Only Midnight can invoke these callbacks. Missing, mismatched and repeated callbacks revert.

## Tests

Run `forge test` with the pinned submodules initialized. The [exit tests](test/SecondaryExits.t.sol) and [rollover tests](test/Roll.t.sol) exercise Midnight directly, including partial exits, rounding, callback checks, failed transaction rollback and gross limit accounting.

## Audits

The protocol has not been audited yet. Use at your own risk.

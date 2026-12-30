# What can a fee change actually win?

MIZAN can miss orders even if it knows the entire order in advance. At a fixed pool state, the most ETH the native curve can give a trader may fall short of the cheapest competing route. This module computes that limit, tests a direct-output alternative, and compiles policies for every funded wallet.

This is offline research. It uses Python 3.10+ and the standard library. There is no signer, RPC, Solidity integration or change to the running keeper.

## Reproduce

Run from the repository root.

```sh
python3 -m unittest discover -s research/continuation -t .
python3 -m research.continuation --witness
python3 -m research.continuation
python3 -m research.continuation --direct-margin 0
python3 -m research.continuation --realized-gas
python3 -m research.continuation --direct-margin 0 --realized-gas
python3 -m research.continuation --direct-margin 0 --full > direct.json
```

The full run includes the per-order posts, deltas, resulting wallets, upper bounds and all starting-capital bands. The compiled policies use input caps. The separate `direct_output_by_margin_micros` benchmarks accept any affordable size, so their fill counts can differ. The margin argument adds a trader improvement in USDC micros on top of the mandatory one raw output unit.

## A concrete separation

At block **26616571**, the input proxy is 249.8992 USDC. Rebuild the three rivals from block 26616570. The taker model charges each active venue once and breaks ties in favor of less MIZAN input.

| Full-size quote | ETH output in wei |
|---|---:|
| Best rival route, net of modeled gas | 170630782567479441 |
| MIZAN activation cost | 14237000000000 |
| Minimum gross output to win | 170645019567479442 |
| Maximum native output at 50 pips | 170619798070114358 |
| Direct output | 170645019567479442 |

At the prior reference of $1,464.392312 per ETH the direct trade gains $0.00794526 at execution. The best native action across all eleven cuts and 49,951 fees earns zero by abstaining. See [the executable example](test_replay.py).

### A bound that applies to size-dependent fees

For a parent of size Q and a proposed MIZAN leg x, let R(x) be the maximum net output from routing the residual among the independent rivals. Let B be the greater of zero and R(0). Write c for MIZAN gas in output units. Any winning positive allocation must return at least

$$
m(x)=\max(0,B+c-R(x)+1).
$$

The last unit follows from the tie rule. [ceiling.py](ceiling.py) checks the smallest allowed fee. If its output falls short, that cut is impossible. Otherwise a binary search finds the largest fee that still returns at least m(x). A larger feasible fee weakly reduces the LP payout for fixed input, so this maximizes marked LP gain on that cut.

Take the best of these gains and abstention. The resulting upper bound allows perfect knowledge of the order, unlimited balances, and the power to reject all other positive cuts. Under those relaxations the best cut is attainable. The second bound allows arbitrary nonnegative output and pays exactly m(x). Both bounds apply to **one MIZAN leg per order**, the specified grid, gas and snapshots. They score immediate execution at the same pretrade mark. They do not bound terminal wealth after ETH moves.

### A quote that only sees its own leg

[Indexed](indexed.py) rebuilds the best competing net output B(x) for the offered size x in isolation. It quotes B(x) + c + one raw unit + the configured improvement, provided the payout fits both the marked input and the reserved output token. A parent can be much larger than x. The router alone sees the parent and chooses the split.

This requires a settlement mechanism that can specify token deltas directly. A fee override on the current curve cannot implement the example above. The model assumes the same activation budget for the two mechanisms. It omits the cost and latency of producing and enforcing the direct quote. A one-unit advantage is sensitive to rounding and stale gas.

## Replay results

Using the [40 recorded rival swaps](../../results/unwon_mainnet_opportunity_set.json) at revision `82b8ac0`, the first transaction per distinct block gives 38 rows. Eight initialize the history. This leaves **30 decisions**. Starting capital is $5,200 split equally by value. Both compiled policies use two steps and the same cap choices. The direct quote adds one raw unit.

| Gas seen by taker | Compiled policy | Fills | Execution at prior marks | ETH revaluation | End vs hold |
|---|---|---:|---:|---:|---:|
| Historical median | Native fees | 4 | $0.037223 | $0.212419 | $0.249642 |
| Historical median | Direct output | 22 | $0.430404 | −$0.008357 | $0.422047 |
| Recorded effective gas | Native fees | 4 | $0.037223 | $0.212419 | $0.249642 |
| Recorded effective gas | Direct output | 9 | $0.203340 | $0.077474 | $0.280814 |

| Taker model | Orders with positive fee-only opportunity | Fee-only ceiling | Arbitrary-output ceiling |
|---|---:|---:|---:|
| Historical median | 7 | $0.159841 | $0.727624 |
| Recorded effective gas | 8 | $0.183923 | $0.649616 |

The change in settlement accounts for the difference here. **One-step and two-step decisions coincide at $5,200** for each mechanism in these runs. The symbolic native replay partitions 2,600,000,001 starting balances into 30 final bands. Both horizons give the same terminal token deltas over most of the range. With direct output and the default gas assumption, all balances tie on ending value across horizons. These balances share the same observations and provide no additional independent samples.

**Limits of the evidence.** These are modeled fills on a short, selected tape of swaps won by other pools. The USDC leg is a size proxy. The data do not identify original parent size, competing RFQs, true router ladders or actual inclusion. Every decision refreshes external pool snapshots, including MIZAN depth, independently of the modeled fills. Only the wallet carries forward. Changing starting capital changes available settlement balances while leaving liquidity fixed. The experiment omits the cost of funding or restoring that liquidity, keeper costs, hedges and execution failures. End vs hold values the difference in wallets at the final prior reference. It is a gross comparison.

## How the policy compiler works

1. [amm.py](amm.py) quotes exact inputs in raw units over immutable Q96 pools. Supply a full sorted boundary tape for multiple ranges. The recorded snapshots contain active liquidity alone, so replay assumes a single band. No protocol surcharge or partial fills.
2. [router.py](router.py) builds a suffix dynamic program for rival splits. The cuts are floor(i Q / steps). Successive differences conserve input. Each rival can activate once. The default uses ten intervals and three rival pools. Activation is 85,000 gas per rival and 115,000 for MIZAN.
3. [pricing.py](pricing.py) certifies intervals of integer pips on a single band. Every cut's output decreases weakly with its fee. If the winner at the high endpoint beats all other cuts at the low endpoint under the tie rule, it wins throughout. Otherwise bisect down to single pips as needed. For a fixed allocation vector across all modeled orders, the highest fee leaves the LP weakly more of each asset and requires weakly less collateral. Keep that endpoint. This argument assumes exogenous future pool states. It imposes no monotonicity on the winning allocation.
4. [replay.py](replay.py) commits both sides before revealing the next order. Each post sees only prior-block pool states and eight past samples. It uses their lower median gas and an equal-weight empirical demand distribution, repeated independently over the horizon with the current book frozen. Input caps are $100, $250, $500 and $1,000 converted at the prior v3 1 bp reference. The optional gas stress changes only the taker's routing cost after posting. The next block triggers a fresh solve.
5. [frontier.py](frontier.py) represents continuation value by labels (ETH required, USDC required, gain). A stage has one common action for all hidden outcomes. Equal flows are merged. Recourse can depend on the wallet after the fill. For each observed delta d, translate every future funding vector r into the componentwise maximum of the current reserve and r − d. Add the marked gain of d to its continuation score. Each branch has its own best affordable continuation. To fund them all, take the componentwise maximum of their requirements and sum their probability-weighted scores. Take the union over actions, including idle, and drop dominated labels. Induction from the zero terminal label proves exactness for this finite exogenous model. Integer weights and gains use a common denominator.
6. [sweep.py](sweep.py) avoids enumerating all combinations of continuations. Sweep ETH requirements in batches. Each new label strictly improves its branch's cash staircase on at most one interval. Above the common feasibility threshold, every surviving cash jump strictly increases the sum. Emit only the surviving jumps inside changed intervals. These and only these points improve over both lower ETH and lower cash. Fenwick indexes maintain ranks and sums. For N input labels and K emitted labels, one intersection takes O((N + K) log(N + 1)) time. Each inserted jump is deleted at most once. K and the number of future labels can still grow rapidly. The stress test has 128 binary branches and 4,225 surviving labels.
7. [capital.py](capital.py) propagates a whole ray of starting wallets. For integer k micro-USDC per side, start with floor(k × 10¹⁸ / initial mark) wei and k cash. On an interval with constant accumulated token changes, each label becomes affordable at one integer threshold by ceiling division. A tie-priority digit preserves action switches at equal scores. Split there, apply the revealed order, then merge adjacent ranges with identical wallet changes and statistics. This covers every two-microdollar increment up to the chosen capital limit.

### Why a loss can be optimal

In the synthetic example ETH stays at $1,000. A $999 bid fills one quarter of the time. A $1,001 bid always fills. At the next stage a $1,006 buyer appears half the time. Starting with cash alone, the low bid earns ¼ × (1 + 3) = $1 in expectation. The high bid loses $1 immediately and unlocks $3 of expected resale edge, for $2 total. Starting with one ETH already available, the low bid wins. The program can also invert the frontier for the minimum wallets meeting any expected-gain threshold via `Policy.minimum`.

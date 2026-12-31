"""Ex-post certification of selected full inputs. No scoring labels enter the quote."""
from itertools import groupby

from ..activation.offer import cost
from ..continuation.amm import NoLiquidity
from ..lot.quote import rival_clock
from ..native_grid.replay import sample, WARMUP
from ..realized.replay import run
from .policy import CoalitionEngine, network


def audit(rows, n, saved):
    blocks = [next(group) for _,group in groupby(sorted(rows,key=lambda r:(r["blk"],r["tx_index"])),
                                                  key=lambda r:r["blk"])]
    engine = CoalitionEngine()
    local = []
    def advance(offer, down, fill, nxt):
        local.append(offer)
        engine.advance(offer, down, fill, nxt)
    replay = run(rows,n,False,arms=("cycle",),clock=rival_clock,wrap=engine.post,
                 factory=engine.mint,gate=engine.gate,advance=advance)
    assert replay["metrics"]["cycle"] == saved["after"]
    facts = []
    for src, q, row in zip(blocks[WARMUP:], local, replay["ledger"], strict=True):
        trace = row.get("pricing",{}).get("cycle",{})
        if trace.get("rule") != "coalition":
            continue
        x = row["input_raw"]
        a = row["cycle"]
        order = sample(src)
        d = order.buy
        if max(a["fill"]) != x:
            facts.append(dict(block=src["blk"],full=False))
            continue
        y = -min(a["fill"])
        market = q.live.original.market
        graph = network(market.rivals,d,True)
        maker = cost(order.gas_wei,115000,market.mark,d)
        rival = cost(order.gas_wei,85000,market.mark,d)
        best = 0
        ceiling = graph.certify(x)
        assert ceiling == trace["bound"]
        for i in range(1,n):
            part = x*i//n
            fee = q.quote(d,part)
            try:
                pay = q.position.pool.swap(part,fee,d)[0]
            except NoLiquidity:
                continue
            residual = graph.certify(x-part)
            assert residual is not None
            best = max(best,pay+residual-maker-rival)
        pure = max(0,ceiling-rival)
        facts.append(dict(block=src["blk"], full=True, input=x, output=y, output_asset="USDC" if d else "ETH",
                          price_wei=order.gas_wei, maker_cost=maker, rival_cost=rival,
                          full_net=y-maker,pure_cap=pure,mixed_cap=best,
                          margin=y-maker-max(pure,best), prior_wins=trace["prior_wins"], wins=trace["wins"]))
    return facts

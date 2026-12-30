import random
import unittest
from fractions import Fraction
from functools import cache
from itertools import product

from .frontier import Action, Flow, Stage, USD, WEI, ZERO, compile_policy, witness


def bellman(stages, mark):
    """Direct recursion on balances, without labels or merged outcomes."""
    @cache
    def solve(t, eth, cash):
        if t == len(stages):
            return "idle", 0, 0
        stage = stages[t]
        best = ("idle", 0, solve(t + 1, eth, cash)[2])
        for a in stage.actions:
            if eth < a.reserve.eth or cash < a.reserve.cash:
                continue
            now = later = 0
            for weight, (de, dc) in zip(stage.weights, a.flows):
                if eth + de < 0 or cash + dc < 0:
                    break
                prob = Fraction(weight, sum(stage.weights))
                now += prob * (Fraction(de * mark, WEI) + dc) / USD
                later += prob * solve(t + 1, eth + de, cash + dc)[2]
            else:
                if now + later > best[2]:
                    best = a.name, now, now + later
        return best
    return solve


class TestFrontier(unittest.TestCase):
    def test_all_balances_against_bellman(self):
        rng = random.Random(802)
        unit = 10**9

        def draw(low):
            return Flow(unit * rng.randint(low, 2), rng.randint(low, 2))

        def market():
            weights = tuple(rng.randint(1, 5) for _ in range(rng.randint(1, 3)))
            return Stage(weights, tuple(
                Action(name, tuple(draw(-2) for _ in weights), draw(0))
                for name in "abc"))

        # At most two units spent or reserved per asset per stage. Six
        # covers every minimal starting balance for this three-stage market.
        wallets = [Flow(i * unit, j) for i, j in product(range(7), repeat=2)]
        for trial in range(32):
            stages = tuple(market() for _ in range(3))
            mark = rng.randint(500 * USD, 1500 * USD)
            solve = bellman(stages, mark)
            policy = compile_policy(stages, mark)
            for t in range(4):
                with self.subTest(trial=trial, stage=t):
                    values = {}
                    for w in wallets:
                        result = solve(t, *w)
                        values[w] = result[2]
                        self.assertEqual(policy.value(w, t), result[2])
                        if t < 3:
                            self.assertEqual(policy.choose(w, t), result)
                    for target in set(values.values()):
                        feasible = [w for w in wallets if values[w] >= target]
                        minimal = tuple(w for w in feasible if not any(
                            v != w and v.eth <= w.eth and v.cash <= w.cash
                            for v in feasible))
                        self.assertEqual(policy.minimum(target, t), minimal)

    def test_negative_immediate_gain_unlocks_sale(self):
        p = witness()
        high, low = Flow(0, 1001 * USD), Flow(0, 999 * USD)
        self.assertEqual(p.choose(high), ("bid-1001", -1, 2))
        self.assertEqual(p.choose(low), ("bid-999", Fraction(1, 4), 1))
        self.assertEqual(p.value(Flow(0, high.cash - 1)), 1)
        self.assertEqual(p.minimum(2), (high, Flow(WEI, 0)))
        self.assertEqual(p.minimum(3, 1), (Flow(WEI, 0),))
        self.assertEqual(p.minimum(Fraction(13, 4)), (Flow(WEI, low.cash),))
        self.assertEqual(p.minimum(4), ())
        self.assertEqual(p.minimum(0), (ZERO,))

    def test_hidden_order_requires_one_quote(self):
        gain = Flow(0, USD)
        quotes = (Action("a", (gain, ZERO)), Action("b", (ZERO, gain)))
        hidden = compile_policy([Stage((1, 1), quotes)], USD)
        self.assertEqual(hidden.choose(ZERO), ("a", Fraction(1, 2), Fraction(1, 2)))
        for i in range(2):
            known = tuple(Action(a.name, (a.flows[i],)) for a in quotes)
            p = compile_policy([Stage((1,), known)], USD)
            self.assertEqual(p.choose(ZERO), ("ab"[i], 1, 1))

    def test_collateral_and_rare_loss(self):
        a = Action("quote", (Flow(0, USD), Flow(-2, 0)), Flow(1, 5))
        p = compile_policy([Stage((999, 1), (a,))], USD)
        self.assertEqual(p.minimum(Fraction(1, 2)), (Flow(2, 5),))
        for wallet in (Flow(1, 5), Flow(2, 4)):
            self.assertEqual(p.choose(wallet), ("idle", 0, 0))

    def test_terminal_and_ties(self):
        p = compile_policy([Stage((1,), (Action("flat", (ZERO,)),))], USD)
        self.assertEqual(p.choose(ZERO), ("idle", 0, 0))
        self.assertEqual(p.value(ZERO, 1), 0)
        with self.assertRaises(IndexError):
            p.choose(ZERO, 1)
        with self.assertRaises(ValueError):
            p.value(Flow(-1, 0))
        with self.assertRaises(ValueError):
            Stage((1, 1), (Action("short", (ZERO,)),))

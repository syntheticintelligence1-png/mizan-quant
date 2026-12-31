import random
import unittest

from .capital import Band, execute, lock
from .frontier import Action, Flow, Stage, WEI, ZERO, compile_policy


class TestCapital(unittest.TestCase):
    def test_preferred_tie_can_activate_later(self):
        gain = (Flow(0, 1),)
        stage = Stage((1,), (Action("first", gain, Flow(0, 5)), Action("second", gain)))
        p = compile_policy([stage], WEI)
        self.assertEqual(len(p.fronts[0]), 1)
        self.assertEqual(list(p.capital_path(WEI, ZERO, 0, 8)),
                         [(0, 5, "second"), (5, 8, "first")])

    def test_symbolic_matches_independent_wallet_paths(self):
        rng = random.Random(3901)

        def flow():
            return Flow(rng.randrange(-9, 10), rng.randrange(-9, 10))

        for _ in range(10):
            mark = rng.randrange(WEI // 2, 3 * WEI)
            paths = (Band(0, 80),)
            start = [Flow(i * WEI // mark, i) for i in range(80)]
            w = start.copy()
            for _ in range(6):
                a = tuple(Action(str(k), (flow(), flow())) for k in range(4))
                s = Stage((2, 1), a)
                p = compile_policy([s, s], mark)
                locked = lock(p, 0, paths, mark)
                j = rng.randrange(2)
                fills = {"idle": ZERO, **{x.name: x.flows[j] for x in a}}
                names = [p.choose(v).name for v in w]
                self.assertEqual([n for lo, hi, n, _ in locked for _ in range(lo, hi)], names)
                paths = execute(locked, fills.__getitem__, mark)
                w = [v.after(fills[name]) for v, name in zip(w, names)]
                self.assertEqual([start[k].after(b.delta)
                                  for b in paths for k in range(b.start, b.stop)], w)

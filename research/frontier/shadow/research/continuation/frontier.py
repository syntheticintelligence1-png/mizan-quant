"""Exact ex-ante quoting and contingent inventory funding, in raw token units."""
from collections import Counter
from dataclasses import dataclass
from fractions import Fraction
from typing import NamedTuple

from .sweep import Label, intersect, pareto

WEI = 10**18
USD = 10**6


class Flow(NamedTuple):
    eth: int
    cash: int

    def gain(self, mark):
        """USDC micros times WEI, with mark in USDC micros per ETH."""
        return self.eth * mark + self.cash * WEI

    def after(self, change):
        return Flow(self.eth + change.eth, self.cash + change.cash)

    def funds(self, requirement):
        return self.eth >= requirement.eth and self.cash >= requirement.cash


ZERO = Flow(0, 0)


def _check(flow, balance=False):
    if not isinstance(flow, Flow) or any(type(v) is not int for v in flow):
        raise ValueError("expected an integer Flow")
    if balance and not flow.funds(ZERO):
        raise ValueError("negative balance")


@dataclass(frozen=True, slots=True)
class Action:
    name: str
    flows: tuple[Flow, ...]
    reserve: Flow = ZERO

    def __post_init__(self):
        if not isinstance(self.name, str) or not self.name or self.name == "idle":
            raise ValueError("expected a unique name other than idle")
        _check(self.reserve, True)
        if type(self.flows) is not tuple:
            raise ValueError("flows must be a tuple")
        for d in self.flows:
            _check(d)

    def branches(self, weights):
        masses = Counter()
        for d, w in zip(self.flows, weights, strict=True):
            masses[d] += w
        return masses.items()


@dataclass(frozen=True, slots=True)
class Stage:
    """One common action across all hidden orders. Idle is always available."""
    weights: tuple[int, ...]
    actions: tuple[Action, ...]

    def __post_init__(self):
        if (type(self.weights) is not tuple or not self.weights or
                any(type(w) is not int or w < 1 for w in self.weights)):
            raise ValueError("need positive integer masses")
        if type(self.actions) is not tuple or any(
                not isinstance(a, Action) or len(a.flows) != len(self.weights)
                for a in self.actions):
            raise ValueError("one flow per hidden outcome required")
        if len({a.name for a in self.actions}) != len(self.actions):
            raise ValueError("duplicate action name")


class Decision(NamedTuple):
    name: str
    immediate_usd: Fraction
    total_usd: Fraction


def _backward(stage, future, denom, mark):
    mass = sum(stage.weights)
    # Encode action priority in the least significant digit. A preferred
    # equal-value quote may become feasible at a later capital threshold.
    # Keep those switches for the symbolic replay, strip them for recourse.
    radix = 1 + len(stage.actions)
    labels = [Label(p.eth, p.cash, p.score * mass * radix) for p in future]
    for i, action in enumerate(stage.actions, 1):
        branches = []
        for d, w in action.branches(stage.weights):
            gain = denom * d.gain(mark)
            branches.append(tuple(
                Label(max(action.reserve.eth, p.eth - d.eth),
                      max(action.reserve.cash, p.cash - d.cash),
                      w * (gain + p.score))
                for p in future))
        labels.extend(Label(p.eth, p.cash, p.score * radix - i)
                      for p in intersect(branches))
    ranked = pareto(labels)
    front = pareto(Label(p.eth, p.cash, -(-p.score // radix)) for p in ranked)
    return front, ranked


def _score(front, wallet):
    return max(p.score for p in front if wallet.funds(p))


@dataclass(frozen=True, slots=True)
class Policy:
    stages: tuple[Stage, ...]
    mark: int
    fronts: tuple[tuple[Label, ...], ...]
    denominators: tuple[int, ...]
    ranked: tuple[tuple[Label, ...], ...]

    def capital_path(self, initial_mark, offset, start, stop, t=0):
        """Optimal posts on [start,stop) for every initial per-side micro.

        The wallet is (floor(k * WEI / initial_mark), k) plus signed offset.
        Output is a partition of half-open integer intervals with one action.
        """
        _check(offset)
        if not 0 <= t < len(self.stages):
            raise IndexError(t)
        if (any(type(x) is not int for x in (initial_mark, start, stop)) or
                initial_mark <= 0 or not 0 <= start < stop):
            raise ValueError("invalid capital interval or starting mark")
        _check(Flow(start * WEI // initial_mark, start).after(offset), True)
        actions = self.stages[t].actions
        radix = 1 + len(actions)
        events = {}
        for p in self.ranked[t]:
            k = max(start, p.cash - offset.cash,
                    -((offset.eth - p.eth) * initial_mark // WEI))
            if k < stop and (k not in events or p.score > events[k]):
                events[k] = p.score
        best = -1
        current, lo = None, start
        for k, score in sorted(events.items()):
            if score <= best:
                continue
            best = score
            i = (-score) % radix
            name = actions[i - 1].name if i else "idle"
            if current is not None and current != name:
                yield lo, k, current
                lo = k
            current = name
        yield lo, stop, current

    def value(self, wallet, t=0):
        """Maximum expected gain in dollars, over holding this wallet."""
        _check(wallet, True)
        if not 0 <= t <= len(self.stages):
            raise IndexError(t)
        return Fraction(_score(self.fronts[t], wallet), WEI * USD * self.denominators[t])

    def choose(self, wallet, t=0):
        """Recover an optimal action with no access to the coming order."""
        _check(wallet, True)
        if not 0 <= t < len(self.stages):
            raise IndexError(t)
        stage, future = self.stages[t], self.fronts[t + 1]
        scale = self.denominators[t + 1]
        denom = WEI * USD * self.denominators[t]
        name = "idle"
        best = _score(future, wallet) * sum(stage.weights)
        immediate = 0
        # Ties favor idle, then the first equally good posted schedule.
        for a in stage.actions:
            if not wallet.funds(a.reserve):
                continue
            now = later = 0
            for d, w in a.branches(stage.weights):
                after = wallet.after(d)
                if not after.funds(ZERO):
                    break
                now += w * d.gain(self.mark) * scale
                later += w * _score(future, after)
            else:
                if now + later > best:
                    name, best, immediate = a.name, now + later, now
        if best != _score(self.fronts[t], wallet):
            raise ArithmeticError("action and compiled frontier disagree")
        return Decision(name, Fraction(immediate, denom), Fraction(best, denom))

    def minimum(self, target_usd, t=0):
        """All Pareto-minimal wallets meeting an expected gain target."""
        if not 0 <= t <= len(self.stages):
            raise IndexError(t)
        target = Fraction(target_usd) * WEI * USD * self.denominators[t]
        points = pareto(Label(p.eth, p.cash, 0) for p in self.fronts[t] if p.score >= target)
        return tuple(Flow(p.eth, p.cash) for p in points)


def compile_policy(stages, mark):
    """Compile every solvent starting balance without a capital grid."""
    stages = tuple(stages)
    if type(mark) is not int or mark <= 0 or any(not isinstance(s, Stage) for s in stages):
        raise ValueError("need positive integer mark and valid stages")
    fronts = [(Label(0, 0, 0),)]
    denoms = [1]
    ranked = []
    for s in reversed(stages):
        front, choices = _backward(s, fronts[-1], denoms[-1], mark)
        fronts.append(front)
        ranked.append(choices)
        denoms.append(denoms[-1] * sum(s.weights))
    return Policy(stages, mark, tuple(reversed(fronts)), tuple(reversed(denoms)),
                  tuple(reversed(ranked)))


def witness():
    buy_low = Action("bid-999", (Flow(WEI, -999 * USD), ZERO))
    buy_high = Action("bid-1001", (Flow(WEI, -1001 * USD),) * 2)
    sell = Action("ask-1006", (Flow(-WEI, 1006 * USD), ZERO))
    return compile_policy((Stage((1, 3), (buy_low, buy_high)),
                           Stage((1, 1), (sell,))), 1000 * USD)

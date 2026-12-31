"""Post-selection diagnostics. No parent data or router score enters Lot.solve."""
from ..activation.offer import Tariff
from ..continuation.amm import NoLiquidity


def ranking(offer, down, ladder, chosen):
    """Compare fixed-state auction scores of all cuts and certify local translation."""
    outside = max(0, ladder.routes[0].net or 0)
    prior = Tariff(offer.original, offer.bid, offer.ask)
    old = new = (outside, 0)
    group = []
    for cut in ladder.routes:
        if not cut.x or cut.net is None:
            continue
        try:
            fee = prior.quote(down, cut.x)
            gross = prior.position.pool.swap(cut.x, fee, down)[0]
            trace = offer.audit(down, cut.x)
            paid = offer.position.pool.swap(cut.x, trace["new_fee"], down)[0]
        except NoLiquidity:
            continue
        base = gross + cut.net - ladder.cost
        score = paid + cut.net - ladder.cost
        old = max(old, (base, -cut.x))
        new = max(new, (score, -cut.x))
        if trace["rule"] != "lot":
            continue
        toll, error = trace["toll_raw"], trace["error"]
        if score != base - toll + error or error < 0:
            raise ArithmeticError("score identity")
        if trace.get("pip_step") is not None and error >= trace["pip_step"]:
            raise ArithmeticError("translation error")
        group.append(dict(x=cut.x, prior=base, score=score, toll=toll, error=error))
    if -new[1] != chosen:
        raise ArithmeticError("router mismatch")
    if len({g["toll"] for g in group}) > 1:
        raise ArithmeticError("charge varied by probe")
    result = dict(outside=outside, activation_choice=-old[1], lot_choice=chosen,
                  margin=new[0] - outside, translated=group)
    if group:
        leader = max(group, key=lambda g: (g["prior"], -g["x"]))
        # Integer gap after accounting for asymmetric rounding and smaller-input ties.
        gaps = [leader["prior"] - g["prior"] + leader["error"] - g["error"]
                - int(g["x"] < leader["x"]) for g in group if g["x"] != leader["x"]]
        result.update(local_leader=leader["x"], retention_slack=min(gaps, default=None),
                      local_preserved=all(v >= 0 for v in gaps))
    return result

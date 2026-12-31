from statistics import median_low


def clearing_budget(rows):
    """Protect solo wins. For optional split demand minimize absolute mispricing.
    One vote per gas price, using the worst surviving grid slack.
    """
    solo, paired = [], {}
    for r in rows:
        s = r["slack"]
        if s < 0:
            continue
        if r["multiple"] == 1:
            solo.append(s)
        else:
            g = r["gas"]
            paired[g] = min(s, paired.get(g, s))
    if paired:
        solo.append(median_low(paired.values()))
    return min((1<<64)-1, min(solo, default=0))

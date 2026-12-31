"""Minimum integral one-step depth with a strict price limit."""
Q = 1 << 96
PIP = 10**6


def ceiling(a,b):
    return (a+b-1)//b


def minimum(s,edge,cap,x,f,y):
    """Least L passing y at fee f, or None. The goal is a positive raw output.
    Restrict to direct sqrt-price arithmetic (no uint256 reciprocal fallback).
    """
    if not (all(type(v) is int for v in (s,edge,cap,x,f,y))
            and 0 < min(s,edge) < max(s,edge) < 1<<160
            and 0 < cap < 1<<128 and 0 < min(x,y) <= max(x,y) < 1<<127
            and 0 <= f < PIP):
        raise ValueError('one positive interior step required')
    n = x*(PIP-f)//PIP
    down = s>edge
    if down and n*s+cap*Q >= 1<<256:
        raise OverflowError('reciprocal fallback outside model')
    den = n*s*s-y*Q*Q if down else n*Q*Q-y*s*s
    if den <= 0:
        return None
    # Continuous output is an upper bound. Exclude limit equality.
    first = n*s*edge//(Q*(s-edge))+1 if down else n*Q//(edge-s)+1
    l = max(first,ceiling(y*n*s*Q,den))
    while l<=cap:
        d = n*s*s//(l*Q+n*s) if down else n*Q//l
        if not d:
            return None
        need = ceiling(y*Q,d) if down else ceiling(y*s*(s+d),Q*d)
        if need<=l:
            return l
        # d cannot increase. Every integer in [l,need) fails.
        l = need
    return None

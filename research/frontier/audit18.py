"""Reconstruct cash flows from raw token deltas. Unadjusted policies remain in the comparison."""
from pathlib import Path
from statistics import median_low
from fractions import Fraction
import json
from audit16 import lines, read, gas, D
from stream_matrix import budget
from research.native_grid.inverse import floor_fee


def check_floors(tape):
    issues=[]
    for r in tape['new_ledger']:
        c,a=r['cycle'],r['anchors']
        if c['fee'] is None:
            continue
        lower=floor_fee(c['start_sqrt'],c['fill'][0]>0,a['oracle'],a['median'])
        if c['fee']<lower:
            issues.append(dict(block=r['block'],fee=c['fee'],minimum=lower))
    return issues


def calculate(tape,arm,setup):
    ledger=tape['new_ledger']
    e0,u0=tape['initial']['eth'],tape['initial']['cash']
    e,u=e0,u0
    mark=volume=fills=0
    inventory=Fraction()
    calls=[]
    for r in ledger:
        c=r['cycle']
        if c['mint']:
            calls.append(r)
        fills+=int(c['fee'] is not None)
        volume+=abs(c['fill'][1])
        mark+=c['delta'][0]*r['p60_micro']+c['delta'][1]*10**18
        e+=c['delta'][0]+c['roll'][0]
        u+=c['delta'][1]+c['roll'][1]
        assert [e,u]==c['wallet'] and min(e,u)>=0
        px=r['reference_micro']
        inventory+=abs(Fraction(100*e*px,e*px+u*10**18)-50)
    end=(e-e0)*px+(u-u0)*10**18
    calls.append(next((row for row in ledger if row["cycle"].get("closed")), r))
    assert arm['calls']==[[r['block'],r['taker_wei'],r['reference_micro']] for r in calls]
    assert arm['funding']==budget(ledger,[e0,u0])
    report=arm['report']
    mean=inventory/len(ledger)
    assert report['inventory']==f"{D(mean.numerator)/mean.denominator:.9f}"
    units=list(map(gas,report['detail']))
    assert fills==report['fills'] and sum(units)==report['gas']
    result={}
    for mode,prices in [('historical',[r['taker_wei'] for r in calls]),
                        ('lagged',[r['lagged_wei'] for r in calls]),
                        ('median',[median_low(r['taker_wei'] for r in ledger)]*len(calls))]:
        weights=[p*r['reference_micro'] for p,r in zip(prices,calls,strict=True)]
        operating=sum(g*w for g,w in zip(units,weights,strict=True))
        for fresh in (False,True):
            extra=setup if fresh else 0
            bill=operating+extra*weights[0]
            vals=dict(net=D(mark-bill)/10**24,bps=D(mark-bill)/D(volume*10**14),
                      end=D(end-bill)/10**24,cost=D(bill)/10**24)
            if mode=='historical' and not fresh:
                assert all(D(report[k])==v for k,v in vals.items())
            result[mode+('_fresh' if fresh else '')]=dict(gas=sum(units)+extra,
                **{k:str(v) for k,v in vals.items()})
    return result

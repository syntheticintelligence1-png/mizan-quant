"""Reprice every partial buyback, including inactive certificates, from the same starting wallets."""
from dataclasses import replace
from pathlib import Path
import json
import re
from arc_run import Compiler, charge, measure, won, dataset, Arc, Integral, Curve, dual, Virtual, replay


def measured(path,tag):
    body=Path('../logs/'+path+'.log').read_text()
    assert '0 failed' in body and '[FAIL' not in body
    return max(map(int,re.findall(r'^  '+tag+r': (\d+)$',body,re.M)))


def stress(rows,n,bill):
    compiler=Compiler(True,lambda q,t:charge(q,t,1154))
    state=Arc(compiler)
    opened=False
    def transform(q,h):
        nonlocal opened
        p=Integral(dual(q),None)
        if not opened and state.certs:
            p=Curve(p.source,0,None)
            p.strike=state.certs[0]["f"]
            if state.certs[0].get("mode")=="limit":
                p=state.posted
        opened=True
        if state.records and not any(p.position.growth) and p.position.pool.sqrt==state.records[-1]["root"]:
            p=Virtual(p.source,state.records[-1],None)
        return p
    def meter(q,d,b,wei):
        live=measure(1154,3500 if not d and isinstance(q,Virtual) else 0)(q,d,b,wei)
        lot=-q.live.original.cycle.eth
        if not d or lot<=0:
            return live
        taxed=measure(1154,bill)(q,d,b,wei)
        return replace(live,routes=tuple(v if 0<u.x<lot else u
                       for u,v in zip(live.routes,taxed.routes,strict=True)))
    return replay(rows,n,transform=transform,meter=meter,renewal=state,placement=state.place)


if __name__=='__main__':
    bill=measured('kernels21','area')+measured('kernels21','repair')
    print('partial charge',bill)
    for n in (10,20,50):
        for name,rows in [('won',won()),('unwon',dataset()),('joined',won()+dataset())]:
            start=json.loads(Path(f'evidence/arc{n}-{name}.json').read_text())
            r=json.loads(json.dumps(stress(rows,n,bill)))
            assert r["new_ledger"]==start["new_ledger"]
            print(n,name,r["new_ledger"]==start["new_ledger"],r['after']['trade_markout_usd'],
                  r['after']['end_minus_hodl_usd'],flush=True)

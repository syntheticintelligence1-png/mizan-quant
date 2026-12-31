"""Cold manager calls in independent tests, prefix in setUp, no RPC or signer."""
import os, subprocess, re, json
from pathlib import Path
from decimal import Decimal as D, getcontext
getcontext().prec=60

def measure(name,fast,index,project="."):
    env=dict(os.environ,CELL_FAST=str(fast).lower(),CELL_INDEX=str(index),
             CELL_FIXTURE=f'./fixtures/{name}.bin')
    result=subprocess.run(['bash','local.sh',project,'--match-test','test_Operation'],
                           capture_output=True,text=True,env=env)
    if result.returncode or '[PASS] test_Operation()' not in result.stdout:
        raise RuntimeError((name,fast,index,result.stdout,result.stderr))
    g={k:int(v) for k,v in re.findall(r'^  (call|data|refund): (\d+)$',result.stdout,re.M)}
    g['gross']=g['call']+21000+g['data']
    g['billed']=g['gross']-min(g['gross']//5,g['refund'])
    return g

def score(case,gas):
    summary=case['summary']
    ex=summary['exact']
    cost=sum(g['billed']*wei*px for g,(_,wei,px) in zip(gas,case['calls'],strict=True))
    assert ex['denominator']==10**24
    net=D(ex['markout']-cost)/D(10**24)
    end=D(ex['end']-cost)/D(10**24)
    return dict(gas=sum(g['billed'] for g in gas),cost=str(D(cost)/D(10**24)),
                net=str(net),bps=str(net*10**10/D(ex['volume_micro'])),end=str(end),
                inventory=summary['mean_abs_inventory_error_pp'],fills=summary['fills'],detail=gas)

if __name__=='__main__':
    cases=json.loads(Path('cases.json').read_text())
    all_results={}
    for key,case in cases.items():
        all_results[key]={}
        for fast in (False,True):
            if key.endswith('old') and fast: continue
            m=[measure(key,fast,i) for i in range(len(case['calls']))]
            scoreline=score(case,m)
            all_results[key]['cell' if fast else 'legacy']=scoreline
            print(key,fast,scoreline['gas'],*[f"{D(scoreline[x]):.9f}" for x in ('cost','net','bps','end')],flush=True)
        Path('measurements.json').write_text(json.dumps(all_results,indent=2)+'\n')
    for key,pair in all_results.items():
        if 'cell' not in pair: continue
        for prev in (pair['legacy'],all_results[key.replace('new','old')]['legacy']):
            assert all(D(pair['cell'][k])>D(prev[k]) for k in ('net','bps','end'))

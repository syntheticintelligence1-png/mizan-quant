"""Paired timing, funding and per-call cashflow audit for Arc."""
from pathlib import Path
import json
from audit19 import calculate, creation, read, D, timed, check_floors, lines


def analyze():
    results={}
    reference=read('prism-audit.json')
    base=read('prism.json')
    data=read('arc.json')
    gas=2751  # offline reference, rechecked by stress_arc.py
    assert len(data)==9 and data.keys()==reference.keys()==base.keys()
    for key,arms in data.items():
        cur=arms['arc']
        control=base[key]['prism']
        assert cur['calls']==control['calls']
        p=read('shadow/evidence/arc'+key+'.json')
        q=read('shadow/evidence/prism'+key+'.json')
        assert p['initial']==q['initial'] and p['repair_gas']>=gas
        assert not check_floors(p)
        for a,b in zip(p['new_ledger'],q['new_ledger'],strict=True):
            assert all(a[k]==b[k] for k in ('block','tx','tx_index','anchors','lagged_wei','reference_micro',
                                            'input_raw','taker_wei','side','p60_micro'))
            assert a['cycle']['mint']==b['cycle']['mint']
            assert a['cycle']['fill'][1 if a['side']=='SELL_ETH' else 0]==b['cycle']['fill'][1 if b['side']=='SELL_ETH' else 0]
            if a['cycle'].get('closed'):
                assert a['cycle']['fill']==[0,0] and not a['cycle']['mint']
        stats=calculate(p,cur,creation)
        before=calculate(q,control,creation)
        assert reference[key]['stats']==before
        assert cur['report']['fills']==control['report']['fills']
        old=dict(reference[key]['controls'],prism=before)
        beats={name:{mode:all(D(stats[mode][k])>D(value[k]) for k in ('net','bps','end'))
                     for mode,value in modes.items()} for name,modes in old.items()}
        assert all(beats['prism'].values()) and (key.endswith('-joined') or beats['bargain']['historical'])
        new=stats['historical_fresh']
        prev=before['historical_fresh']
        diff={k:str(D(new[k])-D(prev[k])) for k in ('net','bps','end')}
        results[key]=dict(stats=stats,controls=old,beats=beats,difference=diff)
        if p['recast']:
            late=timed(p,cur,p['new_ledger'][-1]['block'])
            results[key]['late']=late
            assert all(D(late[k][m])>D(reference[key]['late'][k][m]) for k in late for m in ('net','bps','end'))
            assert cur['report']['detail'][1]['billed']*cur['calls'][1][1]*cur['calls'][1][2]<=p['recast'][0]['earned']*10**18
        if key.startswith('10-'):
            for name,z in [('prism',control),('arc',cur)]:
                a=z['funding'][0]
                print(name,'mint',D(a['mint'][0]*a['price']+a['mint'][1]*10**18)/D(10**24))
        print(key,new['gas'],*(f"{D(new[k]):.9f}" for k in ('net','bps','end')),cur['report']['inventory'],
              'Stream',beats['stream']['historical_fresh'],'lagged',beats['stream']['lagged_fresh'])
    Path('arc-audit.json').write_text(json.dumps(results,indent=2)+'\n')

if __name__=='__main__':
    analyze()

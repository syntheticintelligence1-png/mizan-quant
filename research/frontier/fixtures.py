"""Export only the funded transactions, with the expected exit at each post."""
import json, sys
from pathlib import Path

def encode(root,size,lo,hi,mode,ask):
    if any(type(v) is not int for v in (root,size,lo,hi,mode)) or type(ask) is not bool:
        raise TypeError("integer fields and boolean side required")
    if not (0<root<2**112 and 0<size<2**80 and -887272<=lo<hi<=887272 and
            0<hi-lo<2**15 and 0<=mode<2**24):
        raise ValueError("use updateDualBook")
    return root | size<<112 | (lo%2**24)<<192 | mode<<216 | int(ask)<<240 | (hi-lo)<<241

def export(data,name,policies=('old','new')):
    from research.native_grid.centered import align, sqrt_at_tick
    cases={}
    for policy in policies:
        ledger=data[policy+'_ledger']
        summary=data['before' if policy=='old' else 'after']
        steps=[]
        calls=[]
        for r in ledger:
            a=r['cycle']
            if not a['mint'] and a['fee'] is None:
                continue
            w=lo=hi=size=0
            root=a['start_sqrt']
            ask=bool(a['upper_L'])
            if a['mint']:
                assert ask!=bool(a['lower_L'])
                size=a['upper_L']+a['lower_L']
                bounds=a['capital']['boundaries']
                lower,upper=bounds[int(ask):int(ask)+2]
                lo,hi=align(lower),align(upper)
                assert (lower,upper)==(sqrt_at_tick(lo),sqrt_at_tick(hi))
                w=encode(root,size,lo,hi,0,ask)
                calls.append([r['block'],r['taker_wei'],r['reference_micro']])
            steps.append([w,root,lo,hi,size,ask,r['anchors']['median'],a['fee'] or 0,
                          *a['fill'],*a['wallet'],a['end_sqrt']])
        r=ledger[-1]
        end=summary['ending']
        calls.append([r['block'],r['taker_wei'],r['reference_micro']])
        steps.append([0]*10+[end['eth'],end['cash'],r['cycle']['end_sqrt']])
        flat=[data['initial']['eth'],data['initial']['cash'],96,len(steps)]
        for row in steps:
            assert len(row)==13
            flat.extend(row)
        ident=name+'-'+policy
        Path('fixtures/'+ident+'.bin').write_bytes(b''.join((v%2**256).to_bytes(32,'big') for v in flat))
        cases[ident]=dict(summary=summary,calls=calls,rows=steps,initial=data['initial'])
    return cases

if __name__=='__main__':
    source=Path(sys.argv[1]).resolve()
    sys.path.insert(0,str(source))
    out={}
    for n in (10,20,50):
        for tape,data in json.loads((source/'evidence'/f'guarded{n}.json').read_text()).items():
            out.update(export(data,f'{n}-{tape}'))
    Path('cases.json').write_text(json.dumps(out,indent=2)+'\n')

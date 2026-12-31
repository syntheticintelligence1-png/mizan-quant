from prefix_run import Compiler,charge,measure,won,dataset,Path,json
from research.coalition.prefix_queue import replay
from research.coalition.arc import Arc,Curve,Integral
from research.coalition.arc import Virtual
from research.coalition.rent import transform as dual
from research.coalition.prefix import Posted

def evaluate(rows,n,dispatch=0,posted=None,vectors=None,gas=2751,up=None):
    units=1154
    compiler=Compiler(True,lambda q,t:charge(q,t,units))
    state=Arc(compiler)
    opened=False
    def transform(q,h):
        nonlocal opened
        p=Integral(dual(q),vectors)
        if not opened and state.certs:
            p=Curve(p.source,0,None)
            p.strike=state.certs[0]["f"]
            if state.certs[0].get("mode")=="limit":
                p=state.posted
        opened=True
        if state.records and not any(p.position.growth) and p.position.pool.sqrt==state.records[-1]["root"]:
            p=Virtual(p.source,state.records[-1],up)
        if posted is not None:
            posted.append(p)
        return p
    def meter(q,d,b,wei):
        charge=gas if d and getattr(q,"gap",0) else (3500 if not d and isinstance(q,Virtual) else 0)
        return measure(units,dispatch+charge)(q,d,b,wei)
    result=replay(rows,n,transform=transform,meter=meter,renewal=state,placement=state.place)
    result['repair_gas']=gas
    result.update(bids=compiler.certificates,extra=units,recast=state.records,depths=state.certs)
    return result
if __name__=='__main__':
    import sys
    vectors=set()
    up=set()
    for n in (10,20,50):
        for name,rows in [('won',won()),('unwon',dataset()),('joined',won()+dataset())]:
            r=evaluate(rows,n,vectors=vectors,up=up,gas=int(sys.argv[1]))
            Path(f'evidence/arc{n}-{name}.json').write_text(json.dumps(r,indent=2)+'\n')
            a=r['after']
            print(n,name,r['recast'],a['fills'],a['trade_markout_usd'],a['end_minus_hodl_usd'],[(v['block'],v['cycle']['fee']) for v in r['new_ledger'] if v['cycle']['mint'] or v['cycle']['fee']],flush=True)


    words=[32,len(vectors)]
    for v in sorted(vectors):
        words.extend(v)
    Path('../auction/fixtures/arc.bin').write_bytes(b''.join(n.to_bytes(32,'big') for n in words))
    print(len(vectors),'distinct projections')
    words=[32,len(up)]
    for v in sorted(up):
        words.extend(v)
    Path('../auction/fixtures/virtual.bin').write_bytes(b''.join(n.to_bytes(32,'big') for n in words))
    print(len(up),'virtual projections')

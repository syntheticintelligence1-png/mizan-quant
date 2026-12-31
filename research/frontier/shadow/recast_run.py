from prefix_run import Compiler, charge, replay, measure, won, dataset, Path, json
from research.coalition.recast import Recast, Reopened, clearing_budget

def evaluate(rows,n,dispatch=0, vectors=None, posted=None):
    units=1154
    compiler=Compiler(True,lambda q,t:charge(q,t,units),vectors)
    state=Recast()
    def transform(q,h):
        p=compiler(q,h)
        if p.budget:
            p.budget=clearing_budget(compiler.certificates[-1]["records"])
            compiler.certificates[-1]["clearing"]=p.budget
        if state.records and not any(p.position.growth) and p.position.pool.sqrt==state.records[-1]["root"]:
            p=Reopened(p.source,0,None)
        if posted is not None:
            posted.append(p)
        return p
    result=replay(rows,n,transform=transform,meter=measure(units,dispatch),renewal=state)
    result.update(bids=compiler.certificates,extra=units,recast=state.records)
    return result

if __name__=='__main__':
    vectors=set()
    for n in (10,20,50):
        for name,rows in [('won',won()),('unwon',dataset()),('joined',won()+dataset())]:
            r=evaluate(rows,n,vectors=vectors)
            Path(f'evidence/recast{n}-{name}.json').write_text(json.dumps(r,indent=2)+'\n')
            a=r['after']
            print(n,name,r['recast'],a['fills'],a['trade_markout_usd'],a['end_minus_hodl_usd'],[(v['block'],v['cycle']['fee']) for v in r['new_ledger'] if v['cycle']['mint'] or v['cycle']['fee']],flush=True)

    words=[32,len(vectors)]
    for v in sorted(vectors):
        words.extend(v)
    Path('../auction/fixtures/recast.bin').write_bytes(b''.join(n.to_bytes(32,'big') for n in words))
    print(len(vectors),'distinct projections')

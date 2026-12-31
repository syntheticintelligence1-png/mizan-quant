"""Historical counterfactuals. Price the extra arithmetic before selecting cuts."""
from dataclasses import replace
from pathlib import Path
import json, re, sys
from research.coalition.prefix import Compiler, Opening
from research.coalition.prefix_queue import replay
from research.activation.offer import cost
from research.native_grid.replay import won, dataset

PRICES=json.loads(Path("evidence/relay-stress.json").read_text())["10-won"][0]["extra"]


def charge(q, t, delta):
    old=t['prior'] if t['rule']=='floor' else t
    return ((PRICES['switch'] + delta if isinstance(q,Opening) else 0)
            + (PRICES[old['source']] if old['rule']=='dual' else 0))


def measure(extra,dispatch=0):
    def meter(q,down,b,wei):
        routes=[]
        for c in b.routes:
            if not c.x or c.net is None:
                routes.append(c)
                continue
            prior=q.source.audit(down,c.x)
            extra_gas=charge(q.source,prior,extra)
            if prior['rule']=='dual' and (down or c.x>=1<<48 or prior['prior_output']>=1<<64
                    or q.position.pool.sqrt>=1<<84 or q.position.pool.liquidity>=1<<64):
                extra_gas+=PRICES['wide']-PRICES[prior['source']]
            units=115000+extra_gas+dispatch
            routes.append(replace(c,net=c.net+b.cost-cost(wei,units,q.live.original.market.mark,down)))
        return replace(b,routes=tuple(routes))
    return meter


def evaluate(rows,n,active,units,vectors=None,dispatch=0):
    extra=units if active else 0
    compiler=Compiler(active,lambda q,t: charge(q,t,extra),vectors)
    result=replay(rows,n,transform=compiler,meter=measure(extra,dispatch))
    result['bids']=compiler.certificates
    result['extra']=extra
    return result


def main(units):
    vectors=set()
    for grid in (10,20,50):
        for name,rows in [('won',won()),('unwon',dataset()),('joined',won()+dataset())]:
            for enabled in (False,True):
                tag='prefix' if enabled else 'strict'
                r=evaluate(rows,grid,enabled,units,vectors)
                path=Path(f'evidence/{tag}{grid}-{name}.json')
                path.write_text(json.dumps(r,indent=2)+'\n')
                a=r['after']
                print(tag,grid,name,[b['budget'] for b in r['bids']],a['fills'],
                      a['trade_markout_usd'],a['trade_markout_bps'],a['end_minus_hodl_usd'],flush=True)
    flat=[32,len(vectors)]
    for v in sorted(vectors):
        flat.extend(v)
    Path('../auction/fixtures/prefix.bin').write_bytes(b''.join(n.to_bytes(32,'big') for n in flat))
    print(len(vectors),'distinct projections')


if __name__=='__main__':
    main(int(sys.argv[1]))

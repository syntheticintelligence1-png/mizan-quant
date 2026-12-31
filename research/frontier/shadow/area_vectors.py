from arc_run import evaluate,won,dataset,Path
from research.coalition.prefix import safe
seen=set()
for n in (10,20,50):
    for rows in [won(),dataset(),won()+dataset()]:
        posts=[]
        evaluate(rows,n,posted=posts)
        for p in posts:
            if not getattr(p,'record',None) or 'gap' not in p.record:
                continue
            r=p.record
            fee=safe(p.source,True,r['x'])['new_fee']
            seen.add(tuple(r[k] for k in ('s','edge','cap','x','f'))+(fee,r['depth'],r['gap']))
words=[32,len(seen)]
for row in sorted(seen):
    words.extend(row)
Path('../auction/fixtures/area.bin').write_bytes(b''.join(n.to_bytes(32,'big') for n in words))
print(len(seen))

"""Re-execute the floor-compliant control and each candidate at the exact funded wallet."""
import os,json,shutil
from pathlib import Path
from stream_matrix import budget, export, measure, score, D

def run():
    os.environ['STREAM_CAPITAL']='true'
    out={}
    for key in json.loads(Path('prism-audit.json').read_text()):
        arms={}
        for arm in ['prism']:
            name=arm+key
            data=json.loads(Path('shadow/evidence/'+name+'.json').read_text())
            case=export(data,name,policies=('new',))[name+'-new']
            exit_row=next((r for r in data["new_ledger"] if r["cycle"].get("closed")),data["new_ledger"][-1])
            case["calls"][-1]=[exit_row[k] for k in ("block","taker_wei","reference_micro")]
            funding=budget(data['new_ledger'],[data['initial']['eth'],data['initial']['cash']])
            split=[*funding[0]['held'],funding[-1]['topup']]
            filename=f'fixtures/{name}-new.bin'
            target=Path('stream')/filename
            shutil.copyfile(filename,target)
            Path(str(target)+'.capital.bin').write_bytes(b''.join(x.to_bytes(32,'big') for x in split))
            units=[measure(name+'-new',True,i,'stream') for i in range(len(case['calls']))]
            report=score(case,units)
            arms[arm]=dict(report=report,calls=case['calls'],funding=funding)
            print(key,arm,report["gas"],*[f"{D(report[k]):.9f}" for k in ('net','bps','end','inventory')],flush=True)
        out[key]=arms
        Path('prism.json').write_text(json.dumps(out,indent=2)+'\n')

if __name__=='__main__':
    run()

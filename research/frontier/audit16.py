"""Independent raw-integer comparison. Costs are local gas at proxy prices."""
from pathlib import Path
from statistics import median_low
import re, json
from decimal import Decimal as D, getcontext
getcontext().prec=60


def read(path):
    return json.loads(Path(path).read_text())


def lines(log, label):
    body=Path('logs/'+log+'.log').read_text()
    assert '0 failed' in body and '[FAIL' not in body
    return [int(x) for x in re.findall(r'^  '+label+r': (\d+)$',body,re.M)]


def gas(g):
    units=21000+g['data']+g['call']
    assert units==g['gross']
    result=units-min(units//5,g['refund'])
    assert result==g['billed']
    return result

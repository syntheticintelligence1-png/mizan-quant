"""Reconstruct actual selected single steps and compare against packaged Solidity v4 core."""
import json
from pathlib import Path
import argparse, shutil, subprocess, tempfile, sys

root = Path(__file__).resolve().parent


def vectors():
    for n in (10,20,50):
        report = json.loads((root/f"evidence/guarded{n}.json").read_text())
        for name, pair in report.items():
            pair['queue'] = json.loads((root/f'evidence/q{n}-{name}.json').read_text())['new_ledger']
            pair['dual'] = json.loads((root/f'evidence/dual{n}-{name}.json').read_text())['new_ledger']
            pair['relay'] = json.loads((root/f'evidence/relay{n}-{name}.json').read_text())['new_ledger']
            for arm in ('strict','prefix','recast','prism','arc'):
                pair[arm]=json.loads((root/f'evidence/{arm}{n}-{name}.json').read_text())['new_ledger']
            for arm in ('old_ledger','new_ledger','queue','dual','relay','strict','prefix','recast','prism','arc'):
                for row in pair[arm]:
                    p = row["cycle"]
                    if p["fee"] is None:
                        continue
                    start = p["start_sqrt"]
                    end = p["end_sqrt"]
                    lo, seam, hi = p["capital"]["boundaries"]
                    uses_lower = start < seam or (start==seam and end<start)
                    a,b,l = (lo,seam,p["lower_L"]) if uses_lower else (seam,hi,p["upper_L"])
                    assert a < end < b and l > 0
                    yield start,a if end < start else b,l,max(p["fill"]),p["fee"],-min(p["fill"]),end
def main():
    ap=argparse.ArgumentParser()
    ap.add_argument("core", type=Path)
    ap.add_argument("--forge",default="forge")
    ap.add_argument("--solc",default="0.8.26")
    a=ap.parse_args()
    if json.loads((a.core/"package.json").read_text())["version"]!="1.0.2":
        raise ValueError("expected @uniswap/v4-core@1.0.2")
    with tempfile.TemporaryDirectory() as td:
        p=Path(td)
        (p/"foundry.toml").write_text('[profile.default]\nvia_ir=true\noptimizer=true\noptimizer_runs=400\nevm_version="cancun"\n')
        (p/"src").mkdir()
        (p/"test").mkdir()
        for name in ("SwapMath","FullMath","SqrtPriceMath","FixedPoint96","SafeCast","UnsafeMath","CustomRevert"):
            shutil.copyfile(a.core/f"src/libraries/{name}.sol",p/f"src/{name}.sol")
        code="""// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;
import {SwapMath} from "../src/SwapMath.sol";
contract SelectedSteps {
    function verify(uint160 p,uint160 t,uint128 l,uint256 x,uint24 f,uint256 y,uint160 z) internal pure {
        (uint160 end,uint256 net,uint256 out,uint256 fee)=SwapMath.computeSwapStep(p,t,l,-int256(x),f);
        require(end==z && out==y && net+fee==x);
    }
"""
        rows=list(vectors())
        print(len(rows),"selected steps including repeated grids,",len(set(rows)),"distinct",flush=True)
        for i,row in enumerate(sorted(set(rows))):
            code+="    function test_step"+str(i)+"() public pure { verify("+",".join(map(str,row))+"); }\n"
        (p/"test/Selected.t.sol").write_text(code+"}\n")
        subprocess.run([a.forge,"test","--offline","--use",a.solc,"-vv"],cwd=p,check=True)


if __name__=="__main__":
    main()

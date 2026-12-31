import json
from pathlib import Path
from research.coalition.rent import transform
from research.coalition.queue import replay
from research.native_grid.replay import won, dataset

if __name__ == '__main__':
    for grid in (10, 20, 50):
        for name, rows in [('won', won()), ('unwon', dataset()), ('joined', won()+dataset())]:
            result = replay(rows, grid, transform=transform)
            path = Path(f'evidence/dual{grid}-{name}.json')
            path.write_text(json.dumps(result, indent=2)+'\n')

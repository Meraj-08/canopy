"""Count physical lines in tracked source, including comments and blank lines."""
import collections
from pathlib import Path
import subprocess
import sys

for root in sys.argv[1:] or ['.']:
    def git(*args):
        return subprocess.check_output(['git', '-C', root, *args])
    ref = git('rev-parse', 'HEAD').decode().strip()
    totals = collections.defaultdict(lambda: [0, 0])
    for name in git('ls-tree', '-rz', '--name-only', ref).decode().split('\0'):
        path = Path(name)
        if path.suffix not in {'.swift', '.py', '.rs'}:
            continue
        dirs = {part.lower() for part in path.parts[:-1]}
        category = ('tests' if 'tests' in dirs else
                    'source' if 'sources' in dirs or 'src' in dirs else 'other')
        counts = totals[category, path.suffix]
        counts[0] += 1
        counts[1] += len(git('show', ref + ':' + name).splitlines())
    print(root, ref)
    for key in sorted(totals):
        print(*key, *totals[key])

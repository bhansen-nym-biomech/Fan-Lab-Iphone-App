#!/usr/bin/env python3
"""Verify packaged model/geometry/fixture assets without third-party dependencies."""
import hashlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def main():
    failures = []
    count = 0
    for row in (ROOT / 'ASSET_SHA256SUMS.txt').read_text().splitlines():
        expected, relative = row.split('  ', 1)
        path = ROOT / relative
        digest = hashlib.sha256()
        if not path.is_file():
            failures.append(relative)
            continue
        with path.open('rb') as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(chunk)
        if digest.hexdigest() != expected:
            failures.append(relative)
        count += 1
    if failures:
        print('Missing/changed assets. Run git lfs pull, then verify again:\n' + '\n'.join(failures))
        raise SystemExit(1)
    print(f'Verified {count} assets.')


if __name__ == '__main__':
    main()

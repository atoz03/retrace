#!/usr/bin/env python3
"""Reject a lean Retrace app that grew past its size budget or carries Smart Search code.

The lean profile ships without on-device Smart Search, which comes as a separately downloaded plugin pack:
no embedding helper, no reranker runtime (a frozen Python with torch), and no torch libraries. The size is
the apparent size of every file, in MiB, the unit `du -sh` reports.
"""
import argparse
import os
from pathlib import Path

DEFAULT_LIMIT_MIB = 45.0
MIB = 1024 * 1024


def bundle_size(root):
    """Apparent bytes of the files in the bundle; symlinks count as links, not as what they point at."""
    total = 0
    for directory, _, files in os.walk(root):
        for name in files:
            total += os.lstat(os.path.join(directory, name)).st_size
    return total


def smart_search_payload(root):
    """Paths, relative to the bundle, that belong only in the full profile or the plugin pack."""
    found = []
    for path in sorted(root.rglob('*')):
        relative = path.relative_to(root)
        if path.name == 'Runtime' and path.is_dir():
            found.append(relative)
        elif path.name.startswith('libtorch'):
            found.append(relative)
        elif path.name == 'RetraceEmbeddingHelper':
            found.append(relative)
    return found


def problems(root, limit_mib=DEFAULT_LIMIT_MIB):
    if not root.is_dir():
        raise FileNotFoundError('App bundle does not exist: %s' % root)
    issues = ['%s belongs in the Smart Search plugin pack, not the lean app' % path
              for path in smart_search_payload(root)]
    size = bundle_size(root)
    if size > limit_mib * MIB:
        issues.append('the app is %.1f MiB, over the %.1f MiB lean budget' % (size / MIB, limit_mib))
    return issues, size


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('--max-mib', type=float, default=DEFAULT_LIMIT_MIB,
                        help='size budget in MiB (default %(default)s)')
    args = parser.parse_args()
    try:
        issues, size = problems(args.bundle, args.max_mib)
    except OSError as error:
        parser.exit(1, str(error) + '\n')
    if issues:
        parser.exit(1, 'Lean bundle check failed:\n' + '\n'.join('  ' + issue for issue in issues) + '\n')
    print('Lean bundle check passed: %.1f MiB (budget %.1f MiB), no Smart Search runtime or helper.'
          % (size / MIB, args.max_mib))


if __name__ == '__main__':
    main()

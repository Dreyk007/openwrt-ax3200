#!/usr/bin/env python3
"""Checks of the build's configuration, for build.sh and the release workflow.

  check-config.py seed <seed> <.config> [--except <regex>]
      Every option of the seed must still have its value after `make defconfig`. That drops an
      option without a word when its package was renamed or removed, or lost a dependency.

  check-config.py kernel <official kernel .config> <our kernel .config>
      The kernel configuration against the official build's (UPGRADING.md, Appendix B): only
      differences that do not change the ABI of the official kernel modules may be left.

Exit code 1 and the list of the differences when a check fails."""

import argparse
import re
import sys

# UPGRADING.md 2.7: the compiler, the Rust that the build host happens to have (Kconfig records it
# even with CONFIG_RUST off), the default CPU governor, the zram compressors
KERNEL_ALLOWED = re.compile(
    r'CONFIG_(GCC_VERSION|CC_VERSION_TEXT|CC_HAS_\w+|LD_ORPHAN_WARN_LEVEL|WERROR'
    r'|RUSTC_\w+'
    r'|CPU_FREQ_DEFAULT_GOV_(SCHEDUTIL|ONDEMAND)'
    r'|ZRAM_BACKEND_\w+|ZRAM_DEF_COMP\w*)')


def load(path):
    """The options of a Kconfig file; one that is not set counts as n."""
    options = {}
    with open(path, encoding='utf-8') as f:
        for line in f:
            line = line.rstrip('\n')
            m = re.fullmatch(r'# (CONFIG_\S+) is not set', line)
            if m:
                options[m.group(1)] = 'n'
            elif line.startswith('CONFIG_'):
                key, _, value = line.partition('=')
                options[key] = value
    if not options:
        raise SystemExit(f'{path} holds no options')
    return options


def check_seed(a):
    seed, config = load(a.seed), load(a.config)
    skip = re.compile(a.skip) if a.skip else None
    lost = [(k, v, config.get(k, 'n')) for k, v in seed.items()
            if config.get(k, 'n') != v and not (skip and skip.fullmatch(k))]
    for key, want, got in lost:
        print(f'{key}: {a.seed} has {want}, the configuration {got}')
    if lost:
        return f'{len(lost)} of {len(seed)} options of {a.seed} did not apply'
    print(f'all options of {a.seed} apply')
    return None


def check_kernel(a):
    official, ours = load(a.official), load(a.ours)
    diff = [k for k in sorted(set(official) | set(ours)) if official.get(k, 'n') != ours.get(k, 'n')]
    bad = [k for k in diff if not KERNEL_ALLOWED.fullmatch(k)]
    for key in diff:
        print(f"{'NOT ALLOWED ' if key in bad else ''}{key}: "
              f"official {official.get(key, 'n')}, ours {ours.get(key, 'n')}")
    if bad:
        return f'{len(bad)} differences that may break the official kernel modules'
    print(f'{len(diff)} differences, all allowed')
    return None


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest='check', required=True)
    s = sub.add_parser('seed')
    s.add_argument('seed')
    s.add_argument('config')
    s.add_argument('--except', dest='skip', default='', help='options that may differ (full match)')
    s.set_defaults(run=check_seed)
    k = sub.add_parser('kernel')
    k.add_argument('official')
    k.add_argument('ours')
    k.set_defaults(run=check_kernel)
    a = p.parse_args()
    return a.run(a)


if __name__ == '__main__':
    sys.exit(main())

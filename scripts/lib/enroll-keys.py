#!/usr/bin/env python3
"""Record a host's public keys in the repo (run from the repo root).

Usage: enroll-keys.py <host> <age-public-key> "<ssh-ed25519 AAAA...>"

- .sops.yaml: replace the host's age anchor, or add it plus an alias in the
  secrets.yaml creation rule. Run `sops updatekeys` afterwards.
- modules/distributed-builds.nix: pin the SSH host key if the host is a peer.

Shared by scripts/enroll-host.sh and scripts/prepare-host.sh.
"""
import re, sys
host, age, hostkey = sys.argv[1:]
p = '.sops.yaml'; s = open(p).read()
anchor = re.compile(rf'^(\s*- &{re.escape(host)} )age1\S+', re.M)
if anchor.search(s):
    s = anchor.sub(rf'\g<1>{age}', s, count=1)
else:
    s = s.replace('\ncreation_rules:', f'\n  # {host} (enrolled by scripts/enroll-host.sh)\n  - &{host} {age}\n\ncreation_rules:', 1)
    # add the alias to the age list of the secrets.yaml rule (after its last alias)
    m = list(re.finditer(r'^([ \t]*)- \*\S+[ \t]*$', s, re.M))
    if not m: sys.exit('could not find creation_rules age list in .sops.yaml')
    last = m[-1]
    s = s[:last.end()] + f'\n{last.group(1)}- *{host}' + s[last.end():]
open(p, 'w').write(s)

p = 'modules/distributed-builds.nix'; s = open(p).read()
key = re.compile(rf'^(\s*{re.escape(host)}\s*=\s*")ssh-ed25519 [A-Za-z0-9+/=]+(";)', re.M)
if key.search(s):
    s = key.sub(rf'\g<1>{hostkey}\g<2>', s, count=1)
    open(p, 'w').write(s)
else:
    print(f'NOTE: {host} is not a distributed-builds peer; host key not pinned', file=sys.stderr)

#!/usr/bin/env python3
"""Find the bytes to change in Twitch's main.jsbundle (Hermes bytecode) for a
new Twitch version, and write jspatches/<version>.json for inject_ipa.py.

    python3 tools/find_js_patches.py <Twitch decrypted .ipa> [--hermes-dec PATH] [--dry-run]

Needs hermes-dec (github.com/P1sec/hermes-dec), default ~/hd/hermes-dec.

Patches:
  landscape-reply-line  Landscape and iPad chat show the full "Replying to
                        @name: message" line over a reply, like portrait, in
                        place of the name tag. The chat list sets
                        replyContextPlacement = layoutMode == portrait ?
                        'header' : 'inline'; the 'inline' load becomes 'header'.
"""
import json, os, plistlib, sys, tempfile, zipfile

args = sys.argv[1:]
dry_run = '--dry-run' in args  # only say whether the places are found
if dry_run:
    args.remove('--dry-run')
hd = os.path.expanduser('~/hd/hermes-dec')
if '--hermes-dec' in args:
    i = args.index('--hermes-dec'); hd = args[i + 1]; del args[i:i + 2]
sys.path.insert(0, os.path.join(hd, 'src'))
from hermes_dec.parsers.hbc_file_parser import HBCReader
from hermes_dec.parsers.hbc_bytecode_parser import parse_hbc_bytecode

with zipfile.ZipFile(args[0]) as z:
    app = next(n.split('/')[1] for n in z.namelist() if n.startswith('Payload/') and n.count('/') >= 2)
    version = plistlib.loads(z.read(f'Payload/{app}/Info.plist'))['CFBundleShortVersionString']
    data = z.read(f'Payload/{app}/main.jsbundle')
path = os.path.join(tempfile.mkdtemp(), 'main.jsbundle')
open(path, 'wb').write(data)
r = HBCReader()
r.read_whole_file(open(path, 'rb'))  # stays open: instructions are read from it
sid = {s: i for i, s in enumerate(r.strings)}

def string_load(x, text):
    return x.inst.name.startswith('LoadConstString') and r.strings[x.arg2] == text

patches = []
for fh in r.function_headers:

    insts = list(parse_hbc_bytecode(fh, r))
    for i, x in enumerate(insts):
        if not (x.inst.name.startswith('GetById') and x.arg4 == sid.get('repliesAppearancePreference')):
            continue
        near = insts[i:i + 12]
        inl = [y for y in near if string_load(y, 'inline')]
        hdr = [y for y in near if string_load(y, 'header')]
        if len(inl) != 1 or len(hdr) != 1 or inl[0].inst.name != hdr[0].inst.name:
            continue
        at = fh.offset + inl[0].original_pos
        size = inl[0].inst.binary_size
        old = data[at:at + size]
        new = data[fh.offset + hdr[0].original_pos:fh.offset + hdr[0].original_pos + size]
        new = old[:2] + new[2:]  # same opcode and register, 'header' string id
        patches.append({'name': 'landscape-reply-line', 'offset': at, 'old': old.hex(), 'new': new.hex()})
    if len(patches) > 1:
        break

if len(patches) != 1:
    sys.exit(f'landscape-reply-line: found {len(patches)} places, expected 1; check the decompile')
if dry_run:
    sys.exit(print(f'{version}: found ' + ', '.join(p['name'] for p in patches)))
out = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'jspatches', f'{version}.json')
json.dump({'twitch': version, 'size': len(data), 'patches': patches}, open(out, 'w'), indent=2)
print(f'{out}: {", ".join(p["name"] for p in patches)}')

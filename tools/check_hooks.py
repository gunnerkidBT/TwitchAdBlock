#!/usr/bin/env python3
"""Checks a Twitch IPA (or unpacked Twitch.app) against TWABHookList.h before
anything is built or installed.

Reads the Objective-C class metadata straight out of the Mach-O binaries
(the app and its frameworks): every class, its superclass and its methods.
Then checks each %hook class + method the tweak uses, the same test the
tweak runs at launch (TWABCompat.m), and the GQL operation names the code
relies on against the JS bundles.

    python3 tools/check_hooks.py new.ipa
    python3 tools/check_hooks.py old.ipa new.ipa     # also: what changed

Exit status 1 if a required hook is missing.
"""
import os, re, struct, sys, tempfile, zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKLIST = os.path.join(HERE, '..', 'src', 'core', 'TWABHookList.h')

# ─── Mach-O / ObjC metadata ──────────────────────────────────────────────────

class MachO:
    def __init__(self, data):
        self.data = data
        self.base = 0x100000000
        magic = struct.unpack_from('<I', data, 0)[0]
        off = 0
        if magic in (0xbebafeca,):  # fat (big endian on disk)
            n = struct.unpack_from('>I', data, 4)[0]
            for i in range(n):
                cputype, _, offset, size, _ = struct.unpack_from('>iiIII', data, 8 + i * 20)
                if cputype == 0x0100000c:  # arm64
                    off = offset
            self.data = data = data[off:]
            magic = struct.unpack_from('<I', data, 0)[0]
        if magic != 0xfeedfacf:
            raise ValueError('not a 64-bit Mach-O')
        ncmds = struct.unpack_from('<I', data, 16)[0]
        p = 32
        self.segments, self.sections = [], {}
        for _ in range(ncmds):
            cmd, size = struct.unpack_from('<II', data, p)
            if cmd == 0x19:  # LC_SEGMENT_64
                segname = data[p + 8:p + 24].rstrip(b'\0').decode()
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<QQQQ', data, p + 24)
                nsects = struct.unpack_from('<I', data, p + 64)[0]
                if segname == '__TEXT':
                    self.base = vmaddr
                self.segments.append((vmaddr, vmsize, fileoff, filesize))
                for s in range(nsects):
                    q = p + 72 + s * 80
                    sect = data[q:q + 16].rstrip(b'\0').decode()
                    addr, ssize, soff = struct.unpack_from('<QQI', data, q + 32)
                    self.sections[(segname, sect)] = (addr, ssize, soff)
            p += size

    def off(self, vm):
        for vmaddr, vmsize, fileoff, filesize in self.segments:
            if vmaddr <= vm < vmaddr + min(vmsize, filesize or vmsize):
                return fileoff + (vm - vmaddr)
        return None

    def ptr(self, vm):
        """Pointer stored at vm (plain or chained-fixup rebase); None for binds."""
        o = self.off(vm)
        if o is None or o + 8 > len(self.data):
            return None
        v = struct.unpack_from('<Q', self.data, o)[0]
        if v >> 63:          # chained bind: points outside this binary
            return None
        t = v & 0xFFFFFFFFF  # 36-bit target
        if t and t < self.base:
            t += self.base
        return t or None

    def u32(self, vm):
        o = self.off(vm)
        return struct.unpack_from('<I', self.data, o)[0] if o is not None else 0

    def i32(self, vm):
        o = self.off(vm)
        return struct.unpack_from('<i', self.data, o)[0] if o is not None else 0

    def cstr(self, vm):
        o = self.off(vm) if vm else None
        if o is None:
            return None
        end = self.data.find(b'\0', o, o + 512)
        return self.data[o:end].decode('utf-8', 'replace') if end > o else None

    def section_ptrs(self, seg_names, sect):
        for seg in seg_names:
            s = self.sections.get((seg, sect))
            if s:
                addr, size, _ = s
                return [addr + i for i in range(0, size, 8)]
        return []

    def methods(self, listvm):
        out = []
        if not listvm:
            return out
        flags = self.u32(listvm)
        count = self.u32(listvm + 4)
        if count > 100000:
            return out
        if flags & 0x80000000:  # relative method list
            for i in range(count):
                e = listvm + 8 + i * 12
                selref = e + self.i32(e)
                name = self.cstr(self.ptr(selref)) if not (flags & 0x40000000) else self.cstr(selref)
                if name:
                    out.append(name)
        else:
            entsize = flags & 0xFFFC or 24
            for i in range(count):
                e = listvm + 8 + i * entsize
                name = self.cstr(self.ptr(e))
                if name:
                    out.append(name)
        return out

    def class_ro(self, clsvm):
        data = self.ptr(clsvm + 32)
        return (data & ~7) if data else None

    def objc(self):
        """{class: {'super': name or None, '-': set, '+': set}}"""
        classes, by_addr = {}, {}
        for slot in self.section_ptrs(('__DATA_CONST', '__DATA'), '__objc_classlist'):
            cls = self.ptr(slot)
            if not cls:
                continue
            ro = self.class_ro(cls)
            if not ro:
                continue
            name = self.cstr(self.ptr(ro + 24))
            if not name:
                continue
            inst = set(self.methods(self.ptr(ro + 32)))
            meta = self.ptr(cls)
            mro = self.class_ro(meta) if meta else None
            clsm = set(self.methods(self.ptr(mro + 32))) if mro else set()
            classes[name] = {'super_addr': self.ptr(cls + 8), 'super': None, '-': inst, '+': clsm}
            by_addr[cls] = name
        for name, c in classes.items():
            c['super'] = by_addr.get(c.pop('super_addr'))
        # Categories on classes in this binary.
        for slot in self.section_ptrs(('__DATA_CONST', '__DATA'), '__objc_catlist'):
            cat = self.ptr(slot)
            if not cat:
                continue
            target = by_addr.get(self.ptr(cat + 8))
            if target:
                classes[target]['-'].update(self.methods(self.ptr(cat + 16)))
                classes[target]['+'].update(self.methods(self.ptr(cat + 24)))
        return classes

# ─── IPA ─────────────────────────────────────────────────────────────────────

def load_app(path):
    """Returns (version, classes, js_text, native_bytes) for an .ipa or a Twitch.app folder."""
    tmp = None
    if path.endswith('.ipa'):
        tmp = tempfile.mkdtemp()
        with zipfile.ZipFile(path) as z:
            names = [n for n in z.namelist() if re.match(r'Payload/[^/]+\.app/', n)]
            app = names[0].split('/')[1]
            wanted = [n for n in names if n.endswith('Info.plist') and n.count('/') == 2
                      or n == f'Payload/{app}/Twitch'
                      or re.match(rf'Payload/{re.escape(app)}/Frameworks/[^/]+\.framework/[^/.]+$', n)
                      or n.endswith(('.jsbundle', '.hbc', 'main.jsbundle'))]
            for n in wanted:
                z.extract(n, tmp)
        path = os.path.join(tmp, 'Payload', app)
    import plistlib
    version = '?'
    try:
        with open(os.path.join(path, 'Info.plist'), 'rb') as f:
            version = plistlib.load(f).get('CFBundleShortVersionString', '?')
    except Exception:
        pass
    classes, native = {}, []
    binaries = [os.path.join(path, 'Twitch')]
    fw = os.path.join(path, 'Frameworks')
    if os.path.isdir(fw):
        for d in sorted(os.listdir(fw)):
            if d.endswith('.framework'):
                binaries.append(os.path.join(fw, d, d[:-10]))
    for b in binaries:
        if not os.path.isfile(b):
            continue
        try:
            with open(b, 'rb') as f:
                raw = f.read()
            classes.update(MachO(raw).objc())
            native.append(raw)
        except Exception as e:
            print(f'  (skipped {os.path.basename(b)}: {e})')
    js = ''
    for root, _, files in os.walk(path):
        for f in files:
            if f.endswith(('.jsbundle', '.hbc')):
                with open(os.path.join(root, f), 'rb') as fh:
                    js += fh.read().decode('latin-1')
    return version, classes, js, b'\0'.join(native)

# ─── Checks ──────────────────────────────────────────────────────────────────

def read_hooklist():
    text = open(HOOKLIST, encoding='utf-8').read()
    hooks = re.findall(r'\{"([^"]+)", "([^"]+)", \'([-+])\', "([^"]*)", "([^"]+)"\}', text)
    gql = re.findall(r'^\s+"([A-Za-z]\w+)",$', text.split('twab_gqlDeps')[1], re.M)
    return hooks, gql

def has_method(classes, cls, sel, kind):
    """'own', 'inherited', 'system' (superclass outside the app: can't tell), or None."""
    c = classes.get(cls)
    if not c:
        return None
    if sel in c[kind]:
        return 'own'
    seen = set()
    while c and c['super'] and c['super'] not in seen:
        seen.add(c['super'])
        sup = classes.get(c['super'])
        if not sup:
            break
        if sel in sup[kind]:
            return 'inherited'
        c = sup
    return 'system'  # chain leaves the app (UIKit, NSObject…): can't prove it either way

SYSTEM_PREFIXES = ('NS', '__NS', 'UI', 'AV', 'CA', 'ASWeb', 'MPNowPlaying')

# ─── Apple SDK: which selectors Apple's classes really declare ──────────────
# A hooked method the app doesn't define could still come from a UIKit
# superclass (viewDidLoad, setViewControllers:animated:…). Protocol methods
# (tableView:canEditRowAtIndexPath:, tabBar:didSelectItem:…) and Swift
# statics don't: Apple's base classes never implement them. So a selector
# only counts as "maybe inherited" if an @interface in the SDK declares it.

SDK_FRAMEWORKS = ('UIKit', 'Foundation', 'AVFoundation', 'AVKit', 'QuartzCore', 'WebKit', 'CoreFoundation')

def find_sdk():
    roots = [os.environ.get('THEOS', ''), os.path.expanduser('~/theos'), '/opt/theos']
    for r in roots:
        d = os.path.join(r, 'sdks') if r else ''
        if d and os.path.isdir(d):
            sdks = sorted(x for x in os.listdir(d) if x.startswith('iPhoneOS'))
            if sdks:
                return os.path.join(d, sdks[-1])
    return None

def _selector(decl):
    decl = re.sub(r'\([^()]*(\([^()]*\)[^()]*)*\)', ' ', decl)  # drop (types), macro args
    parts = re.findall(r'(\w+)\s*:', decl)
    if parts:
        return ''.join(p + ':' for p in parts)
    m = re.match(r'\s*(\w+)', decl)
    return m.group(1) if m else None

def read_sdk_selectors():
    sdk = find_sdk()
    if not sdk:
        return None
    sels = {'-': set(), '+': set()}
    for fw in SDK_FRAMEWORKS:
        hdrs = os.path.join(sdk, 'System/Library/Frameworks', fw + '.framework', 'Headers')
        if not os.path.isdir(hdrs):
            continue
        for name in os.listdir(hdrs):
            if not name.endswith('.h'):
                continue
            text = open(os.path.join(hdrs, name), encoding='utf-8', errors='replace').read()
            text = re.sub(r'/\*.*?\*/', ' ', text, flags=re.S)
            text = re.sub(r'//[^\n]*', ' ', text)
            # @interface blocks (classes, categories), plus protocols Apple's
            # classes adopt themselves (UIContentContainer, UIAccessibility…).
            # Delegate/data-source protocols are what *apps* implement.
            blocks = re.findall(r'@interface\b.*?@end', text, flags=re.S)
            for pname, body in re.findall(r'@protocol\s+(\w+)\b(?!\s*[;,])(.*?)@end', text, flags=re.S):
                if not re.search(r'(Delegate|DataSource|Prefetching)$', pname):
                    blocks.append(body)
            for block in blocks:
                block = re.sub(r'\{[^{}]*\}', ' ', block)  # ivars
                for kind, decl in re.findall(r'^\s*([-+])\s*\([^;]*?\)\s*([^;{]+)', block, flags=re.M):
                    sel = _selector(decl)
                    if sel:
                        sels[kind].add(sel)
                for decl in re.findall(r'@property\b([^;]*);', block):
                    attrs = re.match(r'\s*\(([^)]*)\)', decl)
                    body = re.sub(r'\b[A-Z_][A-Z0-9_]+\([^)]*\)', ' ', decl[attrs.end():] if attrs else decl)
                    ids = re.findall(r'\w+', body)
                    if not ids:
                        continue
                    getter = ids[-1]
                    kind = '+' if attrs and re.search(r'\bclass\b', attrs.group(1)) else '-'
                    g = re.search(r'getter\s*=\s*(\w+)', attrs.group(1)) if attrs else None
                    sels[kind].add(g.group(1) if g else getter)
                    if not (attrs and 'readonly' in attrs.group(1)):
                        sels[kind].add('set' + getter[:1].upper() + getter[1:] + ':')
    # NSObject's own methods live in usr/include/objc.
    objc = os.path.join(sdk, 'usr/include/objc/NSObject.h')
    if os.path.exists(objc):
        t = open(objc, encoding='utf-8', errors='replace').read()
        for kind, decl in re.findall(r'^\s*([-+])\s*\([^;]*?\)\s*([^;{]+)', t, flags=re.M):
            sel = _selector(decl)
            if sel:
                sels['-'].add(sel)
                sels['+'].add(sel)
    return sels if sels['-'] else None

SDK_SELECTORS = None  # filled in main()

def check(classes, js, hooks, gql, native=b''):
    problems, optional, unsure, any_groups = [], [], [], {}
    for cls, sel, kind, mode, f in hooks:
        if cls.startswith(SYSTEM_PREFIXES) and cls not in classes:
            continue  # Apple's classes aren't in the app
        r = has_method(classes, cls, sel, kind)
        what = f'{cls} {kind}{sel}  ({f})' if r is not None or cls in classes else f'{cls}  class gone  ({f})'
        if mode == 'any':
            g = any_groups.setdefault(cls, [False, []])
            if r in ('own', 'inherited', 'system'):
                g[0] = True
            else:
                g[1].append(what)
            continue
        if r is None:
            (optional if mode == 'optional' else problems).append(what)
        elif r == 'system':
            # Apple superclass: only plausible if the SDK declares the selector.
            if SDK_SELECTORS is not None and sel not in SDK_SELECTORS[kind]:
                (optional if mode == 'optional' else problems).append(what + '  (not on any Apple class)')
            elif mode != 'optional':
                unsure.append(what)
    for cls, (ok, missing) in any_groups.items():
        if not ok:
            problems.append(f'{cls}: none of its {len(missing)} versions')
    # Operations are named in the JS bundle (React Native screens) or in the
    # native code's query text (Swift screens).
    gql_missing = [g for g in gql if g not in js and g.encode() not in native]
    return sorted(set(problems)), sorted(set(optional)), sorted(set(unsure)), gql_missing

def report(label, version, classes, js, native, hooks, gql):
    problems, optional, unsure, gql_missing = check(classes, js, hooks, gql, native)
    print(f'\n== {label}: Twitch {version} — {len(classes)} classes read, JS {len(js) // 1024} KB ==')
    print(f'  hooks: {len(hooks)} checked, {len(problems)} missing, {len(optional)} optional absent, '
          f'{len(unsure)} inherited from Apple classes (declared in the SDK)')
    if SDK_SELECTORS is None:
        print('  (no iOS SDK found under $THEOS/sdks: Apple-superclass methods are not checked)')
    for p in problems:
        print(f'  !! MISSING  {p}')
    for p in optional:
        print(f'  -- optional {p}')
    print(f'  GQL operations the code uses: {len(gql) - len(gql_missing)}/{len(gql)} found (JS bundle or native code)')
    for g in gql_missing:
        print(f'  !! GQL operation gone or renamed: {g}')
    return problems + [f'GQL {g}' for g in gql_missing]

def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    global SDK_SELECTORS
    SDK_SELECTORS = read_sdk_selectors()
    hooks, gql = read_hooklist()
    apps = [load_app(p) for p in sys.argv[1:3]]
    problems = report(os.path.basename(sys.argv[-1]), *apps[-1], hooks, gql)
    if len(apps) == 2:
        (ov, oc, ojs, onat), (nv, nc, njs, nnat) = apps
        op, _, _, og = check(oc, ojs, hooks, gql, onat)
        old_p = op + [f'GQL {g}' for g in og]
        newly = sorted(set(problems) - set(old_p))
        print(f'\n== {ov} -> {nv} ==')
        print(f'  newly missing hooks: {len(newly)}')
        for p in newly:
            print(f'  !! {p}')
        # Renames: hooked classes that vanished, with look-alikes in the new build.
        for cls in sorted({h[0] for h in hooks if h[0] in oc and h[0] not in nc}):
            core = re.sub(r'^_TtC\d+\w+?\d+', '', cls)[-18:]
            similar = [c for c in nc if core and core.lower() in c.lower()][:5]
            print(f'  class gone: {cls}; similar now: {", ".join(similar) or "none"}')
        # Hooked classes whose methods changed: candidates for renamed selectors.
        for cls in sorted({h[0] for h in hooks if h[0] in oc and h[0] in nc}):
            gone = sorted(oc[cls]['-'] - nc[cls]['-'])
            added = sorted(nc[cls]['-'] - oc[cls]['-'])
            if gone or added:
                print(f'  {cls}: methods gone {gone[:6]} / new {added[:6]}')
        ops_old = set(re.findall(r'operationName\W{1,4}([A-Z]\w{3,})', ojs))
        ops_new = set(re.findall(r'operationName\W{1,4}([A-Z]\w{3,})', njs))
        if ops_old or ops_new:
            print(f'  GQL operation names in JS: {len(ops_new - ops_old)} new, {len(ops_old - ops_new)} gone')
            for g in sorted(ops_old - ops_new)[:30]:
                print(f'    - {g}')
            for g in sorted(ops_new - ops_old)[:30]:
                print(f'    + {g}')
    sys.exit(1 if problems else 0)

if __name__ == '__main__':
    main()

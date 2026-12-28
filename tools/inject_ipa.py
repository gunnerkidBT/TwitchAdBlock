#!/usr/bin/env python3
"""
inject_ipa.py
Extracts the Twitch IPA, copies the compiled dylib into Frameworks/,
injects an LC_LOAD_DYLIB load command into the Twitch Mach-O binary,
and repacks into a new IPA ready for sideloading.

Usage:
    python3 inject_ipa.py <input.ipa> <TwitchTTVLOL.dylib> [output.ipa]
                          [--no-plugins] [--mod-version X.Y.Z] [--appex PATH]

Options:
    --appex PATH   Add an app extension (a built .appex folder) to PlugIns, with
                   the app's version numbers. Skipped with --no-plugins.
    --no-plugins   Strip Payload/<App>.app/PlugIns (all app extensions) before
                   repacking. Each extension is a separate bundle ID that
                   consumes an App ID slot when sideloading; removing them lets
                   free Apple ID accounts (10 App IDs / 7 days) install the app.
    --no-js-patch  Leave main.jsbundle as it is. By default the changes in
                   jspatches/<Twitch version>.json are made to it (each one
                   only if the bytes there are the expected ones).
    --mod-version  Stamp the mod version into the app's build number
                   (CFBundleVersion) so every mod release has a unique,
                   increasing build. AltStore uses it (the source's
                   buildVersion) to offer updates for mod-only releases on the
                   same Twitch version. The version shown in the app (30.7)
                   is left alone.
"""

import struct
import sys
import zipfile
import shutil
import os
import tempfile
import plistlib
import zlib

# Mach-O constants
MH_MAGIC_64          = 0xFEEDFACF
MH_CIGAM_64          = 0xCFFAEDFE
LC_LOAD_DYLIB        = 0x0000000C
LC_ENCRYPTION_INFO   = 0x00000021  # 32-bit
LC_ENCRYPTION_INFO_64 = 0x0000002C # 64-bit
DYLIB_INSTALL_NAME   = None  # set at runtime from dylib filename


def align_up(n, align):
    return (n + align - 1) & ~(align - 1)


def clear_cryptid(binary: bytes) -> bytes:
    """Zero out cryptid in LC_ENCRYPTION_INFO / LC_ENCRYPTION_INFO_64 so dyld doesn't re-decrypt."""
    magic = struct.unpack_from("<I", binary)[0]
    if magic != MH_MAGIC_64:
        return binary

    hdr_fmt  = "<8I"
    hdr_size = struct.calcsize(hdr_fmt)
    _, _, _, _, ncmds, _, _, _ = struct.unpack_from(hdr_fmt, binary)

    out = bytearray(binary)
    pos = hdr_size
    patched = 0
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", binary, pos)
        if cmd in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64):
            # encryption_info_command: cmd(4) cmdsize(4) cryptoff(4) cryptsize(4) cryptid(4)
            cryptid_offset = pos + 16
            cryptid = struct.unpack_from("<I", binary, cryptid_offset)[0]
            if cryptid != 0:
                struct.pack_into("<I", out, cryptid_offset, 0)
                print(f"  Cleared cryptid ({cryptid} -> 0) in load command at offset {pos:#x}")
                patched += 1
            else:
                print(f"  cryptid already 0 at offset {pos:#x} — no change needed")
        pos += size

    if patched == 0 and not any(
        struct.unpack_from("<II", binary, p)[0] in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64)
        for p in _cmd_offsets(binary, ncmds, hdr_size)
    ):
        print("  No LC_ENCRYPTION_INFO found — binary may already be fully decrypted")

    return bytes(out)


def _cmd_offsets(binary, ncmds, start):
    pos = start
    for _ in range(ncmds):
        yield pos
        size = struct.unpack_from("<I", binary, pos + 4)[0]
        pos += size


def inject_load_dylib(binary: bytes, install_name: bytes) -> bytes:
    """Add LC_LOAD_DYLIB for the given install name to a single-arch arm64 Mach-O."""
    magic = struct.unpack_from("<I", binary)[0]
    if magic != MH_MAGIC_64:
        raise ValueError(f"Not a 64-bit little-endian Mach-O (magic={magic:#010x})")

    # Parse header
    # struct mach_header_64: magic cputype cpusubtype filetype ncmds sizeofcmds flags reserved
    hdr_fmt  = "<8I"
    hdr_size = struct.calcsize(hdr_fmt)  # 32 bytes
    magic, cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags, reserved = \
        struct.unpack_from(hdr_fmt, binary)

    load_cmds_start = hdr_size
    load_cmds_end   = load_cmds_start + sizeofcmds

    # Build new LC_LOAD_DYLIB command
    name_bytes = install_name
    name_padded = name_bytes + b"\x00" * (align_up(len(name_bytes), 8) - len(name_bytes))
    # dylib_command header: cmd(4) + cmdsize(4) + name.offset(4) + timestamp(4)
    #                        + current_version(4) + compatibility_version(4) = 24 bytes
    dylib_hdr_size = 24
    cmd_size = dylib_hdr_size + len(name_padded)
    cmd_size = align_up(cmd_size, 8)

    new_cmd = struct.pack("<IIIII",
        LC_LOAD_DYLIB,
        cmd_size,
        dylib_hdr_size,  # name offset from start of command
        0,               # timestamp
        0x00010000,      # current_version (1.0)
    )
    new_cmd += struct.pack("<I", 0x00010000)  # compatibility_version
    new_cmd += name_padded
    # Pad to cmd_size
    new_cmd += b"\x00" * (cmd_size - len(new_cmd))
    assert len(new_cmd) == cmd_size

    # Free space = gap between end of load commands and start of the first section's
    # actual file content. On iOS MH_EXECUTE binaries the __TEXT segment fileoff is 0
    # (load commands live inside it), so we must look at section offsets, not segment offsets.
    first_section_fileoff = None
    pos = load_cmds_start
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<II", binary, pos)
        if cmd == 0x19:  # LC_SEGMENT_64 — header is 72 bytes, then nsects * 80-byte section_64
            nsects = struct.unpack_from("<I", binary, pos + 64)[0]
            for i in range(nsects):
                # section_64.offset is a uint32_t at byte 48 within section_64
                sect_base = pos + 72 + i * 80
                sect_off  = struct.unpack_from("<I", binary, sect_base + 48)[0]
                if sect_off > 0:
                    if first_section_fileoff is None or sect_off < first_section_fileoff:
                        first_section_fileoff = sect_off
        pos += size

    if first_section_fileoff is None:
        raise ValueError("Could not find any section file offsets")

    free_space = first_section_fileoff - load_cmds_end
    print(f"  Load commands end at offset  {load_cmds_end:#x}")
    print(f"  First section content at     {first_section_fileoff:#x}")
    print(f"  Free space available:       {free_space} bytes")
    print(f"  New LC_LOAD_DYLIB size:     {cmd_size} bytes")

    if free_space < cmd_size:
        raise RuntimeError(
            f"Not enough free space ({free_space}B) to inject {cmd_size}B load command. "
            "This binary is too tightly packed — try a different Twitch version."
        )

    # Check the dylib isn't already injected
    existing = binary[load_cmds_start:load_cmds_end]
    dylib_name_short = install_name.rstrip(b"\x00").split(b"/")[-1]
    if dylib_name_short in existing:
        print(f"  {dylib_name_short.decode(errors='replace')} already present — skipping injection.")
        return binary

    # Patch: insert new command right after existing load commands, update header
    out = bytearray(binary)

    # Write new command into the free space
    out[load_cmds_end:load_cmds_end + cmd_size] = new_cmd

    # Update ncmds and sizeofcmds in the header
    new_ncmds      = ncmds + 1
    new_sizeofcmds = sizeofcmds + cmd_size
    struct.pack_into("<I", out, 16, new_ncmds)
    struct.pack_into("<I", out, 20, new_sizeofcmds)

    print(f"  Injected LC_LOAD_DYLIB (ncmds {ncmds} -> {new_ncmds}, "
          f"sizeofcmds {sizeofcmds} -> {new_sizeofcmds})")
    return bytes(out)


def patch_ats(plist_path: str) -> None:
    """Set NSAppTransportSecurity.NSAllowsArbitraryLoads = True so the tweak
    can route playlist requests through plain-HTTP proxies. iOS otherwise
    blocks any non-HTTPS NSURLSession traffic and the proxy ping fails with
    a -1 ATS error."""
    with open(plist_path, "rb") as f:
        data = f.read()
    fmt = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
    plist = plistlib.loads(data)
    ats = plist.get("NSAppTransportSecurity", {})
    if ats.get("NSAllowsArbitraryLoads") is True:
        print("  NSAllowsArbitraryLoads already True — no change")
        return
    ats["NSAllowsArbitraryLoads"] = True
    plist["NSAppTransportSecurity"] = ats
    with open(plist_path, "wb") as f:
        plistlib.dump(plist, f, fmt=fmt)
    print(f"  Set NSAppTransportSecurity.NSAllowsArbitraryLoads = True")


def png_pixels(data: bytes):
    """(width, height, RGBA bytes) of an 8-bit RGBA PNG, including Apple's
    'CgBI' variant iOS app icons use (raw deflate, BGRA, premultiplied).
    None for anything else."""
    cgbi = data[12:16] == b"CgBI"
    pos, idat, w = 8, b"", 0
    while pos < len(data):
        n = struct.unpack(">I", data[pos:pos + 4])[0]
        kind, body = data[pos + 4:pos + 8], data[pos + 8:pos + 8 + n]
        pos += 12 + n
        if kind == b"IHDR":
            w, h, depth, ctype, _, _, interlace = struct.unpack(">IIBBBBB", body[:13])
            if depth != 8 or ctype != 6 or interlace:
                return None
        elif kind == b"IDAT":
            idat += body
    if not w:
        return None
    raw = zlib.decompressobj(-15).decompress(idat) if cgbi else zlib.decompress(idat)
    stride, out, prev = w * 4, bytearray(), bytearray(w * 4)
    for y in range(h):
        f = raw[y * (stride + 1)]
        line = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
        for i in range(stride):
            a = line[i - 4] if i >= 4 else 0
            b, c = prev[i], (prev[i - 4] if i >= 4 else 0)
            if f == 1: line[i] = (line[i] + a) & 255
            elif f == 2: line[i] = (line[i] + b) & 255
            elif f == 3: line[i] = (line[i] + (a + b) // 2) & 255
            elif f == 4:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        prev = line
        if cgbi:
            px = bytearray(line)
            for i in range(0, stride, 4):
                bl, g, r, al = px[i:i + 4]
                if al:
                    r, g, bl = (min(255, v * 255 // al) for v in (r, g, bl))
                px[i:i + 4] = bytes((r, g, bl, al))
            line = px
        out += line
    return w, h, bytes(out)


def png_resize(w, h, px, size):
    """Bilinear resize of RGBA pixels to size x size."""
    out = bytearray(size * size * 4)
    for y in range(size):
        fy = (y + 0.5) * h / size - 0.5
        y0 = min(max(int(fy), 0), h - 1); y1 = min(y0 + 1, h - 1); ty = min(max(fy - y0, 0), 1)
        for x in range(size):
            fx = (x + 0.5) * w / size - 0.5
            x0 = min(max(int(fx), 0), w - 1); x1 = min(x0 + 1, w - 1); tx = min(max(fx - x0, 0), 1)
            for c in range(4):
                p00 = px[(y0 * w + x0) * 4 + c]; p01 = px[(y0 * w + x1) * 4 + c]
                p10 = px[(y1 * w + x0) * 4 + c]; p11 = px[(y1 * w + x1) * 4 + c]
                top = p00 + (p01 - p00) * tx; bot = p10 + (p11 - p10) * tx
                out[(y * size + x) * 4 + c] = int(top + (bot - top) * ty + 0.5)
    return bytes(out)


def png_encode(w, h, px):
    zero = bytes(1)
    rows = b"".join(zero + px[y * w * 4:(y + 1) * w * 4] for y in range(h))
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xffffffff)
    sig = bytes([137, 80, 78, 71, 13, 10, 26, 10])
    return (sig + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) +
            chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


def mod_build_offset(mod_version: str) -> int:
    """0.1.14 -> 114, 1.2.3 -> 10203. Strictly increasing across releases."""
    parts = [int(p) for p in mod_version.split(".")]
    if len(parts) != 3 or any(p < 0 or p > 99 for p in parts[1:]):
        raise ValueError(f"--mod-version must look like X.Y.Z (Y, Z <= 99): {mod_version}")
    major, minor, patch = parts
    return major * 10000 + minor * 100 + patch


def stamp_build_version(plist_path: str, mod_version: str) -> None:
    """Give this mod release its own CFBundleVersion: Twitch's build number
    plus mod_build_offset(). Twitch's build is a plain integer, so the result
    stays a plain integer (anything in the app that parses it as a number
    still works). Non-numeric builds get ".<offset>" appended instead."""
    with open(plist_path, "rb") as f:
        data = f.read()
    fmt = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
    plist = plistlib.loads(data)
    orig = str(plist.get("CFBundleVersion", "0"))
    offset = mod_build_offset(mod_version)
    stamped = str(int(orig) + offset) if orig.isdigit() else f"{orig}.{offset}"
    plist["CFBundleVersion"] = stamped
    with open(plist_path, "wb") as f:
        plistlib.dump(plist, f, fmt=fmt)
    print(f"  CFBundleVersion {orig} -> {stamped} (mod {mod_version})")


def patch_jsbundle(app_dir: str) -> None:
    """Changes to Twitch's JavaScript (Hermes bytecode), from
    jspatches/<version>.json (made by tools/find_js_patches.py)."""
    import hashlib, json
    bundle = os.path.join(app_dir, "main.jsbundle")
    with open(os.path.join(app_dir, "Info.plist"), "rb") as f:
        version = plistlib.load(f).get("CFBundleShortVersionString", "")
    here = os.path.dirname(os.path.abspath(__file__))
    spec = next((p for p in (os.path.join(here, "..", "jspatches", f"{version}.json"),
                             os.path.join(here, "TwitchAdBlock", "jspatches", f"{version}.json"))
                 if os.path.exists(p)), None)
    if not spec or not os.path.exists(bundle):
        print(f"  No JavaScript changes for Twitch {version}")
        return
    with open(spec) as f:
        spec = json.load(f)
    with open(bundle, "rb") as f:
        data = bytearray(f.read())
    if len(data) != spec["size"]:
        print(f"  WARNING: main.jsbundle is {len(data)} bytes, not {spec['size']}: JavaScript changes skipped")
        return
    # The last 20 bytes are a SHA-1 of the rest; kept right if it was.
    footer_ok = hashlib.sha1(data[:-20]).digest() == bytes(data[-20:])
    for p in spec["patches"]:
        at, old, new = p["offset"], bytes.fromhex(p["old"]), bytes.fromhex(p["new"])
        if data[at:at + len(old)] == old:
            data[at:at + len(new)] = new
            print(f"  JavaScript: {p['name']}")
        else:
            print(f"  WARNING: JavaScript {p['name']}: bytes differ, skipped")
    if footer_ok:
        data[-20:] = hashlib.sha1(data[:-20]).digest()
    with open(bundle, "wb") as f:
        f.write(data)


def main():
    if len(sys.argv) < 3:
        print(__doc__)
        sys.exit(1)

    args        = sys.argv[1:]
    no_plugins  = "--no-plugins" in args
    no_js_patch = "--no-js-patch" in args
    args        = [a for a in args if a not in ("--no-plugins", "--no-js-patch")]
    mod_version = None
    appex_src   = None
    if "--appex" in args:
        i = args.index("--appex")
        if i + 1 >= len(args) or not os.path.isdir(args[i + 1]):
            print("--appex needs a built .appex folder")
            sys.exit(1)
        appex_src = args[i + 1]
        del args[i:i + 2]
    if "--mod-version" in args:
        i = args.index("--mod-version")
        if i + 1 >= len(args):
            print("--mod-version needs a value, e.g. --mod-version 0.1.14")
            sys.exit(1)
        mod_version = args[i + 1]
        mod_build_offset(mod_version)  # validate before doing any work
        del args[i:i + 2]

    ipa_path  = args[0]
    dylib_src = args[1]
    out_path  = args[2] if len(args) > 2 else ipa_path.replace(".ipa", "-patched.ipa")

    print(f"[1/5] Reading IPA: {ipa_path}")
    with zipfile.ZipFile(ipa_path, "r") as z:
        names = z.namelist()

    # Find app bundle name — entries look like "Payload/Twitch.app/somefile"
    app_name = None
    for n in names:
        parts = n.split("/")
        if len(parts) >= 2 and parts[0] == "Payload" and parts[1].endswith(".app"):
            app_name = parts[1]  # e.g. "Twitch.app"
            break
    if not app_name:
        raise RuntimeError("Could not find .app bundle in IPA")

    binary_name  = app_name.replace(".app", "")  # e.g. "Twitch"
    dylib_fname  = os.path.basename(dylib_src)   # e.g. "TwitchAdBlock.dylib"
    install_name = f"@executable_path/Frameworks/{dylib_fname}".encode() + b"\x00"

    binary_zip_path = f"Payload/{app_name}/{binary_name}"
    dylib_zip_path  = f"Payload/{app_name}/Frameworks/{dylib_fname}"

    print(f"  App bundle  : {app_name}")
    print(f"  Binary path : {binary_zip_path}")
    print(f"  Dylib name  : {dylib_fname}")

    print(f"[2/5] Extracting IPA to temp dir...")
    tmpdir = tempfile.mkdtemp(prefix="ttvlol_")
    try:
        with zipfile.ZipFile(ipa_path, "r") as z:
            z.extractall(tmpdir)

        if no_plugins:
            plugins_dir = os.path.join(tmpdir, f"Payload/{app_name}/PlugIns")
            if os.path.isdir(plugins_dir):
                removed = sorted(
                    d for d in os.listdir(plugins_dir)
                    if d.endswith(".appex")
                )
                shutil.rmtree(plugins_dir)
                print(f"  Stripped PlugIns/ — removed {len(removed)} app extension(s):")
                for d in removed:
                    print(f"      - {d}")
            else:
                print("  --no-plugins set but no PlugIns/ directory found — nothing to strip")

        if appex_src and no_plugins:
            print(f"  --appex skipped: --no-plugins builds carry no app extensions")
        elif appex_src:
            plugins_dir = os.path.join(tmpdir, f"Payload/{app_name}/PlugIns")
            dest = os.path.join(plugins_dir, os.path.basename(appex_src.rstrip("/\\")))
            os.makedirs(plugins_dir, exist_ok=True)
            shutil.rmtree(dest, ignore_errors=True)
            shutil.copytree(appex_src, dest)
            # Same version and build as the app, and an identifier under the app's.
            with open(os.path.join(tmpdir, f"Payload/{app_name}/Info.plist"), "rb") as f:
                app_plist = plistlib.load(f)
            ap = os.path.join(dest, "Info.plist")
            with open(ap, "rb") as f:
                data = f.read()
            fmt = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
            ext = plistlib.loads(data)
            for k in ("CFBundleShortVersionString", "CFBundleVersion"):
                ext[k] = app_plist.get(k, ext.get(k))
            suffix = ext.get("CFBundleIdentifier", "ext").split(".")[-1]
            ext["CFBundleIdentifier"] = f"{app_plist.get('CFBundleIdentifier', 'tv.twitch')}.{suffix}"
            with open(ap, "wb") as f:
                plistlib.dump(ext, f, fmt=fmt)
            print(f"  Added {os.path.basename(dest)} ({ext['CFBundleIdentifier']}, {ext['CFBundleVersion']})")
            # Give it the app's own icon (the largest PNG the app lists), in place
            # of the placeholder images/icon-*.png, so none is kept in the repo.
            app_dir = os.path.join(tmpdir, f"Payload/{app_name}")
            names = app_plist.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {}).get("CFBundleIconFiles", [])
            pngs = [os.path.join(app_dir, f) for f in os.listdir(app_dir)
                    if f.endswith(".png") and any(f.startswith(n) for n in names)]
            images = os.path.join(dest, "images")
            if pngs and os.path.isdir(images) and not os.environ.get("TWAB_KEEP_APPEX_ICONS"):
                best = max(pngs, key=os.path.getsize)
                with open(best, "rb") as f:
                    decoded = png_pixels(f.read())
                # Each slot gets an image of its own size (icon-<N>.png is N x N):
                # Safari wouldn't load the extension with one size in every slot.
                for f in (os.listdir(images) if decoded else []):
                    size = f[5:-4]
                    if f.startswith("icon-") and f.endswith(".png") and size.isdigit():
                        with open(os.path.join(images, f), "wb") as out:
                            out.write(png_encode(int(size), int(size), png_resize(*decoded, int(size))))
                print(f"  Extension icon: {os.path.basename(best)}")

        binary_path = os.path.join(tmpdir, binary_zip_path)
        frameworks_dir = os.path.join(tmpdir, f"Payload/{app_name}/Frameworks")
        dylib_dest = os.path.join(frameworks_dir, dylib_fname)

        print(f"[3/5] Copying dylib -> {dylib_zip_path}")
        os.makedirs(frameworks_dir, exist_ok=True)
        shutil.copy2(dylib_src, dylib_dest)

        print(f"[4/6] Patching Mach-O binary...")
        with open(binary_path, "rb") as f:
            binary_data = f.read()

        binary_data = clear_cryptid(binary_data)
        patched = inject_load_dylib(binary_data, install_name)

        with open(binary_path, "wb") as f:
            f.write(patched)

        if not no_js_patch:
            patch_jsbundle(os.path.join(tmpdir, f"Payload/{app_name}"))

        print(f"[5/6] Patching Info.plist (ATS bypass for plain-HTTP proxy)...")
        info_plist = os.path.join(tmpdir, f"Payload/{app_name}/Info.plist")
        if os.path.exists(info_plist):
            patch_ats(info_plist)
            if mod_version:
                stamp_build_version(info_plist, mod_version)
                # App extensions must carry the same build number as the app.
                plugins_dir = os.path.join(tmpdir, f"Payload/{app_name}/PlugIns")
                if os.path.isdir(plugins_dir):
                    for appex in sorted(os.listdir(plugins_dir)):
                        appex_plist = os.path.join(plugins_dir, appex, "Info.plist")
                        if os.path.exists(appex_plist):
                            stamp_build_version(appex_plist, mod_version)
        else:
            print(f"  WARNING: {info_plist} not found — proxy routing will fail with ATS errors")

        print(f"[6/6] Repacking IPA -> {out_path}")
        payload_dir = os.path.join(tmpdir, "Payload")
        with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED) as zout:
            # Preserve iTunesArtwork / iTunesMetadata if present
            for extra in ["iTunesArtwork", "iTunesMetadata.plist"]:
                ep = os.path.join(tmpdir, extra)
                if os.path.exists(ep):
                    zout.write(ep, extra)

            for root, dirs, files in os.walk(payload_dir):
                for file in files:
                    fpath = os.path.join(root, file)
                    arcname = "Payload/" + os.path.relpath(fpath, payload_dir)
                    zout.write(fpath, arcname)

        print(f"\nDone! Patched IPA: {out_path}")
        print("\nNext steps:")
        print("  AltStore / SideStore : drag the IPA into AltStore to install & sign")
        print("  TrollStore           : run  ldid -S  on the binary inside, then install")

    finally:
        shutil.rmtree(tmpdir, ignore_errors=True)


if __name__ == "__main__":
    main()

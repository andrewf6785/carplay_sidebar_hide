"""Checks a built .deb: package layout, and that the dylib is valid, signed arm64e.

Usage: python tools/checkdeb.py packages/<file>.deb
"""
import hashlib
import io
import struct
import sys
import tarfile

deb = open(sys.argv[1], "rb").read()
assert deb[:8] == b"!<arch>\n"
pos, members = 8, {}
while pos < len(deb):
    name, size = deb[pos:pos + 16].decode().strip(), int(deb[pos + 48:pos + 58])
    assert deb[pos + 58:pos + 60] == b"`\n"
    members[name] = deb[pos + 60:pos + 60 + size]
    pos += 60 + size + size % 2
print("members:", list(members))
control = tarfile.open(fileobj=io.BytesIO(members["control.tar.gz"]))
for item in control:
    if item.isfile():
        print(f"--- {item.name}\n" + control.extractfile(item).read().decode())
data = tarfile.open(fileobj=io.BytesIO(members["data.tar.gz"]))
dylibs = {}
for item in data:
    print(f"{item.mode:o} {item.uid}:{item.gid} {item.size:>7} {item.name}")
    assert item.uid == item.gid == 0
    assert item.name in (".", "./var", "./var/jb") or item.name.startswith("./var/jb/"), "not rootless"
    if item.name.endswith(".dylib"):
        dylibs[item.name] = data.extractfile(item).read()

assert dylibs
for dylib_name, b in dylibs.items():
    print(f"\n=== {dylib_name}")
    magic, cpu, sub, kind, ncmds = struct.unpack_from("<5I", b)
    print(f"\nmagic {magic:#x} cpu {cpu:#x} subtype {sub:#x} type {kind}")
    assert (magic, cpu, sub, kind) == (0xFEEDFACF, 0x0100000C, 0x80000002, 6), "not an arm64e dylib"
    off, segments, libs, fix, sig = 32, [], [], None, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from("<2I", b, off)
        if cmd == 0x19:
            name = b[off + 8:off + 24].rstrip(b"\0").decode()
            vm, vms, fo, fs, _, _, nsec = struct.unpack_from("<4Q3I", b, off + 24)
            sections = []
            for i in range(nsec):
                s = off + 72 + i * 80
                sections.append((b[s:s + 16].rstrip(b"\0").decode(), *struct.unpack_from("<2QI", b, s + 32)))
            segments.append((name, vm, vms, fo, fs, sections))
            assert fo + fs <= len(b)
        elif cmd & 0x7FFFFFFF in (0xC, 0x18):
            libs.append(b[off + struct.unpack_from("<I", b, off + 8)[0]:off + size].split(b"\0")[0].decode())
        elif cmd == 0x80000034:
            fix = struct.unpack_from("<2I", b, off + 8)
        elif cmd == 0x1D:
            sig = struct.unpack_from("<2I", b, off + 8)
        elif cmd == 0x32:
            platform, minos, sdk = struct.unpack_from("<3I", b, off + 8)
            print(f"platform {platform} minos {minos >> 16}.{minos >> 8 & 255} sdk {sdk >> 16}.{sdk >> 8 & 255}")
        off += size
    print("links:", *libs, sep="\n  ")

    base = fix[0]
    _, starts, imports, symbols, nimports, iformat, _ = struct.unpack_from("<7I", b, base)
    names = []
    assert iformat == 1
    for i in range(nimports):
        raw = struct.unpack_from("<I", b, base + imports + i * 4)[0]
        at = base + symbols + (raw >> 9)
        names.append(b[at:b.index(b"\0", at)].decode())


    def section(vm):
        for seg in segments:
            for s in seg[5]:
                if s[1] <= vm < s[1] + s[2]:
                    return s[0]


    text = next(s for seg in segments for s in seg[5] if s[0] == "__text")
    stats, bad, unsigned, checked = {}, [], [], 0
    for i in range(struct.unpack_from("<I", b, base + starts)[0]):
        rel = struct.unpack_from("<I", b, base + starts + 4 + i * 4)[0]
        if not rel:
            continue
        at = base + starts + rel
        _, page, pformat, segoff, _, npages = struct.unpack_from("<IHHQIH", b, at)
        assert pformat == 12, f"unexpected pointer format {pformat}"
        for p in range(npages):
            start = struct.unpack_from("<H", b, at + 22 + p * 2)[0]
            if start == 0xFFFF:
                continue
            loc = segments[i][3] + p * page + start
            while True:
                v = struct.unpack_from("<Q", b, loc)[0]
                where = section(segments[i][1] + loc - segments[i][3])
                auth, bind = v >> 63, v >> 62 & 1
                code = False
                if bind:
                    assert v & 0xFFFFFF < nimports
                else:
                    target = v & 0xFFFFFFFF if auth else v & 0x7FFFFFFFF
                    code = text[1] <= target < text[1] + text[2]
                key = (where, "auth" if auth else "plain", "bind" if bind else "rebase", "code" if code else "")
                stats[key] = stats.get(key, 0) + 1
                if code and not auth:
                    bad.append((where, hex(target)))
                # iOS 16's runtime authenticates every class pointer: (key DA, address diversity, code).
                vm = segments[i][1] + loc - segments[i][3]
                sect = next(s for seg in segments for s in seg[5] if s[0] == where)
                signed = (v >> 49 & 3, v >> 48 & 1, v >> 32 & 0xFFFF) if auth else None
                name = names[v & 0xFFFFFF] if bind else ""
                expected = None
                if name in ("___CFConstantStringClassReference", "__NSConcreteGlobalBlock") and where != "__got":
                    expected = 0x6AE1
                elif where == "__objc_data" and (vm - sect[1]) % 40 in (0, 8, 32):
                    expected = {0: 0x6AE1, 8: 0xB5AB, 32: 0x61F8}[(vm - sect[1]) % 40]
                elif not bind and section(v & (0xFFFFFFFF if auth else 0x7FFFFFFFF)) == "__objc_methlist":
                    expected = 0xC310
                if expected:
                    checked = checked + 1
                    if signed != (2, 1, expected):
                        unsigned.append((where, hex(vm), name, signed))
                step = v >> 51 & 0x7FF
                if not step:
                    break
                loc += step * 8
    print("fixups:")
    for key, count in sorted(stats.items()):
        print("  ", count, *key)
    print("unsigned code pointers:", bad or "none")
    info = next(s for seg in segments for s in seg[5] if s[0] == "__objc_imageinfo")
    flags = struct.unpack_from("<I", b, info[3] + 4)[0]
    print(f"image info flags {flags:#x}")
    assert flags & 0x10, "class data is signed but not declared as signed"
    print(f"Objective-C class pointers: {checked} checked, badly signed:", unsigned or "none")
    print("imports:", " ".join(names))

    s = sig[0]
    _, _, count = struct.unpack_from(">3I", b, s)
    for i in range(count):
        slot, o = struct.unpack_from(">2I", b, s + 12 + i * 8)
        if struct.unpack_from(">I", b, s + o)[0] != 0xFADE0C02:
            continue
        cd = s + o
        hashoff, _, _, ncode, limit = struct.unpack_from(">5I", b, cd + 16)
        hsize, htype, _, pshift = struct.unpack_from("4B", b, cd + 36)
        algo = {1: hashlib.sha1, 2: hashlib.sha256}[htype]
        for n in range(ncode):
            chunk = b[n << pshift:min((n + 1) << pshift, limit)]
            assert algo(chunk).digest()[:hsize] == b[cd + hashoff + n * hsize:cd + hashoff + (n + 1) * hsize], f"page {n}"
        print(f"signature: {algo().name}, {ncode} pages verified")
    assert not bad and not unsigned, "iOS 16 would crash loading this"
print("ALL CHECKS PASSED")

"""Builds a .deb on Windows with correct root ownership and permissions.

TheosWin's dpkg-deb stand-in stores the Windows user's id as the owner of every file.
"""
import gzip
import io
import os
import sys
import tarfile
import time

args = sys.argv[1:]
stage, output = args[args.index("-b") + 1:]
now = int(time.time())


def pack(root, skip=()):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w", format=tarfile.GNU_FORMAT) as tar:
        def add(path, name):
            info = tarfile.TarInfo(name)
            info.mtime = now
            info.uname, info.gname = "root", "wheel"
            if os.path.isdir(path):
                info.type, info.mode = tarfile.DIRTYPE, 0o755
                tar.addfile(info)
                for child in sorted(os.listdir(path)):
                    if name != "." or child not in skip:
                        add(os.path.join(path, child), name + "/" + child)
            else:
                script = name in ("./preinst", "./postinst", "./prerm", "./postrm")
                info.mode = 0o755 if script or name.endswith(".dylib") else 0o644
                info.size = os.path.getsize(path)
                with open(path, "rb") as file:
                    tar.addfile(info, file)
        add(root, ".")
    return gzip.compress(buffer.getvalue(), mtime=0)


members = [
    ("debian-binary", b"2.0\n"),
    ("control.tar.gz", pack(os.path.join(stage, "DEBIAN"))),
    ("data.tar.gz", pack(stage, skip=("DEBIAN",))),
]
with open(output, "wb") as deb:
    deb.write(b"!<arch>\n")
    for name, data in members:
        deb.write(f"{name:<16}{now:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n".encode())
        deb.write(data + (b"\n" if len(data) % 2 else b""))
print("built", output)

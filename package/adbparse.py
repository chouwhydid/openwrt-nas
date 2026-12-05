#!/usr/bin/env python3
"""APKv3 (ADB) 容器解析器：核对格式理解是否正确（本机参考，不装到路由器）。"""
import json
import struct
import sys
import zlib

MAGIC = b"ADB."
TYPES = {0x0: "special", 0x1: "int", 0x2: "int32", 0x3: "int64",
         0x8: "blob8", 0x9: "blob16", 0xa: "blob32",
         0xd: "array", 0xe: "object", 0xf: "error"}

FIELDS = {
    "pkginfo": ["name", "version", "hashes", "description", "arch", "license", "origin",
                "maintainer", "url", "repo-commit", "build-time", "installed-size",
                "file-size", "provider-priority", "depends", "provides", "replaces",
                "install-if", "recommends", "layer", "tags"],
    "package": ["info", "paths", "scripts", "triggers", "replaces-priority"],
    "dir": ["name", "acl", "files"],
    "file": ["name", "acl", "size", "mtime", "hash", "target"],
    "acl": ["mode", "user", "group", "xattrs"],
    "scripts": ["trigger", "pre-install", "post-install", "pre-deinstall",
                "post-deinstall", "pre-upgrade", "post-upgrade"],
    "dep": ["name", "version", "match"],
    "xattr": ["name", "value"],
}
# (父 schema, 字段) -> (obj|arr, 子 schema)
CHILD = {
    ("package", "info"): ("obj", "pkginfo"),
    ("package", "paths"): ("arr", "dir"),
    ("package", "scripts"): ("obj", "scripts"),
    ("package", "triggers"): ("arr", None),
    ("dir", "acl"): ("obj", "acl"),
    ("dir", "files"): ("arr", "file"),
    ("file", "acl"): ("obj", "acl"),
    ("file", "xattrs"): ("arr", "xattr"),
    ("acl", "xattrs"): ("arr", "xattr"),
}
for f in ("depends", "provides", "replaces", "install-if", "recommends", "tags"):
    CHILD[("pkginfo", f)] = ("arr", "dep" if f != "tags" else None)
HEXFIELD = ("hashes", "hash", "repo-commit", "target")


def uncompress(raw):
    tag = raw[:4]
    if tag == b"ADBd":
        return zlib.decompressobj(-15).decompress(raw[4:])
    if tag == b"ADBc":
        alg = raw[4]
        if alg != 1:
            raise SystemExit("不支持的压缩 alg=%d" % alg)
        return zlib.decompressobj(-15).decompress(raw[6:])
    if tag == MAGIC:
        return raw
    raise SystemExit("不是 APKv3 容器: %r" % tag)


class Adb:
    def __init__(self, blob):
        self.b = blob
        self.compat, self.ver, _r, self.root = struct.unpack_from("<BBHI", blob, 0)

    def kind(self, v):
        return TYPES[(v >> 28) & 0xF]

    def read(self, v):
        k, x = TYPES[(v >> 28) & 0xF], v & 0x0FFFFFFF
        if k == "special":
            return None if x == 0 else ("true" if x == 1 else "false")
        if k == "int":
            return x
        if k == "int32":
            return struct.unpack_from("<I", self.b, x)[0]
        if k == "int64":
            return struct.unpack_from("<Q", self.b, x)[0]
        if k in ("blob8", "blob16", "blob32"):
            fmt = {"blob8": "<B", "blob16": "<H", "blob32": "<I"}[k]
            n = struct.unpack_from(fmt, self.b, x)[0]
            return self.b[x + struct.calcsize(fmt):x + struct.calcsize(fmt) + n]
        if k in ("array", "object"):
            n = struct.unpack_from("<I", self.b, x)[0]
            return [struct.unpack_from("<I", self.b, x + 4 * i)[0] for i in range(n)]
        raise SystemExit("未知类型 " + k)

    def items(self, v):
        vals = self.read(v)
        return vals[1:vals[0]]

    def tree(self, v, schema=None):
        out = []
        names = FIELDS.get(schema, [])
        for i, sub in enumerate(self.items(v)):
            nm = names[i] if i < len(names) else "#%d" % (i + 1)
            kind, child = CHILD.get((schema, nm), (None, None))
            k = self.kind(sub)
            if kind == "arr":
                val = [self.tree(w, child) for w in self.items(sub)] if child else \
                    [self.scalar(self.read(w), nm) for w in self.items(sub)]
            elif kind == "obj" or (child and k in ("object", "array")):
                val = self.tree(sub, child)
            else:
                val = self.scalar(self.read(sub), nm)
            out.append([nm, val])
        return out

    @staticmethod
    def scalar(x, nm):
        if isinstance(x, (bytes, bytearray)):
            if nm in HEXFIELD and len(x) <= 64:
                return x.hex()
            try:
                return x.decode("utf-8")
            except UnicodeDecodeError:
                return "<%d bytes>" % len(x)
        return x


def blocks(inner):
    pos = 0
    while pos < len(inner):
        v = struct.unpack_from("<I", inner, pos)[0]
        typ, raw = v >> 30, v & 0x3FFFFFFF
        hdrsize = 4
        if typ == 3:
            typ = v & 0x3FFFFFFF
            raw = struct.unpack_from("<Q", inner, pos + 8)[0]
            hdrsize = 16
        length = raw - hdrsize
        yield typ, inner[pos + hdrsize:pos + hdrsize + length]
        pos += (raw + 7) // 8 * 8


def parse(path):
    raw = open(path, "rb").read()
    inner = uncompress(raw)
    assert inner[:4] == MAGIC, inner[:4]
    schema = struct.unpack_from("<I", inner, 4)[0]
    ad, sigs, datas = None, [], []
    for typ, payload in blocks(inner[8:]):
        if typ == 0:
            ad = Adb(payload)
        elif typ == 1:
            sigs.append(payload)
        elif typ == 2:
            pi, fi = struct.unpack_from("<II", payload, 0)
            datas.append((pi, fi, payload[8:]))
    root = ad.tree(ad.root, "package")
    info = dict(root[0][1])
    return {"raw": raw, "inner": inner, "adb": ad, "adbd": ad.b, "root": root,
            "info": info, "scripts": dict(root[2][1]) if len(root) > 2 and root[2][0] == "scripts" else {},
            "paths": next((r[1] for r in root if r[0] == "paths"), []),
            "sigs": sigs, "datas": datas,
            "schema": bytes.fromhex("%08x" % schema)[::-1].decode(),
            "outer": raw[:4].decode("latin1"), "size": len(raw), "deflated": len(inner)}


if __name__ == "__main__":
    p = parse(sys.argv[1])
    print("容器=%s 总大小=%d 解压后=%d schema=%s adb=%d signature=%d data块=%d"
          % (p["outer"], p["size"], p["deflated"], p["schema"], len(p["adbd"]),
             len(p["sigs"]), len(p["datas"])))
    print("adb_hdr: compat=%d ver=%d" % (p["adb"].compat, p["adb"].ver))
    print(json.dumps(p["root"], indent=1, ensure_ascii=False))
    print(json.dumps({"scripts": list(p["scripts"]), "data_blocks":
                      [(i, j, len(b)) for i, j, b in p["datas"]]}, ensure_ascii=False))

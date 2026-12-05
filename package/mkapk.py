#!/usr/bin/env python3
"""APKv3（ADB 容器）打包器：纯 Python 复刻 apk-tools 3.x `apk mkpkg` 的写出流程。

依据 apk-tools commit b5a31c0d（ImmortalWrt / OpenWrt 25.12 所用版本）：
  文件 = "ADBd" + raw-deflate( "ADB." + schema(4) + ADB块 + 数据块… )
  ADB 堆 = adb_hdr(8) + 顺序追加的对象/数组/blob/整数（值 = 4 位类型 + 28 位堆内偏移）

用法：python3 mkapk.py --files 目录 -o 输出.apk --name 包名 --version 1.0-r1 \
        --arch aarch64_cortex-a53 --description "…" --depends libc \
        --key 私钥.pem \
        --script post-install=./post-install.sh --script post-deinstall=./post-deinstall.sh

不带 --key 时产出不签名的包，只能用 `apk add --allow-untrusted` 安装（LuCI 上传入口没有这个开关）。
"""
import argparse
import hashlib
import os
import struct
import subprocess
import sys
import tempfile
import zlib

SCHEMA_PACKAGE = 0x676b6370          # 'pckg'
BLOCK_ADB, BLOCK_SIG, BLOCK_DATA, BLOCK_EXT = 0, 1, 2, 3
SIGN_VER = 0
HASH_SHA512 = 4
ALIGN = 8
T_INT, T_INT32, T_INT64 = 0x1, 0x2, 0x3
T_BLOB8, T_BLOB16, T_BLOB32 = 0x8, 0x9, 0xA
T_OBJECT = 0xE

PI_ORDER = ["name", "version", "hashes", "description", "arch", "license", "origin",
            "maintainer", "url", "repo-commit", "build-time", "installed-size",
            "file-size", "provider-priority", "depends", "provides", "replaces",
            "install-if", "recommends", "layer", "tags"]
DEP_FIELDS = ("depends", "provides", "replaces")
NPI, NPKG, NDI, NFI, NACL, NSCR, NDEP = 21, 5, 3, 6, 4, 7, 3
PKG_INFO, PKG_PATHS, PKG_SCRIPTS, PKG_TRIGGERS = 1, 2, 3, 4
DI_NAME, DI_ACL, DI_FILES = 1, 2, 3
FI_NAME, FI_ACL, FI_SIZE, FI_MTIME, FI_HASH, FI_TARGET = 1, 2, 3, 4, 5, 6
ACL_MODE, ACL_USER, ACL_GROUP = 1, 2, 3
SC_ORDER = ["trigger", "pre-install", "post-install", "pre-deinstall",
            "post-deinstall", "pre-upgrade", "post-upgrade"]


def typed(type_, x):
    return ((type_ << 28) | (x & 0x0FFFFFFF)) & 0xFFFFFFFF


class Adb:
    """ADB 堆写出端（含 adb_w_data 的去重与对齐规则）。"""

    def __init__(self):
        self.buf = bytearray(struct.pack("<BBHI", 0, 0, 0, 0))
        self.cache = {}
        self.last_off = 0

    def _raw(self, unit, align):
        self.buf += b"\0" * ((-len(self.buf)) % align)
        self.last_off = len(self.buf)
        self.buf += unit
        return self.last_off

    def _data(self, unit, align, nocache=False):
        if not nocache:
            for offs in self.cache.get(unit, ()):
                if offs % align == 0:
                    return offs
            offs = self._raw(unit, align)
            self.cache.setdefault(unit, []).append(offs)
            return offs
        return self._raw(unit, align)

    def blob(self, data, nocache=False):
        data = data.encode() if isinstance(data, str) else bytes(data)
        if not data:
            return 0
        if len(data) > 0xFFFF:
            return typed(T_BLOB32, self._data(struct.pack("<I", len(data)) + data, 4, nocache))
        if len(data) > 0xFF:
            return typed(T_BLOB16, self._data(struct.pack("<H", len(data)) + data, 2, nocache))
        return typed(T_BLOB8, self._data(bytes([len(data)]) + data, 1, nocache))

    def integer(self, n):
        if n >= 0x100000000:
            return typed(T_INT64, self._data(struct.pack("<Q", n), 4))
        if n >= 0x10000000:
            return typed(T_INT32, self._data(struct.pack("<I", n), 4))
        return typed(T_INT, n)

    def vector(self, entries):
        """entries[0] 为占位；等价 __adb_w_obj：裁掉尾部 null，类型位一律 object。"""
        n = len(entries)
        while n > 1 and entries[n - 1] == 0:
            n -= 1
        if n <= 1:
            return 0
        return typed(T_OBJECT, self._data(
            b"".join(struct.pack("<I", v) for v in [n] + entries[1:n]), 4))

    def finish(self, root):
        struct.pack_into("<I", self.buf, 4, root)
        return bytearray(self.buf)


class Obj:
    def __init__(self, adb, size):
        self.adb, self.size, self.vals = adb, size, {}

    def set(self, idx, v):
        if v:
            self.vals[idx] = v
        return v

    def ser(self):
        if not self.vals:
            return 0
        ent = [0] * (self.size + 1)
        for k, v in self.vals.items():
            ent[k] = v
        return self.adb.vector(ent)


def acl_obj(adb, mode, user="root", group="root"):
    a = Obj(adb, NACL)
    a.set(ACL_MODE, adb.integer(mode))
    a.set(ACL_USER, adb.blob(user))
    a.set(ACL_GROUP, adb.blob(group))
    return a


def file_obj(adb, full, name, mtime):
    """按 app_mkpkg.c 的写入顺序：name -> hash -> target -> mtime -> size -> acl。"""
    st = os.lstat(full)
    mt = int(mtime if mtime is not None else st.st_mtime)
    o = Obj(adb, NFI)
    o.set(FI_NAME, adb.blob(name))
    size = 0
    if os.path.islink(full):
        # Linux 约定：symlink 的 acl.mode 固定 0777，target 前缀是 S_IFLNK 而非权限位
        o.set(FI_TARGET, adb.blob(struct.pack("<H", 0o120000 & 0xFFFF) + os.readlink(full).encode()))
        o.set(FI_MTIME, adb.integer(mt))
        o.set(FI_SIZE, adb.integer(st.st_size))
        o.set(FI_ACL, acl_obj(adb, 0o777).ser())
        return o, 0
    with open(full, "rb") as f:
        data = f.read()
    size = len(data)
    o.set(FI_HASH, adb.blob(hashlib.sha256(data).digest()))
    o.set(FI_MTIME, adb.integer(mt))
    o.set(FI_SIZE, adb.integer(size))
    o.set(FI_ACL, acl_obj(adb, st.st_mode & 0o7777).ser())
    return o, size


def block(type_, payload):
    raw = 4 + len(payload)
    if raw <= 0x3FFFFFFC:
        head = struct.pack("<I", (type_ << 30) | raw)
    else:
        head = struct.pack("<IIQ", (BLOCK_EXT << 30) | type_, 0, 16 + len(payload))
    return head + payload + b"\0" * ((-raw) % ALIGN)


# ---------- 签名（APKv3 SIG 块，规则来自 adb.c / crypto_openssl.c）----------
# 密钥 id = sha512(i2d_PublicKey 的输出)[:16]；EC 键即未压缩公钥点 04||X||Y，RSA 键即 PKCS#1 RSAPublicKey。
# 被签名消息 = u32le(schema) + [sign_ver, hash_alg] + id(16) + sha512(ADB 块载荷)
# 算法 = EVP_DigestSign 默认填充：ECDSA/ECDSA-with-SHA512 或 RSASSA-PKCS1-v1_5-SHA512。

OID_EC = "2a8648ce3d0201"
OID_RSA = "2a864886f70d010101"


def _ossl(args, data=None):
    p = subprocess.run(["openssl"] + args, input=data, capture_output=True)
    if p.returncode:
        raise SystemExit("openssl %s 失败：%s" % (" ".join(args), p.stderr.decode().strip()))
    return p.stdout


def _der_read(buf, pos):
    tag = buf[pos]
    pos += 1
    ln = buf[pos]
    pos += 1
    if ln & 0x80:
        n = ln & 0x7F
        ln = int.from_bytes(buf[pos:pos + n], "big")
        pos += n
    return tag, buf[pos:pos + ln], pos + ln


def pubkey_id(priv_pem):
    """按 apk_pkey_init 的规则算出 16 字节密钥标识。"""
    spki = _ossl(["pkey", "-in", priv_pem, "-pubout", "-outform", "der"])
    _, body, _ = _der_read(spki, 0)
    _, alg, pos = _der_read(body, 0)
    _, bits, _ = _der_read(body, pos)
    oid = alg.replace(b"\x06", b"").hex()
    if OID_EC in oid:
        raw = bits[1:]                      # BIT STRING：去掉 unused-bits 计数
    elif OID_RSA in oid:
        raw = _ossl(["rsa", "-in", priv_pem, "-RSAPublicKey_out", "-outform", "der"])
    else:
        raise SystemExit("不支持的密钥类型（需要 EC 或 RSA）")
    return hashlib.sha512(raw).digest()[:16]


def make_signature(priv_pem, keyfile_id, schema, heap):
    """返回一个 SIG 块的载荷。"""
    msg = (struct.pack("<I", schema) + bytes([SIGN_VER, HASH_SHA512]) + keyfile_id +
           hashlib.sha512(heap).digest())
    with tempfile.NamedTemporaryFile(suffix=".msg", delete=False) as f:
        f.write(msg)
        mp = f.name
    sp = mp + ".sig"
    try:
        _ossl(["dgst", "-sha512", "-sign", priv_pem, "-out", sp, mp])
        with open(sp, "rb") as f:
            sig = f.read()
    finally:
        os.unlink(mp)
        os.unlink(sp)
    return bytes([SIGN_VER, HASH_SHA512]) + keyfile_id + sig


def dep_array(adb, deps):
    """dependencies_fromstring + adb_wa_sort_unique：按依赖名排序去重。"""
    items = []
    for dep in deps:
        if isinstance(dep, (tuple, list)):
            dep = "=".join(dep)
        name, _, ver = str(dep).partition("=")
        d = Obj(adb, NDEP)
        d.set(1, adb.blob(name))
        if ver:
            d.set(2, adb.blob(ver))
        items.append((name, d.ser()))
    items.sort(key=lambda x: x[0])
    vals, prev = [], None
    for name, v in items:
        if name != prev:
            vals.append(v)
        prev = name
    return adb.vector([0] + vals)


def collect(rootdir):
    """返回 [(相对目录, [非目录条目名])]，root 目录在前，其余按字符串升序（同 mkpkg）。"""
    dirs = {}
    for dirpath, dirnames, filenames in os.walk(rootdir):
        rel = os.path.relpath(dirpath, rootdir).replace(os.sep, "/")
        rel = "" if rel == "." else rel
        ents = [n for n in dirnames + filenames
                if not os.path.isdir(os.path.join(dirpath, n))]
        dirs[rel] = sorted(ents)
    return [("", dirs.get("", []))] + [(r, dirs[r]) for r in sorted(dirs) if r]


def build(rootdir, info, scripts=None, mtime=None, keyfile=None):
    """返回 inner 字节流（含 8 字节文件头，未压缩）。"""
    adb = Adb()
    pkgi = Obj(adb, NPI)
    for idx, f in enumerate(PI_ORDER, start=1):     # assign_fields：按字段号升序
        v = info.get(f)
        if not v or f in ("hashes", "installed-size") or f in DEP_FIELDS:
            continue
        pkgi.set(idx, adb.blob(v) if isinstance(v, (str, bytes)) else adb.integer(v))
    for idx, f in enumerate(PI_ORDER, start=1):
        if f in DEP_FIELDS and info.get(f):
            pkgi.set(idx, dep_array(adb, info[f]))

    paths, listing = [], []
    for rel, names in collect(rootdir):
        sub, ents = [], []
        for n in names:
            full = os.path.join(rootdir, rel, n) if rel else os.path.join(rootdir, n)
            o, sz = file_obj(adb, full, n, mtime)
            sub.append(o.ser())
            ents.append((n, sz))
        d = Obj(adb, NDI)
        if rel:
            d.set(DI_NAME, adb.blob(rel))
        d.set(DI_ACL, acl_obj(adb, os.stat(
            os.path.join(rootdir, rel) if rel else rootdir).st_mode & 0o7777).ser())
        d.set(DI_FILES, adb.vector([0] + sub))
        paths.append(d.ser())
        listing.append((rel, ents))

    installed = sum(s for _r, ents in listing for _n, s in ents) or 1
    pkgi.set(PI_ORDER.index("installed-size") + 1, adb.integer(installed))
    pkgi.set(3, adb.blob(b"\0" * 20, nocache=True))   # 包 id 占位，稍后回填
    uid_off = adb.last_off + 1

    pkg = Obj(adb, NPKG)
    pkg.set(PKG_INFO, pkgi.ser())
    pkg.set(PKG_PATHS, adb.vector([0] + paths))
    if scripts:
        so = Obj(adb, NSCR)
        for i, key in enumerate(SC_ORDER, start=1):
            if scripts.get(key):
                so.set(i, adb.blob(scripts[key]))
        pkg.set(PKG_SCRIPTS, so.ser())

    heap = adb.finish(pkg.ser())
    heap[uid_off:uid_off + 20] = hashlib.sha256(bytes(heap)).digest()[:20]

    inner = bytearray(struct.pack("<II", 0x2e424441, SCHEMA_PACKAGE)) + block(BLOCK_ADB, bytes(heap))
    if keyfile:
        kid = pubkey_id(keyfile)
        inner += block(BLOCK_SIG, make_signature(keyfile, kid, SCHEMA_PACKAGE, bytes(heap)))
    for i, (rel, ents) in enumerate(listing, start=1):
        for j, (n, sz) in enumerate(ents, start=1):
            if not sz:
                continue
            with open(os.path.join(rootdir, rel, n) if rel else
                      os.path.join(rootdir, n), "rb") as f:
                inner += block(BLOCK_DATA, struct.pack("<II", i, j) + f.read())
    return bytes(inner)


def save(path, inner, level=6):
    """level=0/"none" 产出未压缩 "ADB." 容器；否则 "ADBd" + raw deflate。"""
    if not level or level == "none":
        out = inner
    else:
        co = zlib.compressobj(int(level), zlib.DEFLATED, -15)
        out = b"ADBd" + co.compress(inner) + co.flush()
    with open(path, "wb") as f:
        f.write(out)
    return len(out)


def main():
    ap = argparse.ArgumentParser(description="生成 APKv3 安装包（供 apk add / LuCI 上传安装）")
    ap.add_argument("--files", required=True, help="载荷根目录（相当于 apk mkpkg --files）")
    ap.add_argument("-o", "--output", required=True)
    ap.add_argument("--name", required=True)
    ap.add_argument("--version", required=True)
    ap.add_argument("--arch", default="noarch")
    ap.add_argument("--description", default="")
    ap.add_argument("--license", default="")
    ap.add_argument("--origin", default="")
    ap.add_argument("--maintainer", default="")
    ap.add_argument("--url", default="")
    ap.add_argument("--depends", action="append", default=[], help="可重复或空格分隔")
    ap.add_argument("--provides", action="append", default=[])
    ap.add_argument("--script", action="append", default=[], help="类型:路径")
    ap.add_argument("--key", default="", help="签名私钥 PEM（EC 或 RSA）；留空则不签名，需 apk add --allow-untrusted")
    ap.add_argument("--level", default="6", help="deflate 级别，none=不压缩")
    a = ap.parse_args()

    def split(vals):
        out = []
        for v in vals:
            out += v.split()
        return out

    scripts = {}
    for s in a.script:
        k, _, p = s.partition(":")
        if k not in SC_ORDER:
            sys.exit("未知脚本类型：%s（可用：%s）" % (k, ",".join(SC_ORDER)))
        with open(p, "rb") as f:
            scripts[k] = f.read()
    info = dict(name=a.name, version=a.version, arch=a.arch, description=a.description,
                license=a.license, origin=a.origin, maintainer=a.maintainer, url=a.url,
                depends=split(a.depends), provides=split(a.provides))
    inner = build(a.files, info, scripts, keyfile=a.key or None)
    n = save(a.output, inner, "none" if a.level == "none" else int(a.level))
    extra = ""
    if a.key:
        extra = "，已用密钥 id %s…" % pubkey_id(a.key).hex()
    print("已生成 %s：内部 %d 字节 / 文件 %d 字节%s" % (a.output, len(inner), n, extra))


if __name__ == "__main__":
    main()

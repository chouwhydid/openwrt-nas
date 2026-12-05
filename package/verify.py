#!/usr/bin/env python3
"""校验生成的 APKv3：结构、哈希规则、签名、载荷内容与源文件一致。

用法： python3 verify.py 包.apk [载荷源目录] [签名私钥.pem]
"""
import hashlib
import os
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import adbparse as P
import mkapk as M


def dd(pairs):
    return dict(pairs) if isinstance(pairs, list) and pairs and isinstance(pairs[0], list) else pairs


apk = sys.argv[1]
src = sys.argv[2] if len(sys.argv) > 2 else None
p = P.parse(apk)
ad, info = p["adb"], dd(p["info"])
paths = [dd(d) for d in p["paths"]]
for d in paths:
    d["acl"] = dd(d.get("acl") or {})
    d["files"] = [dd(f) for f in (d.get("files") or [])]
    for f in d["files"]:
        f["acl"] = dd(f.get("acl") or {})
ok = True


def chk(cond, msg):
    global ok
    print(("  OK  " if cond else "  FAIL") + "  " + msg)
    ok = ok and bool(cond)


print("== 基本信息")
for k in ("name", "version", "arch", "description", "license", "origin", "maintainer", "url",
          "depends", "provides", "installed-size"):
    print("   %-15s %s" % (k, info.get(k)))
chk(info.get("name") and info.get("version") and info.get("arch"), "name/version/arch 齐全")
chk(ad.compat == 0, "adb_hdr.compat == 0")
chk(p["schema"] == "pckg", "schema == pckg")

print("== 目录与文件")
names = [d.get("name") for d in paths]
print("   paths:", names)
chk(names[0] is None, "root 目录节点存在（name=null）")
chk(names[1:] == sorted(names[1:]), "目录按名称升序")
tot = 0
for d in paths:
    tot += len(d["files"])
print("   文件数:", tot)

print("== 数据块与哈希")
datas = {(pi, fi): payload for pi, fi, payload in p["datas"]}
seen = set()
bad = 0
for i, d in enumerate(paths, start=1):
    for j, f in enumerate(d["files"], start=1):
        tgt = f.get("target")
        blob = bytes.fromhex(tgt) if isinstance(tgt, str) else None
        is_link = blob is not None and (struct.unpack("<H", blob[:2])[0] & 0o170000) == 0o120000
        if is_link:
            continue
        if (i, j) not in datas:
            if f.get("size"):
                bad += 1
                print("   缺数据块", d.get("name"), f["name"])
            continue
        seen.add((i, j))
        if hashlib.sha256(datas[(i, j)]).hexdigest() != f.get("hash"):
            bad += 1
            print("   哈希不符", d.get("name"), f["name"])
chk(bad == 0, "每个文件条目的 hash == 对应数据块 sha256")
chk(seen == set(datas), "数据块与文件条目一一对应（无多余块）")

h_off = None
zero = bytearray(p["adbd"])
for i in range(len(zero) - 20):
    if bytes(zero[i:i + 20]) == bytes.fromhex(info["hashes"]):
        zero[i:i + 20] = b"\0" * 20
        h_off = i
        break
chk(h_off is not None, "找到包 id 位置 @%s" % h_off)
chk(hashlib.sha256(bytes(zero)).digest()[:20] == bytes.fromhex(info["hashes"]),
    "包 id == sha256(置零后的 ADB 堆)[:20]")

print("== 脚本")
scripts = dd(p["scripts"] or {})
for k, v in scripts.items():
    first = (v or "").splitlines()[0] if v else ""
    print("   %-14s %d 字节  %s" % (k, len(v or ""), first))
chk("post-install" in scripts, "含 post-install")

print("== 签名")
keyfile = sys.argv[3] if len(sys.argv) > 3 else None
want_id = M.pubkey_id(keyfile) if keyfile else None
if not p["sigs"]:
    chk(keyfile is None, "无 SIG 块（未签名，需 apk add --allow-untrusted）")
for idx, s in enumerate(p["sigs"], start=1):
    chk(s[0] == 0 and s[1] == 4, "SIG#%d sign_ver=0 hash_alg=sha512" % idx)
    if want_id is not None:
        chk(s[2:18] == want_id, "SIG#%d 密钥 id %s 与本密钥一致" % (idx, s[2:18].hex()))
    msg = struct.pack("<I", 0x676b6370) + s[:18] + hashlib.sha512(p["adbd"]).digest()
    mp = tempfile.mktemp(suffix=".msg")
    with open(mp, "wb") as f:
        f.write(msg)
    sp, pp = mp + ".sig", mp + ".pub"
    with open(sp, "wb") as f:
        f.write(s[18:])
    if keyfile:
        pub = subprocess.run(["openssl", "pkey", "-in", keyfile, "-pubout"], capture_output=True)
        if pub.returncode:
            chk(False, "openssl 导出公钥失败：%s" % pub.stderr.decode().strip())
        else:
            with open(pp, "wb") as f:
                f.write(pub.stdout)
            r = subprocess.run(["openssl", "dgst", "-sha512", "-verify", pp,
                                "-signature", sp, mp], capture_output=True)
            chk(r.returncode == 0, "SIG#%d 签名可用公钥验证（openssl: %s）" % (
                idx, (r.stdout.decode() + r.stderr.decode()).strip()))
    for tmp in (mp, sp, pp):
        if os.path.exists(tmp):
            os.unlink(tmp)

if src:
    print("== 与源文件比对内容")
    stage = {}
    for i, d in enumerate(paths, start=1):
        for j, f in enumerate(d["files"], start=1):
            rel = (d.get("name") or "") + "/" + f["name"]
            tgt = f.get("target")
            if isinstance(tgt, str) and (struct.unpack("<H", bytes.fromhex(tgt)[:2])[0] & 0o170000) == 0o120000:
                continue
            if (i, j) in datas:
                stage["/" + rel] = datas[(i, j)]
    same = True
    for path, content in sorted(stage.items()):
        origin = os.path.join(src, path.lstrip("/"))
        if not os.path.exists(origin):
            print("   源文件不存在：", path)
            same = False
            continue
        with open(origin, "rb") as fh:
            if fh.read() != content:
                print("   内容不一致：", path)
                same = False
    chk(same, "载荷内容与项目源文件逐字节一致（%d 个文件）" % len(stage))
    listed = [l for l in stage if l.endswith(".list")]
    if listed:
        want = sorted(k for k in stage if k != listed[0])
        got = sorted(x for x in stage[listed[0]].decode().split() if x)
        chk(want == got, ".list 清单与实际文件一致")

print("\n结论：", "全部通过" if ok else "存在问题")
sys.exit(0 if ok else 1)

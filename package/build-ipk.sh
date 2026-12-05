#!/bin/sh
# 【仅旧固件用】构建 opkg 安装包 .ipk
#
# ImmortalWrt 25.12 / OpenWrt 25.x 已改用 apk(v3)，.ipk 装不上（apk 会报 v2 格式错误）。
# GL-MT3000 + ImmortalWrt 25.12.2 请用： sh package/build-apk.sh
# 本脚本只给仍在用 opkg 的固件（如 ImmortalWrt 24.10、旧版 GL.iNet 官方固件）备用。
#
#   sh build-ipk.sh                                  # GL-MT3000 / ImmortalWrt 25.12
#   sh build-ipk.sh --arch-name all                   # 架构串不确定时（opkg 一律接受 all）
#   sh build-ipk.sh --binary ../binary/linux-arm64-filebrowser
#   sh build-ipk.sh --version 1.1 --out ../dist
#
# 依赖：tar + gzip + python3（python3 只用于生成 ar 容器与自校验，不在路由器上运行）
set -u

here=$(cd "$(dirname "$0")" && pwd)
ROOT_DIR=$(cd "$here/.." && pwd)

PKG=gl-inet-nas
VERSION=1.0
ARCH=arm64                     # filebrowser 发布文件的架构名
OPKG_ARCH=aarch64_cortex-a53   # ImmortalWrt 25.12.2 mediatek/filogic 的 arch_packages
BINARY=""
OUT_DIR="$ROOT_DIR/dist"

say() { echo "==> $*"; }
die() { echo "xx  $*" >&2; exit 1; }

while [ $# -gt 0 ]; do
	case "$1" in
	--arch) ARCH="${2:-}"; shift 2 ;;
	--arch-name) OPKG_ARCH="${2:-}"; shift 2 ;;
	--binary) BINARY="${2:-}"; shift 2 ;;
	--version) VERSION="${2:-}"; shift 2 ;;
	--out) OUT_DIR="${2:-}"; shift 2 ;;
	-h | --help)
		sed -n '2,10p' "$0"
		exit 0
		;;
	*) die "未知参数：$1" ;;
	esac
done

say "包名 $PKG 版本 $VERSION 架构 $OPKG_ARCH"

for need in files/etc/init.d/nas-web files/etc/hotplug.d/block/99-nas-web nasctl README.md; do
	[ -f "$ROOT_DIR/$need" ] || die "缺少 $ROOT_DIR/$need"
done
command -v python3 >/dev/null 2>&1 || die "本机需要 python3 才能打 ar 容器"

if [ -z "$BINARY" ]; then
	for c in "$ROOT_DIR/binary/linux-$ARCH-filebrowser" "$ROOT_DIR/binary/linux-$ARCH-filebrowser.tar.gz"; do
		[ -f "$c" ] && {
			BINARY=$c
			break
		}
	done
fi
[ -n "$BINARY" ] && [ -f "$BINARY" ] || die "找不到 ARM64 二进制：先跑 sh pre-download.sh，或用 --binary 指定"

sha() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$1" | awk '{print $1}'
	else
		shasum -a 256 "$1" | awk '{print $1}'
	fi
}

WORK=$(mktemp -d /tmp/ipk-build.XXXXXX) || die "无法创建临时目录"
trap 'rm -rf "$WORK"' EXIT INT TERM
DATA="$WORK/data"
CTRL="$WORK/control"
mkdir -p "$DATA/usr/bin" "$DATA/usr/share/doc/gl-inet-nas" "$DATA/etc/init.d" "$DATA/etc/hotplug.d/block" "$DATA/etc/nas-web" "$CTRL"

# ---------- 1. data 载荷 ----------
say "准备引擎二进制：$BINARY"
case "$BINARY" in
*.tar.gz | *.tgz)
	mkdir -p "$WORK/unpack"
	tar -xzf "$BINARY" -C "$WORK/unpack" || die "解压失败"
	[ -f "$WORK/unpack/filebrowser" ] || die "压缩包内没有 filebrowser"
	cp "$WORK/unpack/filebrowser" "$DATA/usr/bin/filebrowser"
	;;
*) cp "$BINARY" "$DATA/usr/bin/filebrowser" ;;
esac
head -c 4 "$DATA/usr/bin/filebrowser" | grep -aq 'ELF' || die "二进制不是 ELF 可执行文件"

cp "$ROOT_DIR/nasctl" "$DATA/usr/bin/nasctl"
cp "$ROOT_DIR/files/etc/init.d/nas-web" "$DATA/etc/init.d/nas-web"
cp "$ROOT_DIR/files/etc/hotplug.d/block/99-nas-web" "$DATA/etc/hotplug.d/block/99-nas-web"
cp "$ROOT_DIR/files/etc/nas-web/nas-web.conf.example" "$DATA/etc/nas-web/nas-web.conf.example"
cp "$ROOT_DIR/README.md" "$DATA/usr/share/doc/gl-inet-nas/README.md"
chmod 755 "$DATA/usr/bin/filebrowser" "$DATA/usr/bin/nasctl" "$DATA/etc/init.d/nas-web" "$DATA/etc/hotplug.d/block/99-nas-web"
chmod 644 "$DATA/etc/nas-web/nas-web.conf.example" "$DATA/usr/share/doc/gl-inet-nas/README.md"

# ---------- 2. control 载荷 ----------
cat >"$CTRL/control" <<EOF
Package: $PKG
Version: $VERSION-r1
Depends:
Source: native
Section: net
Maintainer: Qoder <local@qoder.invalid>
Architecture: $OPKG_ARCH
Description: 局域网轻 NAS 网页服务（filebrowser 引擎）
 GL.iNet GL-MT3000 + USB 硬盘的轻量 NAS：图片相册缩略图、视频在线播放、
 文件上传下载与多账号权限。浏览器访问 http://<路由器IP>:8080 。
 安装后自动探测硬盘挂载点、生成 admin 账号、注册开机自启与硬盘热插拔。
 运维命令： nasctl status / nasctl help 。上游 filebrowser 已归档，仅供内网使用。
EOF

cat >"$CTRL/postinst" <<'SCRIPT'
#!/bin/sh
# 安装后：探测硬盘 -> 写配置 -> 建管理员 -> 启动（任何情况都返回 0，不阻断 opkg）
set -u
BIN=/usr/bin/filebrowser
CONF=/etc/nas-web/nas-web.conf
DB=/etc/nas-web/filebrowser.db
SVC=/etc/init.d/nas-web
ADMIN=${NAS_ADMIN_USER:-admin}
WANT_PORT=${NAS_ADMIN_PORT:-8080}
THREADS=${NAS_ADMIN_THREADS:-2}
say() { echo "[gl-inet-nas] $*"; }
warn() { echo "[gl-inet-nas] !! $*" >&2; }

gen_pass() {
	_p=$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 14)
	[ -n "$_p" ] || _p="gl$(date +%M%S)k7q2"
	echo "$_p"
}

chmod 755 "$BIN" /usr/bin/nasctl "$SVC" /etc/hotplug.d/block/99-nas-web 2>/dev/null

if ! "$BIN" version >/dev/null 2>&1; then
	warn "$BIN 在本机（$(uname -m)）上无法执行：这个 .ipk 是给 ARM64 机型打的。"
	warn "程序不会启动。如需其它架构，请用 install.sh --file 指定对应二进制安装。"
	exit 0
fi

detect_root() {
	dr_best=""
	dr_kb=0
	while read -r dev mnt fst rest; do
		case "$mnt" in
			/ | /overlay | /rom | /tmp | /dev | /proc | /sys | /mnt/data) continue ;;
		esac
		case "$dev" in
			/dev/sd[a-z][0-9] | /dev/sd[a-z][0-9][0-9] | /dev/mmcblk[0-9]p[0-9] | /dev/nvme[0-9]n[0-9]p[0-9]) ;;
			*) continue ;;
		esac
		kb=$(df -k "$mnt" 2>/dev/null | awk 'NR==2{print $2}')
		[ -n "$kb" ] || continue
		[ "$kb" -gt "$dr_kb" ] && {
			dr_kb=$kb
			dr_best=$mnt
		}
	done </proc/mounts
	echo "$dr_best"
}

port_free() {
	_ph=$(printf '%04X' "$1" 2>/dev/null) || return 0
	! grep -qi ":$_ph .* 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

ROOT=""
[ -f "$CONF" ] && . "$CONF" 2>/dev/null
ROOT=${NAS_ROOT:-}
[ -n "$ROOT" ] && [ -d "$ROOT" ] || ROOT=$(detect_root)
if [ -z "$ROOT" ]; then
	warn "未检测到已挂载的 USB 硬盘，先用默认 /mnt/sda1。插好硬盘后执行："
	warn "  nasctl set NAS_ROOT /mnt/sda1 ; nasctl restart"
	ROOT=/mnt/sda1
fi

PORT=$WANT_PORT
n=0
while ! port_free "$PORT"; do
	PORT=$((PORT + 1))
	n=$((n + 1))
	[ $n -ge 20 ] && {
		PORT=$WANT_PORT
		break
	}
done
[ "$PORT" != "$WANT_PORT" ] && say "端口 $WANT_PORT 被占用，改用 $PORT"

CACHE="$ROOT/.nas-web-cache"
mkdir -p /etc/nas-web
cat >"$CONF" <<EOC
# /etc/nas-web/nas-web.conf — gl-inet-nas 配置（opkg 安装时生成）
# 改完执行： nasctl restart
NAS_ROOT=$ROOT
NAS_ADDR=0.0.0.0
NAS_PORT=$PORT
NAS_BIN=$BIN
NAS_DB=$DB
NAS_CACHE_DIR=$CACHE
NAS_IMAGE_PROCESSORS=$THREADS
NAS_NICE=10
NAS_EXTRA_FLAGS=
EOC
say "写入 $CONF（根目录 $ROOT，端口 $PORT）"

if [ ! -f "$DB" ]; then
	PASSWORD=$(gen_pass)
	OK=1
	"$BIN" -d "$DB" config init -r "$ROOT" -a 0.0.0.0 -p "$PORT" \
		--minimumPasswordLength 12 --hideDotfiles --locale zh-cn \
		--branding.name GL-NAS --branding.disableExternal >"$DB.init.log" 2>&1 || OK=0
	[ "$OK" = 1 ] && "$BIN" -d "$DB" users add "$ADMIN" "$PASSWORD" \
		--perm.admin --scope / --hideDotfiles --locale zh-cn --viewMode mosaic >"$DB.user.log" 2>&1 || OK=0
	if [ "$OK" = 1 ]; then
		echo "$PASSWORD" >/tmp/gl-inet-nas-pass.txt
		chmod 600 /tmp/gl-inet-nas-pass.txt
		say "已创建管理员 $ADMIN ，初始密码： $PASSWORD"
		say "（也写在 /tmp/gl-inet-nas-pass.txt；登录后请尽快 nasctl passwd 修改）"
	else
		warn "账号初始化失败："
		tail -n 5 "$DB.init.log" "$DB.user.log" 2>/dev/null
		warn "手动补救： rm -f $DB 然后 opkg remove --force-reinstall 重装，或参考 /usr/share/doc/gl-inet-nas/README.md"
	fi
	rm -f "$DB.init.log" "$DB.user.log"
else
	say "沿用已存在的账号数据库 $DB"
fi
chmod 700 /etc/nas-web 2>/dev/null
chmod 600 "$DB" 2>/dev/null

"$SVC" enable 2>/dev/null || warn "开机自启设置失败"
if [ -d "$ROOT" ]; then
	"$SVC" start 2>/dev/null || warn "服务未能立即启动（硬盘可能还没挂载），插入硬盘后 hotplug 会自动拉起"
else
	say "目录 $ROOT 不存在，等硬盘插入后由 hotplug 自动启动"
fi

LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null)
[ -n "$LAN_IP" ] || LAN_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
[ -n "$LAN_IP" ] || LAN_IP=192.168.8.1
say "=============================================="
say "  访问地址  http://$LAN_IP:$PORT"
say "  用户名    $ADMIN"
say "  运维      nasctl status | nasctl logs | nasctl help"
say "  说明书    /usr/share/doc/gl-inet-nas/README.md"
say "=============================================="
exit 0
SCRIPT

cat >"$CTRL/prerm" <<'SCRIPT'
#!/bin/sh
[ -x /etc/init.d/nas-web ] && {
	/etc/init.d/nas-web stop 2>/dev/null
	/etc/init.d/nas-web disable 2>/dev/null
}
exit 0
SCRIPT

cat >"$CTRL/postrm" <<'SCRIPT'
#!/bin/sh
# opkg remove 后清理：程序、服务、账号数据库。硬盘里的照片/视频一律不动。
rm -f /etc/rc.d/S99nas-web /etc/rc.d/K10nas-web
rm -f /etc/init.d/nas-web /etc/hotplug.d/block/99-nas-web
rm -f /usr/bin/nasctl /usr/bin/filebrowser /tmp/gl-inet-nas-pass.txt
rm -rf /etc/nas-web /usr/share/doc/gl-inet-nas
echo "[gl-inet-nas] 已卸载。缩略图缓存（硬盘上的 .nas-web-cache）如需清理请手动删除。"
exit 0
SCRIPT
chmod 755 "$CTRL/postinst" "$CTRL/prerm" "$CTRL/postrm"

find "$WORK" -name '._*' -delete 2>/dev/null
find "$WORK" -name '.DS_Store' -delete 2>/dev/null

# ---------- 3. tar + gzip ----------
pack() { # dir out
	_p_src=$1
	_p_out=$2
	tar --format=ustar --owner=0 --group=0 --numeric-owner \
		${TAR_NO_XATTRS:---no-xattrs} -cf "$WORK/body.tar" -C "$_p_src" . ||
		tar -cf "$WORK/body.tar" -C "$_p_src" . || die "打包 $_p_src 失败"
	COPYFILE_DISABLE=1 gzip -c -9 -n <"$WORK/body.tar" >"$_p_out" || die "gzip 失败"
	rm -f "$WORK/body.tar"
}
say "生成 control.tar.gz 与 data.tar.gz"
pack "$CTRL" "$WORK/control.tar.gz"
pack "$DATA" "$WORK/data.tar.gz"

printf '2.0\n' >"$WORK/debian-binary"

# ---------- 4. ar 容器 ----------
mkdir -p "$OUT_DIR" || die "无法创建 $OUT_DIR"
OUT="$OUT_DIR/${PKG}_${VERSION}_$OPKG_ARCH.ipk"
rm -f "$OUT"
python3 - "$WORK" "$OUT" <<'PY'
import os, sys, time
work, out = sys.argv[1], sys.argv[2]
now = str(int(os.environ.get("SOURCE_DATE_EPOCH", time.time())))
with open(out, "wb") as f:
    f.write(b"!<arch>\n")
    for name in ("debian-binary", "control.tar.gz", "data.tar.gz"):
        blob = open(os.path.join(work, name), "rb").read()
        f.write("%-16s%-12s%-6s%-6s%-8s%-10s`\n" % (name + "/", now, "0", "0", "100644", str(len(blob))).encode())
        f.write(blob)
        if len(blob) % 2:
            f.write(b"\n")
PY
[ -s "$OUT" ] || die "生成 $OUT 失败"

# ---------- 5. 自校验（解析 ar + 两个 tar 的条目与权限）----------
say "校验安装包结构"
python3 - "$OUT" <<'PY'
import gzip, io, sys, tarfile

path = sys.argv[1]
raw = open(path, "rb").read()
assert raw[:8] == b"!<arch>\n", "缺少 ar magic"
off, members = 8, {}
while off + 60 <= len(raw):
    hdr = raw[off:off + 60].decode("ascii", "replace")
    name = hdr[0:16].strip().rstrip("/")
    size = int(hdr[48:58].strip())
    assert hdr[58:60] == "`\n", "成员头结束符错误: %r" % hdr[58:60]
    members[name] = raw[off + 60: off + 60 + size]
    off += 60 + size + (size % 2)

for need in ("debian-binary", "control.tar.gz", "data.tar.gz"):
    assert need in members, "缺少成员 " + need
assert members["debian-binary"].strip() == b"2.0", "debian-binary 内容错误"
print("  成员：", ", ".join("%s(%dKB)" % (k, len(v) // 1024) for k, v in members.items()))

def listing(blob):
    with tarfile.open(fileobj=io.BytesIO(gzip.decompress(blob)), mode="r:gz") as t:
        return {m.name: (oct(m.mode & 0o777), m.size) for m in t.getmembers() if m.isfile()}

ctrl = listing(members["control.tar.gz"])
data = listing(members["data.tar.gz"])
for need in ("./control", "./postinst", "./prerm", "./postrm"):
    assert need in ctrl, "control.tar.gz 缺少 " + need
for need in ("./usr/bin/filebrowser", "./usr/bin/nasctl", "./etc/init.d/nas-web",
             "./etc/hotplug.d/block/99-nas-web", "./usr/share/doc/gl-inet-nas/README.md"):
    assert need in data, "data.tar.gz 缺少 " + need
for n in ("./postinst", "./prerm", "./postrm"):
    assert int(ctrl[n][0], 8) & 0o100, n + " 应该可执行"
for n in ("./usr/bin/filebrowser", "./usr/bin/nasctl", "./etc/init.d/nas-web", "./etc/hotplug.d/block/99-nas-web"):
    mode, size = data[n]
    assert int(mode, 8) & 0o100, n + " 权限位缺少可执行"
print("  control 条目：", len(ctrl), "| data 条目：", len(data))
print("  filebrowser:", data["./usr/bin/filebrowser"][1] // 1024 // 1024, "MB")
PY

SIZE=$(wc -c <"$OUT" | tr -d ' ')
SUM=$(sha "$OUT")
say "产物： $OUT"
say "  大小 $((SIZE / 1024 / 1024))MB ($SIZE 字节)"
say "  sha256 ${SUM%% *}"
cat <<EOF

安装方式（任选其一）：
  A) LuCI 界面：系统 → 软件包 → 「上传软件包…」，选 ${PKG}_${VERSION}_$OPKG_ARCH.ipk
     （新版 LuCI 该页可能叫「包管理器」；安装输出里会打印访问地址和初始密码）
     界面里看不到密码就 ssh 执行 nasctl passwd admin 重置
  B) 命令行： scp $OUT root@192.168.8.1:/tmp/ && ssh root@192.168.8.1 'opkg install /tmp/${PKG}_${VERSION}_$OPKG_ARCH.ipk'
  C) 卸载：    LuCI 里移除，或 opkg remove $PKG
EOF

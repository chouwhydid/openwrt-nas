#!/bin/sh
# GL.iNet GL-MT3000 轻 NAS 安装脚本（ImmortalWrt / OpenWrt, aarch64）
#
# 用法： sh install.sh [选项]
#      sh install.sh --help
set -u

FB_VERSION="2.63.23"
BRAND="GL-NAS"
GH_BASE="https://github.com/filebrowser/filebrowser/releases/download"
# filebrowser（Go）在 HOME/USER 缺失时会回退去 exec getent，BusyBox 没有这个 applet
[ -n "${HOME:-}" ] || HOME=/root
[ -n "${USER:-}" ] || USER=$(id -un 2>/dev/null || echo root)
export HOME USER
ASSET=""
MIRROR=""
BIN_URL=""
BIN_FILE=""
ROOT=""
PORT="8080"
ADDR="0.0.0.0"
USER_NAME="admin"
PASSWORD=""
CACHE=""
THREADS="2"
YES="0"
RESET_DB="0"
FORCE_BIN="0"

PKG_DIR=$(cd "$(dirname "$0")" && pwd)
INIT_SRC="$PKG_DIR/files/etc/init.d/nas-web"
HOTPLUG_SRC="$PKG_DIR/files/etc/hotplug.d/block/99-nas-web"
CTL_SRC="$PKG_DIR/nasctl"
LUCI_SRC="$PKG_DIR/files/usr"
WWW_SRC="$PKG_DIR/files/www"

DB=/etc/nas-web/filebrowser.db
BIN=/usr/bin/filebrowser
TMP=/tmp/nas-web-install

say() { echo "==> $*"; }
warn() { echo "!!  $*" >&2; }
die() { echo "xx  $*" >&2; exit 1; }

# 下载：curl 优先，退回 wget
fetch() {
	_c_url=$1
	_c_dst=$2
	if command -v curl >/dev/null 2>&1; then
		curl -fsSL --connect-timeout 20 --retry 2 -o "$_c_dst" "$_c_url"
	elif command -v wget >/dev/null 2>&1; then
		wget -q -O "$_c_dst" "$_c_url"
	else
		return 127
	fi
}

gen_pass() {
	_p=$(tr -dc 'A-Za-z0-9' </dev/urandom 2>/dev/null | head -c 14)
	[ -n "$_p" ] || _p="nas$(( $(date +%s) % 999999 ))x7"
	echo "$_p"
}

# 端口是否处于 LISTEN（state 0A）
port_listening() {
	_hex=$(printf '%04X' "$1" 2>/dev/null) || return 1
	grep -qi ":$_hex .* 0A " /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

install_file() { # src dst mode
	if command -v install >/dev/null 2>&1; then
		install -m "$3" "$1" "$2"
	else
		cp "$1" "$2" && chmod "$3" "$2"
	fi
}

usage() {
	cat <<'EOF'
用法： sh install.sh [选项]

  --root PATH        服务根目录（移动硬盘挂载点）。留空自动探测最大的外接盘
  --port N           监听端口，默认 8080
  --addr ADDR        监听地址，默认 0.0.0.0（局域网可访问）
  --user NAME        管理员用户名，默认 admin
  --password PASS    管理员密码（>=12 位），留空则随机生成并打印
  --version V        filebrowser 版本，默认 2.63.23
  --mirror PREFIX    GitHub 加速前缀，如 https://ghproxy.net/
  --url URL          自定义下载地址（可换 FileBrowser Quantum 等衍生版）
  --file PATH        使用路由器上已有的二进制，跳过下载
  --cache PATH       缩略图缓存目录，默认 <root>/.nas-web-cache
  --threads N        缩略图线程数，默认 2
  --brand NAME       网页显示名称，默认 GL-NAS
  --reset-db         删除旧数据库重建（丢失账号与分享链接）
  --force-bin        版本相同也重新安装二进制
  --yes, -y          非交互模式
EOF
	exit 1
}

while [ $# -gt 0 ]; do
	case "$1" in
		--root) ROOT="${2:-}"; shift 2 ;;
		--port) PORT="${2:-}"; shift 2 ;;
		--addr) ADDR="${2:-}"; shift 2 ;;
		--user) USER_NAME="${2:-}"; shift 2 ;;
		--password) PASSWORD="${2:-}"; shift 2 ;;
		--version) FB_VERSION="${2:-}"; shift 2 ;;
		--mirror) MIRROR="${2:-}"; shift 2 ;;
		--url) BIN_URL="${2:-}"; shift 2 ;;
		--file) BIN_FILE="${2:-}"; shift 2 ;;
		--cache) CACHE="${2:-}"; shift 2 ;;
		--threads) THREADS="${2:-}"; shift 2 ;;
		--brand) BRAND="${2:-}"; shift 2 ;;
		--reset-db) RESET_DB=1; shift ;;
		--force-bin) FORCE_BIN=1; shift ;;
		--yes | -y) YES=1; shift ;;
		-h | --help) usage ;;
		*) die "未知参数：$1（sh install.sh --help 查看用法）" ;;
	esac
done

confirm() {
	[ "$YES" = 1 ] && return 0
	printf "%s [y/N] " "$1"
	read ans
	case "$ans" in
		y | Y | yes | YES) return 0 ;;
		*) return 1 ;;
	esac
}

# ---------- 1. 环境检查 ----------
[ "$(id -u)" = 0 ] || die "请用 root 登录路由器后执行本脚本"
[ -f /etc/openwrt_release ] || warn "不像 OpenWrt/ImmortalWrt，继续尝试"
[ -f "$INIT_SRC" ] && [ -f "$CTL_SRC" ] || die "文件不完整，请在解压后的插件目录内运行 install.sh"

ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
	aarch64 | arm64) ARCH=arm64 ;;
	armv7* | armv8*) ARCH=armv7 ;;
	x86_64) ARCH=amd64 ;;
	i[346]86) ARCH=386 ;;
	mips*) die "上游没有 MIPS 二进制，本机型（MT7981/ARM64）不受影响；如是其它路由器请自行交叉编译" ;;
	*) die "未识别的 CPU 架构：$ARCH_RAW" ;;
esac
say "CPU 架构：$ARCH_RAW -> linux-$ARCH"

AVAIL_KB=$(df -k / 2>/dev/null | awk 'NR==2{print $4}')
if [ "${AVAIL_KB:-0}" -lt 40960 ]; then
	warn "路由器 overlay 仅剩 $((AVAIL_KB / 1024))MB（需约 40MB）"
	confirm "仍要继续？" || die "已取消"
fi

case "$PORT" in '' | *[!0-9]*) die "端口必须是数字" ;; esac
[ "$PORT" -ge 1 ] && [ "$PORT" -le 65535 ] || die "端口范围 1-65535"
case "$THREADS" in '' | *[!0-9]*) die "--threads 必须是数字" ;; esac
if [ "$PORT" = 80 ] || [ "$PORT" = 443 ]; then
	warn "端口 $PORT 通常被路由器管理页占用"
	confirm "仍要用 $PORT？" || die "已取消"
fi

# ---------- 2. 确定存储目录 ----------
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
		if [ "$kb" -gt "$dr_kb" ]; then
			dr_kb=$kb
			dr_best=$mnt
		fi
	done </proc/mounts
	echo "$dr_best"
}

if [ -z "$ROOT" ]; then
	ROOT=$(detect_root)
	[ -n "$ROOT" ] || die "未检测到已挂载的 USB 硬盘。执行 cat /proc/mounts 确认挂载点，或用 --root 指定"
fi
DETECT_MB=$(df -k "$ROOT" 2>/dev/null | awk 'NR==2{print int($2/1024)}')
[ -d "$ROOT" ] || die "目录不存在：$ROOT"
case "$ROOT" in
	/*) ;;
	*) die "--root 必须是绝对路径" ;;
esac
case "$ROOT$CACHE" in
	*' '*) die "路径不能包含空格（procd 参数传递限制）" ;;
esac
say "存储目录：$ROOT（${DETECT_MB:-?}MB）"

MNT_LINE=$(awk -v r="$ROOT" '($2==r || index(r,$2"/")==1) && $1 ~ /^\/dev\// {print $1" -> "$2" "$3; exit}' /proc/mounts)
if [ -z "$MNT_LINE" ]; then
	warn "$ROOT 不是块设备挂载点，请确认硬盘已正确挂载"
else
	say "挂载信息：$MNT_LINE"
	case "$MNT_LINE" in
		*ntfs* | *exfat* | *fuse*) warn "NTFS/exFAT 文件系统权限与性能较差，推荐 ext4（数据需先备份再格式化）" ;;
	esac
fi
[ -n "$CACHE" ] || CACHE="$ROOT/.nas-web-cache"

# ---------- 3. 取得二进制 ----------
mkdir -p "$TMP" || die "无法创建 $TMP"
NEW_BIN="$TMP/filebrowser"
NEED_DL=1

if [ -n "$BIN_FILE" ]; then
	[ -f "$BIN_FILE" ] || die "本地文件不存在：$BIN_FILE"
	ASSET=$(basename "$BIN_FILE")
	cp "$BIN_FILE" "$NEW_BIN" || die "复制失败"
	NEED_DL=0
elif [ "$FORCE_BIN" = 0 ] && [ -x "$BIN" ]; then
	CUR_V=$("$BIN" version 2>/dev/null | head -n1 | tr -cd '0-9.')
	if [ "$CUR_V" = "$FB_VERSION" ]; then
		say "已安装 filebrowser $CUR_V，跳过下载（--force-bin 可强制重装）"
		NEED_DL=0
	fi
fi

if [ "$NEED_DL" = 1 ]; then
	if [ -n "$BIN_URL" ]; then
		URLS="$BIN_URL"
		ASSET=$(basename "$BIN_URL")
	else
		ASSET="linux-$ARCH-filebrowser.tar.gz"
		RAW_URL="$GH_BASE/v$FB_VERSION/$ASSET"
		if [ -n "$MIRROR" ]; then
			URLS="$MIRROR$RAW_URL $RAW_URL"
		else
			URLS="$RAW_URL"
		fi
	fi

	OK_URL=""
	for u in $URLS; do
		say "下载 $u"
		if fetch "$u" "$TMP/dl.bin"; then
			OK_URL=$u
			break
		fi
		warn "下载失败"
	done
	[ -n "$OK_URL" ] || die "下载失败。国内网络请加 --mirror https://ghproxy.net/ ；或本机下载后用 deploy.sh 一并传到路由器再用 --file 指定"

	# 校验 sha256（仅官方发布；拿不到校验文件则跳过）
	if [ -z "$BIN_URL" ]; then
		CK_NAME="filebrowser_${FB_VERSION}_checksums.txt"
		CK_URL="${OK_URL%$ASSET}$CK_NAME"
		if fetch "$CK_URL" "$TMP/sums.txt" && [ -s "$TMP/sums.txt" ]; then
			WANT=$(grep -E "[[:space:]]$ASSET\$" "$TMP/sums.txt" | awk '{print $1}' | head -n1)
			GOT=$(sha256sum "$TMP/dl.bin" 2>/dev/null | awk '{print $1}')
			if [ -n "$WANT" ] && [ -n "$GOT" ]; then
				[ "$GOT" = "$WANT" ] || die "sha256 校验不匹配，下载内容可能被篡改或损坏"
				say "sha256 校验通过"
			else
				warn "无法完成 sha256 校验（缺 sha256sum 或校验记录）"
			fi
		else
			warn "校验文件不可用，跳过 sha256 校验"
		fi
	fi

	case "$ASSET" in
	*.tar.gz | *.tgz)
		tar -xzf "$TMP/dl.bin" -C "$TMP" || die "解压失败"
		[ -f "$NEW_BIN" ] || die "压缩包内未找到 filebrowser"
		;;
	*.zip)
		command -v unzip >/dev/null 2>&1 || die "解压 zip 需要 unzip"
		unzip -o "$TMP/dl.bin" -d "$TMP" >/dev/null || die "解压失败"
		[ -f "$NEW_BIN" ] || die "压缩包内未找到 filebrowser"
		;;
	*) cp "$TMP/dl.bin" "$NEW_BIN" || die "写入失败" ;;
	esac
fi

if [ -f "$NEW_BIN" ]; then
	head -c 4 "$NEW_BIN" | grep -aq 'ELF' ||
		die "$NEW_BIN 不是 ELF 可执行文件（可能取到了 HTML 报错页或架构不对）"
	SIZE_MB=$(( $(wc -c <"$NEW_BIN") / 1024 / 1024 ))
	say "二进制就绪：${SIZE_MB}MB（静态链接，可直接在 musl 上运行）"
fi

# ---------- 4. 落地文件 ----------
if /etc/init.d/nas-web running 2>/dev/null; then
	say "停止运行中的服务"
	/etc/init.d/nas-web stop
fi

mkdir -p /etc/nas-web
if [ "$NEED_DL" = 1 ] || [ ! -x "$BIN" ]; then
	install_file "$NEW_BIN" "$BIN" 755 || die "安装二进制到 $BIN 失败"
fi
[ -x "$BIN" ] || die "$BIN 不可执行"

# 配置写入 UCI（/etc/config/nas-web），与 LuCI 管理页共用一份
if [ -f /etc/nas-web/nas-web.conf ]; then
	cp /etc/nas-web/nas-web.conf /etc/nas-web/nas-web.conf.bak
	say "旧扁平配置已备份 /etc/nas-web/nas-web.conf.bak"
fi
mkdir -p /etc/config
uci -q show nas-web >/dev/null 2>&1 || printf "config nas 'main'\n" >/etc/config/nas-web ||
	die "无法创建 /etc/config/nas-web"
uci -q set nas-web.main.root="$ROOT"
uci -q set nas-web.main.addr="$ADDR"
uci -q set nas-web.main.port="$PORT"
uci -q set nas-web.main.bin="$BIN"
uci -q set nas-web.main.db="$DB"
uci -q set nas-web.main.cache_dir="$CACHE"
uci -q set nas-web.main.threads="$THREADS"
uci -q set nas-web.main.nice="10"
uci -q set nas-web.main.extra_flags=""
uci -q commit nas-web || die "uci commit 失败（/etc/config/nas-web 不可写？）"
say "写入 /etc/config/nas-web（LuCI 管理页读写同一份）"

install_file "$INIT_SRC" /etc/init.d/nas-web 755 || die "安装 init 脚本失败"
mkdir -p /etc/hotplug.d/block
install_file "$HOTPLUG_SRC" /etc/hotplug.d/block/99-nas-web 755 || die "安装 hotplug 脚本失败"
install_file "$CTL_SRC" /usr/bin/nasctl 755 || die "安装 nasctl 失败"
say "已安装 /etc/init.d/nas-web、/etc/hotplug.d/block/99-nas-web、/usr/bin/nasctl"

# LuCI 管理页（NAS → 轻 NAS）：菜单/ACL/ucitrack + 设置/状态两个视图
if [ -d "$LUCI_SRC" ]; then
	mkdir -p /usr/share/luci/menu.d /usr/share/rpcd/acl.d /usr/share/ucitrack
	install_file "$LUCI_SRC/share/luci/menu.d/luci-app-nas-web.json" \
		/usr/share/luci/menu.d/luci-app-nas-web.json 644 || die "安装 menu.d 失败"
	install_file "$LUCI_SRC/share/rpcd/acl.d/luci-app-nas-web.json" \
		/usr/share/rpcd/acl.d/luci-app-nas-web.json 644 || die "安装 acl.d 失败"
	[ -f "$LUCI_SRC/share/ucitrack/luci-app-nas-web.json" ] &&
		install_file "$LUCI_SRC/share/ucitrack/luci-app-nas-web.json" \
			/usr/share/ucitrack/luci-app-nas-web.json 644
	say "已安装 LuCI 菜单 / ACL / ucitrack"
fi
if [ -d "$WWW_SRC" ]; then
	mkdir -p /www/luci-static/resources/view/nas-web
	install_file "$WWW_SRC/luci-static/resources/view/nas-web/settings.js" \
		/www/luci-static/resources/view/nas-web/settings.js 644 || die "安装 settings.js 失败"
	install_file "$WWW_SRC/luci-static/resources/view/nas-web/status.js" \
		/www/luci-static/resources/view/nas-web/status.js 644 || die "安装 status.js 失败"
	say "已安装 LuCI 视图（设置 / 状态）"
	/etc/init.d/rpcd restart 2>/dev/null && say "已重启 rpcd 使 LuCI 生效"
fi

# ---------- 5. 管理员账号 ----------
GEN_PWD=0
if [ "$RESET_DB" = 1 ] && [ -f "$DB" ]; then
	confirm "将删除现有数据库（账号、分享链接、全部设置丢失），确定？" || die "已取消"
	rm -f "$DB"
	rm -f /tmp/gl-inet-nas-pass.txt
fi

if [ ! -f "$DB" ]; then
	if [ -z "$PASSWORD" ]; then
		PASSWORD=$(gen_pass)
		GEN_PWD=1
	else
		[ ${#PASSWORD} -ge 12 ] || die "密码至少 12 位"
	fi
	say "初始化管理员账号 $USER_NAME"
	if ! "$BIN" -d "$DB" config init \
		-r "$ROOT" -a "$ADDR" -p "$PORT" \
		--minimumPasswordLength 12 \
		--hideDotfiles \
		--locale zh-cn \
		--branding.name "$BRAND" \
		--branding.disableExternal >"$TMP/init.log" 2>&1; then
		tail -n 5 "$TMP/init.log" >&2
		die "config init 失败"
	fi
	if ! "$BIN" -d "$DB" users add "$USER_NAME" "$PASSWORD" \
		--perm.admin --scope / --hideDotfiles --locale zh-cn --viewMode mosaic >"$TMP/user.log" 2>&1; then
		tail -n 5 "$TMP/user.log" >&2
		rm -f "$DB" # 回滚半成品数据库，便于改对密码后重跑
		die "创建管理员账号失败：密码需 >=12 位且不能是常见弱密码（如 12345678、Aa12345678 这类）"
	fi
else
	say "数据库已存在，沿用现有账号（需重建请加 --reset-db）"
fi
chmod 700 /etc/nas-web
chmod 600 "$DB"

# ---------- 6. 启动自检 ----------
/etc/init.d/nas-web enable 2>/dev/null || warn "设置开机自启失败，请手动检查 /etc/rc.d"
/etc/init.d/nas-web start || warn "服务启动失败"

i=0
while [ $i -lt 15 ]; do
	port_listening "$PORT" && break
	sleep 1
	i=$((i + 1))
done
port_listening "$PORT" && say "端口 $PORT 监听正常" || warn "端口 $PORT 未监听，稍后运行 nasctl status / nasctl logs 排查"

rm -rf "$TMP"

LAN_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
[ -n "$LAN_IP" ] || LAN_IP=$(uci -q get network.lan.ipaddr 2>/dev/null)
[ -n "$LAN_IP" ] || LAN_IP=192.168.8.1

echo ""
echo "==================== 安装完成 ===================="
echo "  访问地址   http://$LAN_IP:$PORT"
echo "  用户名     $USER_NAME"
if [ "$GEN_PWD" = 1 ]; then
	echo "  初始密码   $PASSWORD      <- 现在保存好，之后用 nasctl passwd 修改"
else
	echo "  密码       （本次设置 / 沿用原账号密码）"
fi
echo "  媒体目录   $ROOT"
echo "  缓存目录   $CACHE"
echo "  配置文件   /etc/config/nas-web（LuCI「NAS → 轻 NAS」可管理）"
echo "  运维命令   nasctl status | nasctl logs | nasctl help"
echo ""
echo "  手机/电脑：连同一 WiFi 或网线，浏览器直接打开上面的地址"
echo "  卸载：     sh uninstall.sh"
echo "=================================================="

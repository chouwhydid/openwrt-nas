#!/bin/sh
# 卸载 GL.iNet 轻 NAS（只删自己装的文件，不动硬盘上的数据）
set -u

DB=/etc/nas-web/filebrowser.db
BIN=/usr/bin/filebrowser
CACHE=""

if uci -q show nas-web >/dev/null 2>&1; then
	DB=$(uci -q get nas-web.main.db)
	DB=${DB:-/etc/nas-web/filebrowser.db}
	BIN=$(uci -q get nas-web.main.bin)
	BIN=${BIN:-/usr/bin/filebrowser}
	CACHE=$(uci -q get nas-web.main.cache_dir)
elif [ -r /etc/nas-web/nas-web.conf ]; then
	. /etc/nas-web/nas-web.conf
	DB=${NAS_DB:-$DB}
	BIN=${NAS_BIN:-$BIN}
	CACHE=${NAS_CACHE_DIR:-}
fi

PURGE_CACHE=0
YES=0
for a in "$@"; do
	case "$a" in
	--purge-cache) PURGE_CACHE=1 ;;
	--yes | -y) YES=1 ;;
	esac
done

say() { echo "==> $*"; }
die() { echo "xx  $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "请用 root 执行"

confirm() {
	[ "$YES" = 1 ] && return 0
	printf "%s [y/N] " "$1"
	read ans
	case "$ans" in y | Y) return 0 ;; *) return 1 ;; esac
}

echo "将执行："
echo "  1) 停止并移除服务 /etc/init.d/nas-web 与开机自启"
echo "  2) 移除热插拔脚本 /etc/hotplug.d/block/99-nas-web"
echo "  3) 移除运维命令 /usr/bin/nasctl"
echo "  4) 移除 LuCI 管理页（NAS → 轻 NAS）与 /etc/config/nas-web"
echo "  5) 移除程序与账号数据库（$BIN、/etc/nas-web）"
[ -n "$CACHE" ] && echo "  6) 缩略图缓存 $CACHE：$([ "$PURGE_CACHE" = 1 ] && echo '删除' || echo '保留（--purge-cache 可删除）')"
echo "  * 硬盘上的照片、视频、文件一律不会被动"
echo ""
confirm "确认卸载？" || die "已取消"

if [ -x /etc/init.d/nas-web ]; then
	/etc/init.d/nas-web stop 2>/dev/null
	/etc/init.d/nas-web disable 2>/dev/null
fi
rm -f /etc/init.d/nas-web
rm -f /etc/rc.d/S99nas-web /etc/rc.d/K10nas-web
rm -f /etc/hotplug.d/block/99-nas-web
rm -f /usr/bin/nasctl
rm -f /tmp/gl-inet-nas-pass.txt

# LuCI 管理页与 UCI 配置
rm -f /usr/share/luci/menu.d/luci-app-nas-web.json
rm -f /usr/share/rpcd/acl.d/luci-app-nas-web.json
rm -f /usr/share/ucitrack/luci-app-nas-web.json
rm -f /www/luci-static/resources/view/nas-web/settings.js
rm -f /www/luci-static/resources/view/nas-web/status.js
rmdir /www/luci-static/resources/view/nas-web 2>/dev/null
uci -q delete nas-web 2>/dev/null && uci -q commit nas-web 2>/dev/null
/etc/init.d/rpcd restart 2>/dev/null
say "已移除 LuCI 管理页并重启 rpcd"

# 只有确认是 filebrowser 才删，避免误删用户自己的同名程序
if [ -x "$BIN" ] && "$BIN" version >/dev/null 2>&1; then
	rm -f "$BIN"
	say "已移除 $BIN"
fi
rm -f "$BIN".old.* 2>/dev/null

if [ -d /etc/nas-web ]; then
	[ -f "$DB" ] && say "账号数据库已随目录删除：$DB"
	rm -rf /etc/nas-web
fi

if [ "$PURGE_CACHE" = 1 ] && [ -n "$CACHE" ] && [ -d "$CACHE" ]; then
	case "$CACHE" in
	*/.nas-web-cache) rm -rf "$CACHE" && say "已删除缓存 $CACHE" ;;
	*) die "缓存路径 $CACHE 不像本插件创建的目录，已跳过" ;;
	esac
fi

echo ""
echo "卸载完成。硬盘数据保留在原来的位置。"

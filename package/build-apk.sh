#!/bin/sh
# build-apk.sh — 在本机（macOS/Linux，需要 python3 + openssl）生成已签名的 APKv3 安装包
#
# ImmortalWrt 25.12 / OpenWrt 25.12 起用 apk(v3) 取代 opkg，
# 因此 .ipk 已无法安装，必须产出 .apk（ADB 容器）。
#
# LuCI「系统 → 软件包 → 上传软件包…」执行的是 `apk add /tmp/upload.apk`，
# 没有传 --allow-untrusted 的入口，所以包必须**签名**且公钥要先进路由器 /etc/apk/keys/。
# 首次运行会自动生成一对 EC P-256 密钥到 keys/，请自行备份私钥。
#
# 用法： sh package/build-apk.sh [版本号]      默认版本 1.0-r1
#        NOSIGN=1 sh package/build-apk.sh      不签名（只能配合 apk add --allow-untrusted）
# 产物： dist/gl-inet-nas_<版本>_aarch64_cortex-a53.apk
set -eu

VERSION=${1:-1.1-r10}
NAME=gl-inet-nas
ARCH=aarch64_cortex-a53
HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$HERE/.." && pwd)
STAGE=$HERE/.stage
OUT_DIR=$SRC/dist
OUT=$OUT_DIR/${NAME}_${VERSION}_${ARCH}.apk
BIN=$SRC/binary/linux-arm64-filebrowser
KEY_DIR=$SRC/keys
KEY=$KEY_DIR/$NAME.priv.pem
PUB=$KEY_DIR/$NAME.pub

[ -f "$BIN" ] || { echo "缺少引擎二进制 $BIN（先跑 sh pre-download.sh）"; exit 1; }
[ -f "$SRC/install.sh" ] || { echo "项目目录不完整"; exit 1; }

if [ "${NOSIGN:-0}" = 1 ]; then
	echo "!!  NOSIGN=1：产出不签名的包，LuCI 上传会报 UNTRUSTED signature"
	set --
else
	command -v openssl >/dev/null 2>&1 || { echo "签名需要 openssl 命令行（或 NOSIGN=1 跳过）"; exit 1; }
	if [ ! -f "$KEY" ]; then
		echo "==> 生成签名密钥 $KEY（EC P-256）"
		mkdir -p "$KEY_DIR"
		openssl ecparam -name prime256v1 -genkey -noout -out "$KEY"
		openssl pkey -in "$KEY" -pubout -out "$PUB"
		chmod 600 "$KEY"
		echo "    公钥 $PUB 需要装到路由器 /etc/apk/keys/ 一次"
	fi
	[ -f "$PUB" ] || openssl pkey -in "$KEY" -pubout -out "$PUB"
	set -- --key "$KEY"
fi

echo "==> 组装载荷目录 $STAGE"
rm -rf "$STAGE"
mkdir -p "$STAGE/usr/bin" "$STAGE/usr/share/doc/$NAME" "$STAGE/lib/apk/packages"

# files/ 整棵树（含 etc/init.d、etc/hotplug.d、usr/share/luci、www/…）拷进载荷根目录
cp -R "$SRC/files/." "$STAGE/"

cp "$BIN" "$STAGE/usr/bin/filebrowser"
cp "$SRC/nasctl" "$STAGE/usr/bin/nasctl"
cp "$SRC/README.md" "$STAGE/usr/share/doc/$NAME/README.md"
chmod 755 "$STAGE/usr/bin/filebrowser" "$STAGE/usr/bin/nasctl" \
	"$STAGE/etc/init.d/nas-web" "$STAGE/etc/hotplug.d/block/99-nas-web"
find "$STAGE/usr/share" "$STAGE/www" -type f -name '*.json' -exec chmod 644 {} + 2>/dev/null || true
find "$STAGE/www" -type f -name '*.js' -exec chmod 644 {} + 2>/dev/null || true
chmod 644 "$STAGE/usr/share/doc/$NAME/README.md"
xattr -cr "$STAGE" 2>/dev/null || true

# 与 OpenWrt package-pack.mk 一致：包内文件清单（不含清单自身）
( cd "$STAGE" && find . \( -type f -o -type l \) ! -path "./lib/apk/packages/$NAME.list" \
	| sed 's|^\./|/|' | LC_ALL=C sort ) >"$STAGE/lib/apk/packages/$NAME.list"
chmod 644 "$STAGE/lib/apk/packages/$NAME.list"
echo "    清单 $(wc -l <"$STAGE/lib/apk/packages/$NAME.list") 个文件"

DESC='网页版轻 NAS：浏览/播放/上传移动硬盘里的图片、视频和文件（引擎 filebrowser）'
echo "==> 生成 $OUT"
mkdir -p "$OUT_DIR"
python3 "$HERE/mkapk.py" \
	--files "$STAGE" \
	--output "$OUT" \
	--name "$NAME" \
	--version "$VERSION" \
	--arch "$ARCH" \
	--description "$DESC" \
	--license 'GPL-2.0-or-later' \
	--origin "$NAME" \
	--maintainer 'Qoder <qoder@example.com>' \
	--url 'https://github.com/filebrowser/filebrowser' \
	--depends libc \
	--script "post-install:$HERE/scripts/post-install" \
	--script "post-upgrade:$HERE/scripts/post-upgrade" \
	--script "pre-deinstall:$HERE/scripts/pre-deinstall" \
	--script "post-deinstall:$HERE/scripts/post-deinstall" \
	--level 6 "$@"

echo "==> 自校验（结构 / 包 id 哈希 / 签名 / 载荷内容 / .list 清单）"
if [ "${NOSIGN:-0}" = 1 ]; then
	python3 "$HERE/verify.py" "$OUT" "$STAGE"
else
	python3 "$HERE/verify.py" "$OUT" "$STAGE" "$KEY"
fi
python3 "$HERE/adbparse.py" "$OUT" | head -n 2
[ "${KEEP_STAGE:-0}" = 1 ] || rm -rf "$STAGE"
ls -lh "$OUT"
cat <<EOF

下一步（只需做一次）——把签名公钥装进路由器：
  scp $PUB root@192.168.8.1:/etc/apk/keys/

然后就能在 LuCI 里装了：
  scp $OUT root@192.168.8.1:/tmp/
  LuCI「系统 → 软件包 → 上传软件包…」选 /tmp 下那个文件
命令行等价：
  ssh root@192.168.8.1 'apk add /tmp/$(basename "$OUT")'
EOF

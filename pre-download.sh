#!/bin/sh
# 可选：在电脑上先下载好路由器用的二进制（路由器直连 GitHub 慢/失败时用）
#
#   sh pre-download.sh                # 默认 2.63.23 / arm64
#   sh pre-download.sh 2.63.23 arm64 https://ghproxy.net/
#
# 下载完直接 ./deploy.sh 即可，安装脚本会自动改用本地文件，不再联网。
set -u

VER=${1:-2.63.23}
ARCH=${2:-arm64}
MIRROR=${3:-}

DIR=$(cd "$(dirname "$0")" && pwd)/binary
mkdir -p "$DIR"
ASSET="linux-$ARCH-filebrowser.tar.gz"
GH="https://github.com/filebrowser/filebrowser/releases/download"
OUT="$DIR/linux-$ARCH-filebrowser"

URLS="$MIRROR$GH/v$VER/$ASSET $GH/v$VER/$ASSET"
OK=""
for u in $URLS; do
	[ -n "$u" ] || continue
	echo "==> 尝试 $u"
	if curl -fL --connect-timeout 20 --retry 2 -o "$DIR/$ASSET" "$u"; then
		OK=$u
		break
	fi
done
[ -n "$OK" ] || {
	echo "xx  全部地址失败。可在浏览器手动下载后放到 $DIR/$ASSET"
	exit 1
}

# sha256 校验
CK="$GH/v$VER/filebrowser_${VER}_checksums.txt"
if curl -fsSL --connect-timeout 20 -o "$DIR/checksums.txt" "${MIRROR}$CK" 2>/dev/null; then
	WANT=$(grep -E "[[:space:]]$ASSET\$" "$DIR/checksums.txt" | awk '{print $1}')
	if command -v sha256sum >/dev/null 2>&1; then
		GOT=$(sha256sum "$DIR/$ASSET" | awk '{print $1}')
	else
		GOT=$(shasum -a 256 "$DIR/$ASSET" | awk '{print $1}')
	fi
	[ -z "${WANT:-}" ] || [ "$GOT" = "$WANT" ] || {
		echo "xx  sha256 不匹配：$GOT != $WANT"
		exit 1
	}
	echo "==> sha256 校验通过"
fi

tar -xzf "$DIR/$ASSET" -C "$DIR" && chmod +x "$DIR/filebrowser"
mv "$DIR/filebrowser" "$OUT"
head -c 4 "$OUT" | grep -aq 'ELF' || {
	echo "xx  文件不是 ELF 可执行文件"
	exit 1
}
rm -f "$DIR/$ASSET" "$DIR/checksums.txt"
ls -lh "$OUT"
echo "==> 完成，现在运行 ./deploy.sh 安装（会自动使用本地二进制）"

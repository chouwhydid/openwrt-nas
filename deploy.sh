#!/bin/sh
# 在 Mac/PC 上运行：把整个插件目录传到路由器并执行安装
#
#   ./deploy.sh                        # 默认 192.168.8.1
#   NAS_IP=192.168.1.1 ./deploy.sh     # 指定路由器地址
#   ./deploy.sh --port 9000 --user wanhai   # 参数原样透传给 install.sh
set -u

IP=${NAS_IP:-192.168.8.1}
RUSER=${NAS_USER:-root}
BUNDLE=$(basename "$(cd "$(dirname "$0")" && pwd)")
PARENT=$(cd "$(dirname "$0")/.." && pwd)
LOCAL_BIN_DIR="$PARENT/$BUNDLE/binary"
TGZ=/tmp/$BUNDLE.tar.gz

command -v ssh >/dev/null 2>&1 || {
	echo "没有 ssh 命令"
	exit 1
}

say_bin=""
if [ -d "$LOCAL_BIN_DIR" ]; then
	say_bin=$(find "$LOCAL_BIN_DIR" -type f \( -name '*arm64*' -o -name '*filebrowser*' \) 2>/dev/null | head -n1)
fi

echo "==> 打包 $BUNDLE"
tar -czf "$TGZ" -C "$PARENT" "$BUNDLE" || exit 1
ls -lh "$TGZ"

echo "==> 上传到 $RUSER@$IP:/tmp/"
if ! scp -O -q "$TGZ" "$RUSER@$IP:/tmp/$BUNDLE.tar.gz"; then
	cat <<EOF
!!  上传失败，请逐项确认：
    1) 路由器已开启 SSH（LuCI: 系统 → 管理 → SSH 访问，或 GL.iNet 后台开启）
    2) 地址正确：当前 $IP（ImmortalWrt 默认 192.168.8.1，GL.iNet 官方固件常用 192.168.8.1）
    3) 手机热点/跨网段时请连到路由器所在网络
EOF
	exit 1
fi

REMOTE_ARGS="$*"
[ -n "$say_bin" ] && REMOTE_ARGS="$REMOTE_ARGS --file /tmp/$BUNDLE/binary/$(basename "$say_bin")"

echo "==> 在路由器上执行安装： sh install.sh $REMOTE_ARGS"
ssh "$RUSER@$IP" "cd /tmp && rm -rf '$BUNDLE' && tar xzf '$BUNDLE.tar.gz' && cd '$BUNDLE' && sh install.sh $REMOTE_ARGS"

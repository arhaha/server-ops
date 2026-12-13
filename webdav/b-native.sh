#!/usr/bin/env bash
# ============================================================================
# b-native.sh —— 在 B 服务器上运行，用原生 nginx 接收 A 的 WebDAV
#
# 前提：B 上已经装了 nginx（可以已经在跑别的 WebDAV，本脚本不碰它）
#
# 用法：
#   ./b-native.sh <A的IP> [端口，默认 8081]
#
# 做的事：拉导出包 → 装 dav-ext → 建目录 → 写新站点 → 拉数据 → 自检
# ============================================================================
set -euo pipefail

A_IP="${1:-}"
PORT="${2:-8081}"
PKG="/root/dav-export.tgz"
STAGE="/root/dav-export"
DAV_DIR="/mnt/data/www/webdav"     # 与 A 保持一致，配置可直接复用
HT_MASTER="/etc/nginx/.htpasswd.dav2"

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

[ -n "$A_IP" ] || die "用法：./b-native.sh <A的IP> [端口]"
[ "$(id -u)" -eq 0 ] || die "请用 root 运行"
command -v nginx >/dev/null || die "B 上没装 nginx。先 apt install nginx，或改用 b-docker.sh"

# ============================================================================
say "1/7 检查 nginx 与端口"
# ============================================================================
nginx -v 2>&1 | sed 's/^/   /'
if ss -lntp 2>/dev/null | grep -q ":$PORT "; then
  die "端口 $PORT 已被占用，换一个：./b-native.sh $A_IP 8082"
fi
info "端口 $PORT 空闲"

# 站点配置放哪个目录，取决于 nginx.conf 里 include 了谁
if grep -qE 'include[[:space:]]+/etc/nginx/conf\.d/\*\.conf' /etc/nginx/nginx.conf; then
  CONF_DIR="/etc/nginx/conf.d"
  CONF_FILE="$CONF_DIR/webdav-b.conf"
  NEED_LINK="no"
else
  CONF_DIR="/etc/nginx/sites-available"
  CONF_FILE="$CONF_DIR/webdav-b"
  NEED_LINK="yes"
  mkdir -p "$CONF_DIR" /etc/nginx/sites-enabled
fi
info "配置将写入 $CONF_FILE"

# ============================================================================
say "2/7 拉取并解开 A 的导出包"
# ============================================================================
if [ ! -f "$PKG" ]; then
  info "本地没有 $PKG，从 $A_IP 拉取"
  command -v rsync >/dev/null || apt-get install -y rsync
  rsync -av -e ssh "root@$A_IP:$PKG" "$PKG"
fi
rm -rf "$STAGE" && mkdir -p "$STAGE"
tar xzf "$PKG" -C "$STAGE"
for f in INFO.txt webdav.conf htpasswd; do
  [ -f "$STAGE/$f" ] || die "导出包里缺少 $f，确认是在 A 上跑过 a-collect.sh 生成的包"
done

SRC_SIZE="$(sed -n 's/^dav_size_bytes=//p' "$STAGE/INFO.txt")"
SRC_COUNT="$(sed -n 's/^dav_file_count=//p' "$STAGE/INFO.txt")"
WORKER_SRC="$(sed -n 's/^worker_user=//p' "$STAGE/INFO.txt")"
HAS_EXT="$(sed -n 's/^dav_ext=//p' "$STAGE/INFO.txt")"
LOC_LINE="$(sed -n 's/^location_line=//p' "$STAGE/INFO.txt")"

info "A 的数据量   $(numfmt --to=iec "${SRC_SIZE:-0}" 2>/dev/null || echo "${SRC_SIZE}B")，${SRC_COUNT} 个文件"
info "A 的运行用户 $WORKER_SRC"
info "A 的路径指令 $LOC_LINE"

# ============================================================================
say "3/7 装 dav-ext 模块和 rsync"
# ============================================================================
apt-get install -y libnginx-mod-http-dav-ext rsync >/dev/null
if ls /etc/nginx/modules-enabled/ 2>/dev/null | grep -q dav; then
  info "dav-ext 模块已加载"
else
  die "模块装了但没加载。检查 /etc/nginx/nginx.conf 是否有 include /etc/nginx/modules-enabled/*.conf;"
fi
if [ "$HAS_EXT" = "no" ]; then
  info "注意：A 上原本没有 dav-ext，B 装上后功能比 A 更全，不影响使用"
fi

# ============================================================================
say "4/7 建数据目录并检查空间"
# ============================================================================
mkdir -p "$DAV_DIR"
AVAIL="$(df -B1 --output=avail "$DAV_DIR" | tail -1 | tr -d ' ')"
NEED=$(( SRC_SIZE + SRC_SIZE / 10 ))
if [ "$AVAIL" -lt "$NEED" ]; then
  die "空间不够：需要 $((NEED/1024/1024))M，可用 $((AVAIL/1024/1024))M。换一个目录后重跑。"
fi
info "可用空间 $((AVAIL/1024/1024/1024))G，需要约 $((NEED/1024/1024/1024))G"

# ============================================================================
say "5/7 放密码文件并写站点配置"
# ============================================================================
install -m 644 -o root -g root "$STAGE/htpasswd" "$HT_MASTER"
info "密码文件已放到 $HT_MASTER（644，nginx 主进程以 root 读取）"

# B 的运行用户
WORKER="$( [ -f /etc/passwd ] && awk -F: '$1=="www-data"{print $1}' /etc/passwd )"
WORKER="${WORKER:-www-data}"
chown -R "$WORKER:$WORKER" "$DAV_DIR"

cat > "$CONF_FILE" <<EOF
# 由 b-native.sh 生成于 $(date -Is)
# 原配置参考：$STAGE/webdav.conf
server {
    listen $PORT;
    client_max_body_size 0;

    location / {
        alias $DAV_DIR/;
        dav_methods PUT DELETE MKCOL COPY MOVE;
        dav_ext_methods PROPFIND OPTIONS;
        create_full_put_path on;
        dav_access user:rw group:rw all:r;
        autoindex on;

        auth_basic "dav";
        auth_basic_user_file $HT_MASTER;
    }
}
EOF
info "已写入 $CONF_FILE"

if [ "$NEED_LINK" = "yes" ]; then
  ln -sf "$CONF_FILE" /etc/nginx/sites-enabled/webdav-b
  info "已建立软链 /etc/nginx/sites-enabled/webdav-b"
fi

nginx -t || die "配置检查失败，看上面的报错"
systemctl reload nginx
info "nginx 已 reload"

# ============================================================================
say "6/7 从 A 拉数据"
# ============================================================================
if [ "$(ls -A "$DAV_DIR" 2>/dev/null | wc -l)" -gt 0 ]; then
  info "目录里已有文件，本次按增量同步（不删除）"
fi
rsync -aHAX --chown="$WORKER:$WORKER" --info=progress2 \
      -e ssh "root@$A_IP:$DAV_DIR/" "$DAV_DIR/" \
  || die "rsync 失败。确认 B 能 ssh 到 $A_IP（ssh root@$A_IP 'echo ok'）"

DEST_COUNT="$(find "$DAV_DIR" -type f | wc -l)"
info "拉取完成：$DEST_COUNT 个文件（A 上是 $SRC_COUNT 个）"
if [ "$DEST_COUNT" != "$SRC_COUNT" ]; then
  info "数量不一致——可能 A 期间又有新文件，或部分文件被跳过，检查上面 rsync 的输出"
fi

# ============================================================================
say "7/7 自检"
# ============================================================================
CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/")"
info "无认证访问返回 $CODE（401 说明认证已生效）"

USER_NAME="$(cut -d: -f1 "$HT_MASTER" | head -1)"
cat <<EOF

------------------------------------------------------------------
B 上的新实例已经跑起来，端口 $PORT（只监听所有网卡，验证完建议改成 127.0.0.1）。

带密码做完整验收（三条都应通过）：

  curl -u $USER_NAME:密码 -X PROPFIND -H 'Depth: 1' http://127.0.0.1:$PORT/ -o /dev/null -w '%{http_code}\n'   # 207
  echo x > /tmp/t && curl -u $USER_NAME:密码 -T /tmp/t http://127.0.0.1:$PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 201
  curl -u $USER_NAME:密码 -X DELETE http://127.0.0.1:$PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 204

再传一个 100M 以上的文件和一个中文名文件，都通过就可以切换了。

切换顺序：
  1. 回 A 执行：./a-collect.sh stop-write
  2. 回 B 补最后一批：
     rsync -aHAX --chown=$WORKER:$WORKER --delete -e ssh root@$A_IP:$DAV_DIR/ $DAV_DIR/
  3. 改 DNS 或反代指向 B，端口 $PORT 换成正式入口
------------------------------------------------------------------
EOF

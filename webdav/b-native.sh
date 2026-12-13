#!/usr/bin/env bash
# ============================================================================
# b-native.sh —— 在 B 服务器上运行，用原生 nginx 接收 A 的 WebDAV
#
# 用法（推荐第一种，不需要 chmod）：
#   bash <(curl -Ls .../webdav/b-native.sh)
#   bash b-native.sh [A的IP] [A的SSH端口] [B的端口] [B的数据目录]
#
# 四个参数都可交互填写，只给前几个也行：
#   bash b-native.sh 10.0.0.5                    # 其余全问
#   bash b-native.sh 10.0.0.5 2222               # A 走 2222 端口
#   bash b-native.sh 10.0.0.5 22 8081 /data/dav  # 全给，不提问
#
# 前提：B 上已经装了 nginx（可以正在跑别的 WebDAV，本脚本不碰它）
# ============================================================================
set -euo pipefail

PKG="/root/dav-export.tgz"
STAGE="/root/dav-export"
HT_MASTER="/etc/nginx/.htpasswd.dav2"

A_IP="${1:-}"
A_SSH_PORT="${2:-}"
LOCAL_PORT="${3:-}"
B_DIR_ARG="${4:-}"

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

ask() {
  local prompt="$1" def="$2" var="$3" val=""
  if [ -t 0 ]; then
    if [ -n "$def" ]; then
      printf '   %s [%s]: ' "$prompt" "$def" >&2
    else
      printf '   %s（留空=与 A 相同）: ' "$prompt" >&2
    fi
    read -r val || val=""
  fi
  printf -v "$var" '%s' "${val:-$def}"
}

ask_required() {
  local prompt="$1" var="$2" val=""
  [ -t 0 ] || die "缺少「$prompt」，当前不是交互终端，请用参数传：bash b-native.sh <A的IP>"
  while :; do
    printf '   %s: ' "$prompt" >&2
    read -r val || die "没有读到输入"
    [ -n "$val" ] && break
    printf '   不能为空，请重新输入\n' >&2
  done
  printf -v "$var" '%s' "$val"
}

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo bash ...）"
command -v nginx >/dev/null || die "B 上没装 nginx。先 apt install nginx，或改用 b-docker.sh"

# ============================================================================
say "1/7 确认参数"
# ============================================================================
if [ -t 0 ]; then
  [ -n "$A_IP" ]       || ask_required "A 服务器的 IP 或主机名" A_IP
  [ -n "$A_SSH_PORT" ] || ask "A 的 SSH 端口" "22" A_SSH_PORT
  [ -n "$LOCAL_PORT" ] || ask "B 上给这个 WebDAV 用哪个端口" "8081" LOCAL_PORT
  if [ -z "$B_DIR_ARG" ]; then
    ask "B 上的数据目录" "" B_DIR_ARG
  fi
fi
A_IP="${A_IP:-}"
A_SSH_PORT="${A_SSH_PORT:-22}"
LOCAL_PORT="${LOCAL_PORT:-8081}"
B_DIR_ARG="${B_DIR_ARG:-}"
[ -n "$A_IP" ] || die "缺少 A 的地址：bash b-native.sh <A的IP> [SSH端口] [B端口] [B数据目录]"

info "A 服务器     $A_IP:$A_SSH_PORT（ssh）"
info "B 上的端口   $LOCAL_PORT"
if [ -n "$B_DIR_ARG" ]; then
  info "B 的数据目录 $B_DIR_ARG"
else
  info "B 的数据目录 与 A 相同（读完 A 的 INFO.txt 后确定）"
fi

if [ -t 0 ]; then
  printf '\n   开始？[Y/n]: ' >&2
  read -r ans || ans=""
  case "${ans:-Y}" in
    [nN]*) die "已取消" ;;
  esac
fi

# ============================================================================
say "2/7 检查 nginx 与端口"
# ============================================================================
nginx -v 2>&1 | sed 's/^/   /'
if ss -lntp 2>/dev/null | grep -q ":$LOCAL_PORT "; then
  die "端口 $LOCAL_PORT 已被占用，换一个重跑"
fi
info "端口 $LOCAL_PORT 空闲"

if grep -qE 'include[[:space:]]+/etc/nginx/conf\.d/\*\.conf' /etc/nginx/nginx.conf; then
  CONF_FILE="/etc/nginx/conf.d/webdav-b.conf"
  NEED_LINK="no"
else
  CONF_FILE="/etc/nginx/sites-available/webdav-b"
  NEED_LINK="yes"
  mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
fi
info "配置将写入 $CONF_FILE"

# ============================================================================
say "3/7 拉取并解开 A 的导出包"
# ============================================================================
SSH_CMD="ssh -p $A_SSH_PORT -o ConnectTimeout=8"

if [ ! -f "$PKG" ]; then
  command -v rsync >/dev/null || apt-get install -y rsync
  info "从 $A_IP:$A_SSH_PORT 拉 $PKG"
  rsync -av -e "$SSH_CMD" "root@$A_IP:$PKG" "$PKG" \
    || die "拉不到。确认 B 能 ssh 到 A：ssh -p $A_SSH_PORT root@$A_IP 'echo ok'，或先把包手工拷到 $PKG"
else
  info "本地已有 $PKG，跳过拉取"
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
A_DIR="$(sed -n 's/^dav_dir=//p' "$STAGE/INFO.txt")"
A_DIR="${A_DIR:-/mnt/data/www/webdav}"

info "A 的数据量   $(numfmt --to=iec "${SRC_SIZE:-0}" 2>/dev/null || echo "${SRC_SIZE}B")，${SRC_COUNT} 个文件"
info "A 的运行用户 $WORKER_SRC"
info "A 的路径     $A_DIR"
info "A 的路径指令 $LOC_LINE"

# ============================================================================
say "4/7 确定 B 的数据目录"
# ============================================================================
if [ -n "$B_DIR_ARG" ]; then
  B_DIR="$B_DIR_ARG"
  info "使用你指定的 $B_DIR"
  if [ "$B_DIR" != "$A_DIR" ]; then
    info "注意：与 A 的 $A_DIR 不同，配置里的 alias 会指向 $B_DIR"
  fi
else
  B_DIR="$A_DIR"
  info "沿用 A 的路径 $B_DIR"
fi

mkdir -p "$B_DIR"
AVAIL="$(df -B1 --output=avail "$B_DIR" | tail -1 | tr -d ' ')"
NEED=$(( SRC_SIZE + SRC_SIZE / 10 ))
[ "$AVAIL" -ge "$NEED" ] \
  || die "空间不够：需要 $((NEED/1024/1024))M，可用 $((AVAIL/1024/1024))M（$B_DIR 所在分区）"
info "可用 $((AVAIL/1024/1024/1024))G，需要约 $((NEED/1024/1024/1024))G"

# ============================================================================
say "5/7 装 dav-ext 并写站点配置"
# ============================================================================
apt-get install -y libnginx-mod-http-dav-ext rsync >/dev/null
if ls /etc/nginx/modules-enabled/ 2>/dev/null | grep -q dav; then
  info "dav-ext 模块已加载"
else
  die "模块装了但没加载。检查 /etc/nginx/nginx.conf 是否有 include /etc/nginx/modules-enabled/*.conf;"
fi
if [ "$HAS_EXT" = "no" ]; then
  info "A 原本没有 dav-ext，B 装上后功能更全，不影响使用"
fi

install -m 644 -o root -g root "$STAGE/htpasswd" "$HT_MASTER"
info "密码文件已放到 $HT_MASTER（644，nginx 主进程以 root 读取）"

WORKER="www-data"
chown -R "$WORKER:$WORKER" "$B_DIR"

cat > "$CONF_FILE" <<EOF
# 由 b-native.sh 生成于 $(date -Is)
# 原配置参考：$STAGE/webdav.conf
server {
    listen $LOCAL_PORT;
    client_max_body_size 0;

    location / {
        alias $B_DIR/;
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
say "6/7 从 A 拉数据（$A_IP:$A_DIR → 本地 $B_DIR）"
# ============================================================================
if [ "$(ls -A "$B_DIR" 2>/dev/null | wc -l)" -gt 0 ]; then
  info "目录里已有文件，本次按增量同步（不删除）"
fi
rsync -aHAX --chown="$WORKER:$WORKER" --info=progress2 \
      -e "$SSH_CMD" "root@$A_IP:$A_DIR/" "$B_DIR/" \
  || die "rsync 失败。确认 B 能 ssh 到 A：ssh -p $A_SSH_PORT root@$A_IP 'echo ok'"

DEST_COUNT="$(find "$B_DIR" -type f | wc -l)"
info "拉取完成：$DEST_COUNT 个文件（A 上是 $SRC_COUNT 个）"
if [ "$DEST_COUNT" != "$SRC_COUNT" ]; then
  info "数量不一致——可能 A 期间又有新文件，或部分文件被跳过，检查上面 rsync 的输出"
fi

# ============================================================================
say "7/7 自检"
# ============================================================================
CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$LOCAL_PORT/" || true)"
info "无认证访问返回 $CODE（401 说明认证已生效）"

USER_NAME="$(cut -d: -f1 "$HT_MASTER" | head -1)"

cat <<EOF

------------------------------------------------------------------
新实例已跑起来，端口 $LOCAL_PORT，数据在 $B_DIR。

带密码做完整验收（三条都应通过）：

  curl -u $USER_NAME:密码 -X PROPFIND -H 'Depth: 1' http://127.0.0.1:$LOCAL_PORT/ -o /dev/null -w '%{http_code}\n'   # 207
  echo x > /tmp/t && curl -u $USER_NAME:密码 -T /tmp/t http://127.0.0.1:$LOCAL_PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 201
  curl -u $USER_NAME:密码 -X DELETE http://127.0.0.1:$LOCAL_PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 204

再传一个 100M 以上的文件和一个中文名文件，都通过就可以切换了。

切换顺序：
  1. 回 A 停写：
     bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh) stop-write
  2. 回 B 补最后一批：
     rsync -aHAX --chown=$WORKER:$WORKER --delete -e "$SSH_CMD" root@$A_IP:$A_DIR/ $B_DIR/
  3. 改 DNS 或反代指向 B，端口 $LOCAL_PORT 换成正式入口
------------------------------------------------------------------
EOF

#!/usr/bin/env bash
# ============================================================================
# b-docker.sh —— 在 B 服务器上运行，用 Docker 接收 A 的 WebDAV
#
# 用法（推荐第一种，不需要 chmod）：
#   bash <(curl -Ls .../webdav/b-docker.sh)
#   bash b-docker.sh [A的IP] [镜像名:tag] [A的SSH端口] [宿主端口] [容器内端口] [B的数据目录]
#
# 只给前几个也行，剩下的会问：
#   bash b-docker.sh 10.0.0.5 ugeek/webdav:latest
#   bash b-docker.sh 10.0.0.5 ugeek/webdav:latest 2222
#   bash b-docker.sh 10.0.0.5 ugeek/webdav:latest 22 8081 8080 /data/dav
#
# 容器内端口必须和镜像原本监听的一致，从 A 的 docker ps PORTS 列看冒号右边那个数字。
# ============================================================================
set -euo pipefail

PKG="/root/dav-export.tgz"
STAGE="/root/dav-export"
CNAME="dav2"
COMPOSE="/root/dav2-compose.yml"
UID_GID=""

A_IP="${1:-}"
IMAGE="${2:-}"
A_SSH_PORT="${3:-}"
HOST_PORT="${4:-}"
CPORT="${5:-}"
B_DIR_ARG="${6:-}"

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
  [ -t 0 ] || die "缺少「$prompt」，当前不是交互终端，请用参数传"
  while :; do
    printf '   %s: ' "$prompt" >&2
    read -r val || die "没有读到输入"
    [ -n "$val" ] && break
    printf '   不能为空，请重新输入\n' >&2
  done
  printf -v "$var" '%s' "$val"
}

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo bash ...）"
command -v docker >/dev/null || die "B 上没装 docker。改用 b-native.sh，或先装 docker"

if docker compose version >/dev/null 2>&1; then
  DC="docker compose"
else
  DC="docker-compose"
fi

# ============================================================================
say "1/7 确认参数"
# ============================================================================
if [ -t 0 ]; then
  [ -n "$A_IP" ]       || ask_required "A 服务器的 IP 或主机名" A_IP
  [ -n "$IMAGE" ]      || ask_required "A 上用的镜像名:tag（docker ps 的 IMAGE 列）" IMAGE
  [ -n "$A_SSH_PORT" ] || ask "A 的 SSH 端口" "22" A_SSH_PORT
  [ -n "$HOST_PORT" ]  || ask "B 上使用哪个端口" "8081" HOST_PORT
  [ -n "$CPORT" ]      || ask "容器内监听端口（A 的 PORTS 列冒号右边）" "8080" CPORT
  if [ -z "$B_DIR_ARG" ]; then
    ask "B 上的数据目录" "" B_DIR_ARG
  fi
fi
A_IP="${A_IP:-}"; IMAGE="${IMAGE:-}"
A_SSH_PORT="${A_SSH_PORT:-22}"
HOST_PORT="${HOST_PORT:-8081}"; CPORT="${CPORT:-8080}"
B_DIR_ARG="${B_DIR_ARG:-}"

[ -n "$A_IP" ]  || die "缺少 A 的地址"
[ -n "$IMAGE" ] || die "缺少镜像名，在 A 上跑 docker ps 看 IMAGE 列"

info "A 服务器     $A_IP:$A_SSH_PORT（ssh）"
info "镜像         $IMAGE"
info "端口映射     $HOST_PORT -> $CPORT"
if [ -n "$B_DIR_ARG" ]; then
  info "B 的数据目录 $B_DIR_ARG"
else
  info "B 的数据目录 与 A 相同（读完 A 的 INFO.txt 后确定）"
fi
info "compose 命令 $DC"

if [ -t 0 ]; then
  printf '\n   开始？[Y/n]: ' >&2
  read -r ans || ans=""
  case "${ans:-Y}" in
    [nN]*) die "已取消" ;;
  esac
fi

# ============================================================================
say "2/7 检查端口与镜像"
# ============================================================================
if ss -lntp 2>/dev/null | grep -q ":$HOST_PORT "; then
  die "宿主端口 $HOST_PORT 已被占用，换一个"
fi
info "宿主端口 $HOST_PORT 空闲"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  info "本地没有镜像 $IMAGE，开始拉取（慢的话可以先在 A 上 docker save 再 load）"
  docker pull "$IMAGE"
else
  info "镜像已在本地"
fi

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
[ -f "$STAGE/INFO.txt" ] || die "导出包不完整，确认 A 上跑过 a-collect.sh"

SRC_SIZE="$(sed -n 's/^dav_size_bytes=//p' "$STAGE/INFO.txt")"
SRC_COUNT="$(sed -n 's/^dav_file_count=//p' "$STAGE/INFO.txt")"
A_DIR="$(sed -n 's/^dav_dir=//p' "$STAGE/INFO.txt")"
A_DIR="${A_DIR:-/mnt/data/www/webdav}"
info "A 的数据量 $(numfmt --to=iec "${SRC_SIZE:-0}" 2>/dev/null || echo "${SRC_SIZE}B")，${SRC_COUNT} 个文件"
info "A 的路径   $A_DIR"

# ============================================================================
say "4/7 确定 B 的数据目录并检查空间"
# ============================================================================
if [ -n "$B_DIR_ARG" ]; then
  B_DIR="$B_DIR_ARG"
  info "使用你指定的 $B_DIR"
  if [ "$B_DIR" != "$A_DIR" ]; then
    info "注意：与 A 的 $A_DIR 不同，compose 的卷会挂载 $B_DIR"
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
say "5/7 从 A 拉数据（容器的 uid 等起起来再对齐）"
# ============================================================================
command -v rsync >/dev/null || apt-get install -y rsync
rsync -aHAX --info=progress2 -e "$SSH_CMD" "root@$A_IP:$A_DIR/" "$B_DIR/" \
  || die "rsync 失败。确认 B 能 ssh 到 A：ssh -p $A_SSH_PORT root@$A_IP 'echo ok'"
info "拉取完成，$(find "$B_DIR" -type f | wc -l) 个文件"

# ============================================================================
say "6/7 生成 compose 并启动容器"
# ============================================================================
cat > "$COMPOSE" <<EOF
# 由 b-docker.sh 生成于 $(date -Is)
services:
  $CNAME:
    image: $IMAGE
    container_name: $CNAME
    ports:
      - "$HOST_PORT:$CPORT"
    volumes:
      - $B_DIR:/media
    environment:
      - USERNAME=dav
      - PASSWORD=CHANGE_ME
    restart: unless-stopped
EOF
info "已写入 $COMPOSE"
info "两处可能要手工确认："
info "  · volumes 右边的 /media 要等于镜像原本的挂载点（A 上 docker inspect 看 Destination）"
info "  · environment 的键名要等于镜像原本的变量名（A 上 docker inspect 看 Config.Env）"

$DC -f "$COMPOSE" up -d
sleep 3
$DC -f "$COMPOSE" logs --tail 20 || true

# ============================================================================
say "7/7 对齐文件属主"
# ============================================================================
if docker exec "$CNAME" sh -c 'touch /media/.wtest && rm /media/.wtest' 2>/dev/null; then
  info "容器可写，属主没问题"
  UID_GID="$(docker exec "$CNAME" sh -c 'id -u; id -g' 2>/dev/null | paste -sd: - || echo '0:0')"
else
  info "容器写不进去，查它的运行用户"
  UID_GID="$(docker exec "$CNAME" sh -c 'id -u; id -g' 2>/dev/null | paste -sd: - || true)"
  [ -n "$UID_GID" ] || die "拿不到容器 uid。手工执行 docker exec $CNAME id，再 chown -R <uid>:<gid> $B_DIR"
  info "容器 uid:gid = $UID_GID，开始 chown"
  chown -R "$UID_GID" "$B_DIR"
  if docker exec "$CNAME" sh -c 'touch /media/.wtest && rm /media/.wtest' 2>/dev/null; then
    info "修复成功"
  else
    die "仍然写不进去。检查 $B_DIR 与容器内挂载点是否对应"
  fi
fi

# ============================================================================
say "自检"
# ============================================================================
CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$HOST_PORT/" || true)"
info "无认证访问返回 $CODE（401 说明认证已生效）"

cat <<EOF

------------------------------------------------------------------
容器 $CNAME 已启动，宿主端口 $HOST_PORT，数据在 $B_DIR。

先改密码（默认 CHANGE_ME）：

  sed -i 's/PASSWORD=CHANGE_ME/PASSWORD=你的密码/' $COMPOSE
  $DC -f $COMPOSE up -d

再带密码验收三条：

  curl -u dav:密码 -X PROPFIND -H 'Depth: 1' http://127.0.0.1:$HOST_PORT/ -o /dev/null -w '%{http_code}\n'   # 207
  echo x > /tmp/t && curl -u dav:密码 -T /tmp/t http://127.0.0.1:$HOST_PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 201
  curl -u dav:密码 -X DELETE http://127.0.0.1:$HOST_PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 204

切换顺序：
  1. 回 A 停写：
     bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh) stop-write
     （A 是 Docker 起的就改成 docker stop 对应容器）
  2. 回 B 补最后一批：
     rsync -aHAX --delete -e "$SSH_CMD" root@$A_IP:$A_DIR/ $B_DIR/
     chown -R $UID_GID $B_DIR
  3. 改 DNS 或反代指向 B
------------------------------------------------------------------
EOF

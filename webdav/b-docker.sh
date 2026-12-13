#!/usr/bin/env bash
# ============================================================================
# b-docker.sh —— 在 B 服务器上运行，用 Docker 接收 A 的 WebDAV
#
# 前提：B 上已经装好 docker（含 compose 插件）
#
# 用法：
#   ./b-docker.sh <A的IP> <镜像名:tag> [宿主端口=8081] [容器内端口=8080]
#
# 容器内端口必须和镜像原本监听的一致，不要瞎填。
# 从 A 的 `docker ps` 的 PORTS 列看冒号右边那个数字。
# ============================================================================
set -euo pipefail

A_IP="${1:-}"
IMAGE="${2:-}"
HOST_PORT="${3:-8081}"
CPORT="${4:-8080}"
PKG="/root/dav-export.tgz"
STAGE="/root/dav-export"
DAV_DIR="/mnt/data/www/webdav"
CNAME="dav2"
COMPOSE="/root/dav2-compose.yml"
UID_GID=""

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

[ -n "$A_IP" ] || die "用法：./b-docker.sh <A的IP> <镜像名:tag> [宿主端口] [容器内端口]"
[ -n "$IMAGE" ] || die "缺少镜像名。在 A 上跑 docker ps 看 IMAGE 列"
[ "$(id -u)" -eq 0 ] || die "请用 root 运行"
command -v docker >/dev/null || die "B 上没装 docker。改用 b-native.sh，或先装 docker"

if docker compose version >/dev/null 2>&1; then DC="docker compose"; else DC="docker-compose"; fi
info "compose 命令：$DC"

# ============================================================================
say "1/7 检查端口与镜像"
# ============================================================================
if ss -lntp 2>/dev/null | grep -q ":$HOST_PORT "; then
  die "宿主端口 $HOST_PORT 已被占用，换一个：./b-docker.sh $A_IP $IMAGE 8082"
fi
info "宿主端口 $HOST_PORT 空闲，将映射到容器 $CPORT"

if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  info "本地没有镜像 $IMAGE，开始拉取（慢的话可以先在 A 上 docker save / load）"
  docker pull "$IMAGE"
fi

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
[ -f "$STAGE/INFO.txt" ] || die "导出包不完整，确认 A 上跑过 a-collect.sh"

SRC_SIZE="$(sed -n 's/^dav_size_bytes=//p' "$STAGE/INFO.txt")"
SRC_COUNT="$(sed -n 's/^dav_file_count=//p' "$STAGE/INFO.txt")"
info "A 的数据量 $(numfmt --to=iec "${SRC_SIZE:-0}" 2>/dev/null || echo "${SRC_SIZE}B")，${SRC_COUNT} 个文件"

# ============================================================================
say "3/7 建数据目录并检查空间"
# ============================================================================
mkdir -p "$DAV_DIR"
AVAIL="$(df -B1 --output=avail "$DAV_DIR" | tail -1 | tr -d ' ')"
NEED=$(( SRC_SIZE + SRC_SIZE / 10 ))
[ "$AVAIL" -ge "$NEED" ] || die "空间不够：需要 $((NEED/1024/1024))M，可用 $((AVAIL/1024/1024))M"
info "可用空间 $((AVAIL/1024/1024/1024))G，需要约 $((NEED/1024/1024/1024))G"

# ============================================================================
say "4/7 从 A 拉数据（先搬数据，容器的 uid 等起起来再对齐）"
# ============================================================================
command -v rsync >/dev/null || apt-get install -y rsync
rsync -aHAX --info=progress2 -e ssh "root@$A_IP:$DAV_DIR/" "$DAV_DIR/" \
  || die "rsync 失败。确认 B 能 ssh 到 $A_IP"
info "拉取完成，$(( $(find "$DAV_DIR" -type f | wc -l) )) 个文件"

# ============================================================================
say "5/7 生成 compose 并启动容器"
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
      - $DAV_DIR:/media
    environment:
      - USERNAME=dav
      - PASSWORD=CHANGE_ME
    restart: unless-stopped
EOF
info "已写入 $COMPOSE"

info "注意两处可能需要手工确认："
info "  · volumes 右边 /media 要等于镜像原本的挂载点（在 A 上 docker inspect 看 Destination）"
info "  · environment 的键名要等于镜像原本用的变量名（在 A 上 docker inspect 看 Config.Env）"

$DC -f "$COMPOSE" up -d
sleep 3
$DC -f "$COMPOSE" logs --tail 20 || true

# ============================================================================
say "6/7 对齐文件属主"
# ============================================================================
if docker exec "$CNAME" sh -c 'touch /media/.wtest && rm /media/.wtest' 2>/dev/null; then
  info "容器可写，属主没问题"
else
  info "容器写不进去，查它的运行用户"
  UID_GID="$(docker exec "$CNAME" sh -c 'id -u; id -g' 2>/dev/null | paste -sd: - || true)"
  if [ -n "${UID_GID:-}" ]; then
    info "容器 uid:gid = $UID_GID，开始 chown"
    chown -R "$UID_GID" "$DAV_DIR"
    if docker exec "$CNAME" sh -c 'touch /media/.wtest && rm /media/.wtest' 2>/dev/null; then
      info "修复成功"
    else
      die "仍然写不进去。检查 $DAV_DIR 的挂载点与容器内路径是否对应"
    fi
  else
    die "拿不到容器 uid。手工执行：docker exec $CNAME id，再 chown -R <uid>:<gid> $DAV_DIR"
  fi
fi

# ============================================================================
say "7/7 自检"
# ============================================================================
CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$HOST_PORT/" || true)"
info "无认证访问返回 $CODE（401 说明认证已生效）"

cat <<EOF

------------------------------------------------------------------
容器 $CNAME 已启动，宿主端口 $HOST_PORT。

先改密码（默认是 CHANGE_ME）：

  sed -i 's/PASSWORD=CHANGE_ME/PASSWORD=你的密码/' $COMPOSE
  $DC -f $COMPOSE up -d

再带密码验收三条：

  curl -u dav:密码 -X PROPFIND -H 'Depth: 1' http://127.0.0.1:$HOST_PORT/ -o /dev/null -w '%{http_code}\n'   # 207
  echo x > /tmp/t && curl -u dav:密码 -T /tmp/t http://127.0.0.1:$HOST_PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 201
  curl -u dav:密码 -X DELETE http://127.0.0.1:$HOST_PORT/t.txt -o /dev/null -w '%{http_code}\n'   # 204

切换顺序：
  1. 回 A 执行：./a-collect.sh stop-write（Docker 装的 A 改成 docker stop 容器）
  2. 回 B 补最后一批：
     rsync -aHAX --delete -e ssh root@$A_IP:$DAV_DIR/ $DAV_DIR/
     chown -R $UID_GID $DAV_DIR
  3. 改 DNS 或反代指向 B
------------------------------------------------------------------
EOF

#!/usr/bin/env bash
# ============================================================================
# b-sync.sh —— 只同步数据文件，不碰配置、不碰密码、不建实例
#
# 适用：B 上已经有 WebDAV 在跑，你只想把 A 的数据文件放到它已有的数据目录里。
#
# 用法（推荐第一种，不需要 chmod）：
#   bash <(curl -Ls .../webdav/b-sync.sh)
#   bash b-sync.sh [A的IP] [A的SSH端口] [B的数据目录] [--delete]
#
# 做的事：ssh 读 A 的 INFO.txt → 确认两边路径 → rsync 数据 → 核对文件数
# 不做的：不装模块、不写 nginx 配置、不动密码文件、不重启任何服务
# ============================================================================
set -euo pipefail

A_IP="${1:-}"
A_SSH_PORT="${2:-}"
B_DIR_ARG="${3:-}"
DEL_ARG="${4:-}"

INFO_LOCAL="/root/dav-export/INFO.txt"
INFO_REMOTE="/root/dav-export/INFO.txt"

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
warn() { printf '   \033[1m[注意]\033[0m %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

ask() {
  local prompt="$1" def="$2" var="$3" val=""
  if [ -t 0 ]; then
    if [ -n "$def" ]; then
      printf '   %s [%s]: ' "$prompt" "$def" >&2
    else
      printf '   %s: ' "$prompt" >&2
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

# ============================================================================
say "1/6 确认 A 的连接信息"
# ============================================================================
if [ -t 0 ]; then
  [ -n "$A_IP" ]       || ask_required "A 服务器的 IP 或主机名" A_IP
  [ -n "$A_SSH_PORT" ] || ask "A 的 SSH 端口" "22" A_SSH_PORT
fi
A_IP="${A_IP:-}"
A_SSH_PORT="${A_SSH_PORT:-22}"
[ -n "$A_IP" ] || die "缺少 A 的地址"

SSH_CMD="ssh -p $A_SSH_PORT -o ConnectTimeout=8"
info "$A_IP:$A_SSH_PORT"

# ============================================================================
say "2/6 读取 A 上的 INFO.txt（拿到 A 的真实路径和文件数）"
# ============================================================================
A_DIR=""; SRC_SIZE=""; SRC_COUNT=""

if [ -f "$INFO_LOCAL" ]; then
  info "本地已有 $INFO_LOCAL，直接读"
  INFO_TEXT="$(cat "$INFO_LOCAL")"
elif INFO_TEXT="$(ssh -p "$A_SSH_PORT" -o ConnectTimeout=8 "root@$A_IP" "cat $INFO_REMOTE" 2>/dev/null)" && [ -n "$INFO_TEXT" ]; then
  info "已从 A 读到 $INFO_REMOTE"
else
  warn "读不到 A 上的 INFO.txt（A 上可能没跑过 a-collect.sh）"
  warn "不影响同步，但 A 的路径要你手填"
  INFO_TEXT=""
fi

if [ -n "$INFO_TEXT" ]; then
  A_DIR="$(printf '%s\n' "$INFO_TEXT" | sed -n 's/^dav_dir=//p')"
  SRC_SIZE="$(printf '%s\n' "$INFO_TEXT" | sed -n 's/^dav_size_bytes=//p')"
  SRC_COUNT="$(printf '%s\n' "$INFO_TEXT" | sed -n 's/^dav_file_count=//p')"
  info "A 的数据目录 $A_DIR"
  info "A 的数据量   $(numfmt --to=iec "${SRC_SIZE:-0}" 2>/dev/null || echo "${SRC_SIZE}B")，${SRC_COUNT} 个文件"
fi

if [ -t 0 ]; then
  ask "A 的数据目录" "${A_DIR:-}" A_DIR
fi
[ -n "$A_DIR" ] || die "缺少 A 的数据目录"

# ============================================================================
say "3/6 确认 B 上的目标目录"
# ============================================================================
if [ -t 0 ] && [ -z "$B_DIR_ARG" ]; then
  ask "B 上现有 WebDAV 的数据目录" "$A_DIR" B_DIR_ARG
fi
B_DIR="${B_DIR_ARG:-$A_DIR}"

[ -d "$B_DIR" ] || die "目录 $B_DIR 不存在。这是「B 已有 WebDAV」的场景，目录应该已经存在；要新建实例请改用 b-native.sh 或 b-docker.sh"

if ! command -v nginx >/dev/null && ! command -v docker >/dev/null; then
  warn "没检测到 nginx 或 docker，确认这台机器上确实有 WebDAV 在跑"
fi

# 这个目录当前归谁所有，同步后就归谁
OWNER="$(stat -c '%u:%g' "$B_DIR")"
OWNER_NAME="$(stat -c '%U:%G' "$B_DIR")"
info "目标目录 $B_DIR（属主 $OWNER_NAME）"

CUR_COUNT="$(find "$B_DIR" -type f 2>/dev/null | wc -l)"
info "目录内现有 $CUR_COUNT 个文件"
if [ "$CUR_COUNT" -eq 0 ]; then
  warn "这个目录是空的。如果 B 的 WebDAV 数据在别处，先退出并改路径"
fi

if [ -n "$SRC_SIZE" ]; then
  AVAIL="$(df -B1 --output=avail "$B_DIR" | tail -1 | tr -d ' ')"
  NEED=$(( SRC_SIZE + SRC_SIZE / 10 ))
  [ "$AVAIL" -ge "$NEED" ] \
    || die "空间可能不够：A 有 $((NEED/1024/1024))M，$B_DIR 所在分区剩余 $((AVAIL/1024/1024))M"
  info "分区剩余 $((AVAIL/1024/1024/1024))G"
fi

# ============================================================================
say "4/6 选择同步方式"
# ============================================================================
DELETE_MODE="no"
if [ "$DEL_ARG" = "--delete" ] || [ "$DEL_ARG" = "delete" ]; then
  DELETE_MODE="yes"
elif [ -t 0 ]; then
  printf '   是否让 B 与 A 完全一致（删除 B 上 A 没有的文件）？[y/N]: ' >&2
  read -r ans || ans=""
  case "${ans:-N}" in
    [yY]*) DELETE_MODE="yes" ;;
  esac
fi

if [ "$DELETE_MODE" = "yes" ]; then
  warn "已启用 --delete：B 上多出来的文件会被删除"
  warn "当前 B 目录有 $CUR_COUNT 个文件，A 有 ${SRC_COUNT:-?} 个"
  if [ -t 0 ]; then
    printf '   确认继续？[y/N]: ' >&2
    read -r a2 || a2=""
    case "${a2:-N}" in
      [yY]*) ;;
      *) die "已取消" ;;
    esac
  fi
else
  info "仅补充与更新，不删除 B 上已有的任何文件"
fi

# ============================================================================
say "5/6 开始同步"
# ============================================================================
RSYNC_ARGS=(-aHAX --chown="$OWNER" --info=progress2 -e "$SSH_CMD")
[ "$DELETE_MODE" = "yes" ] && RSYNC_ARGS+=(--delete)

info "rsync 参数：${RSYNC_ARGS[*]}"
info "源：root@$A_IP:$A_DIR/"
info "目标：$B_DIR/"

rsync "${RSYNC_ARGS[@]}" "root@$A_IP:$A_DIR/" "$B_DIR/" \
  || die "rsync 失败。确认 B 能 ssh 到 A：ssh -p $A_SSH_PORT root@$A_IP 'echo ok'"

# ============================================================================
say "6/6 核对结果"
# ============================================================================
DEST_COUNT="$(find "$B_DIR" -type f | wc -l)"
info "同步后 $B_DIR 内共 $DEST_COUNT 个文件"
[ -n "$SRC_COUNT" ] && info "A 上有 $SRC_COUNT 个文件"

if [ -n "$SRC_COUNT" ] && [ "$DELETE_MODE" != "yes" ]; then
  if [ "$DEST_COUNT" -lt "$SRC_COUNT" ]; then
    warn "B 上的文件数少于 A（可能 A 期间有新文件，或部分被跳过）"
  elif [ "$DEST_COUNT" -gt "$SRC_COUNT" ]; then
    info "B 上比 A 多 $((DEST_COUNT - SRC_COUNT)) 个文件，这是原有的，没被删"
  fi
fi

if command -v nginx >/dev/null && nginx -t >/dev/null 2>&1; then
  info "nginx 配置未改动，无需 reload"
fi

cat <<EOF

------------------------------------------------------------------
同步完成，没有改动任何配置或密码文件。

建议现在做两件事：
  1. 用现有账号连一下 B 的 WebDAV，确认能看到新文件
  2. 传一个小文件再删掉，确认写入正常

如果 B 的 WebDAV 是 Docker 跑的：
  容器里看到的属主可能是数字而不是用户名，属主已按宿主目录的 $OWNER_NAME 对齐。
  若写入仍报 500，检查容器用户的 uid 与宿主是否一致。

切换（可选，如果 A 要下线）：
  1. 回 A 停写：
     bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/a-collect.sh) stop-write
  2. 回 B 再同步一次（建议带 --delete）：
     bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-sync.sh) $A_IP $A_SSH_PORT $B_DIR --delete
  3. 改 DNS 或反代指向 B
------------------------------------------------------------------
EOF

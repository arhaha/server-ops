#!/usr/bin/env bash
# ============================================================================
# a-collect.sh —— 在 A 服务器上运行，收集 WebDAV 迁移所需的全部材料
#
# 用法：
#   bash <(curl -Ls .../webdav/a-collect.sh)
#   bash a-collect.sh
#
# 全程只读：不改 nginx 任何配置，只往 /root/dav-export 写文件。
# 可以反复跑，每次覆盖上一次的导出包。
# 路径可交互填写，直接回车就用默认值。
# ============================================================================
set -euo pipefail

# ---------- 默认值（交互时直接回车即用这些） ----------
DAV_DIR_DEFAULT="/mnt/data/www/webdav"
CONF_DEFAULT="/etc/nginx/conf.d/webdav.conf"
HTPASSWD_DEFAULT="/mnt/data/pw/.obsidian"
# -----------------------------------------------------

OUT="/root/dav-export"

say()  { printf '\n\033[1m== %s\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\n\033[1m[错误]\033[0m %s\n' "$*" >&2; exit 1; }

# 交互输入：$1 提示，$2 默认值，$3 接收结果的变量名
# 非终端环境（管道、CI）自动用默认值，不会卡住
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

# ============================================================================
say "1/4 确认路径（直接回车用默认值）"
# ============================================================================
ask "数据目录"       "$DAV_DIR_DEFAULT"  DAV_DIR
ask "nginx 配置文件" "$CONF_DEFAULT"     CONF
ask "密码文件"       "$HTPASSWD_DEFAULT" HTPASSWD

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo bash ...）"
[ -f "$CONF" ]       || die "配置文件不存在：$CONF"
[ -f "$HTPASSWD" ]   || die "密码文件不存在：$HTPASSWD（注意这是文件，不是目录）"
[ -d "$DAV_DIR" ]    || die "数据目录不存在：$DAV_DIR"
command -v nginx >/dev/null || die "没找到 nginx 命令"

printf '\n'
info "数据目录   $DAV_DIR"
info "配置文件   $CONF"
info "密码文件   $HTPASSWD"

if [ -t 0 ]; then
  printf '\n   确认无误，开始收集？[Y/n]: ' >&2
  read -r ans || ans=""
  case "${ans:-Y}" in
    [nN]*) die "已取消，什么都没改" ;;
  esac
fi

# ============================================================================
say "2/4 读取 nginx 与目录信息"
# ============================================================================
WORKER="$(ps -eo user,comm | awk '$2=="nginx"{print $1; exit}')"
WORKER="${WORKER:-www-data}"

LOC_LINE="$(grep -E '^[[:space:]]*(root|alias)[[:space:]]' "$CONF" | head -1 | sed 's/^[[:space:]]*//')"
LOC_LINE="${LOC_LINE:-（配置里没找到 root/alias，需人工确认）}"

if nginx -V 2>&1 | grep -qi 'dav.ext'; then HAS_EXT="yes"; else HAS_EXT="no"; fi

info "nginx 运行用户   $WORKER"
info "root/alias 配置  $LOC_LINE"
info "dav-ext 模块     $HAS_EXT"

info "正在统计（目录大时要几秒）…"
SIZE_BYTES="$(du -sb "$DAV_DIR" | cut -f1)"
FILE_COUNT="$(find "$DAV_DIR" -type f | wc -l)"

info "总大小           $(numfmt --to=iec "$SIZE_BYTES" 2>/dev/null || echo "${SIZE_BYTES}B")"
info "文件数           $FILE_COUNT"

if [ "$FILE_COUNT" -eq 0 ]; then
  die "数据目录里没有文件。若确认有数据，检查 root/alias 拼接：root 会多一层 location 路径，alias 不会。"
fi

# ============================================================================
say "3/4 打包配置文件与密码文件"
# ============================================================================
mkdir -p "$OUT"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT

cp "$CONF"     "$STAGE/webdav.conf"
cp "$HTPASSWD" "$STAGE/htpasswd"

cat > "$STAGE/INFO.txt" <<EOF
# 由 a-collect.sh 生成，B 上的迁移脚本会读这个文件
generated_at=$(date -Is)
hostname=$(hostname)
dav_dir=$DAV_DIR
dav_size_bytes=$SIZE_BYTES
dav_file_count=$FILE_COUNT
worker_user=$WORKER
nginx_conf=$CONF
location_line=$LOC_LINE
dav_ext=$HAS_EXT
htpasswd=$HTPASSWD
EOF

tar czf "$OUT/dav-export.tgz" -C "$STAGE" .
info "已生成 $OUT/dav-export.tgz"
tar tzf "$OUT/dav-export.tgz" | sed 's/^/   /'

# ============================================================================
say "4/4 检查 ssh 出站（B 需要用 ssh 进来拉数据）"
# ============================================================================
info "监听中的 ssh 端口："
if ss -lntp 2>/dev/null | grep -qE ':(22|2222)\b'; then
  ss -lntp 2>/dev/null | grep -E ':(22|2222)\b' | sed 's/^/   /'
else
  info "   （没看到 22 或 2222，确认 sshd 是否在跑）"
fi

cat <<EOF

------------------------------------------------------------------
收集完成，nginx 一行配置都没动，服务照常运行。

下一步在 B 服务器上执行（三选一）：

  B 已有 WebDAV，只搬文件：
    bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-sync.sh)

  B 有 nginx，新建实例：
    bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-native.sh)

  B 有 docker，新建容器：
    bash <(curl -Ls https://raw.githubusercontent.com/arhaha/server-ops/main/webdav/b-docker.sh)

迁移可以分几次做：先同步一遍、验证没问题，再改入口，
改完入口之后在 B 上再跑一次增量，把中间新传的文件补过来。
A 不需要停写，也不需要停服务。
------------------------------------------------------------------
EOF

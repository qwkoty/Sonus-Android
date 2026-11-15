#!/data/data/com.termux/files/usr/bin/bash
# 命令行下载 GitHub 仓库（zip 整包，免 git）
#
# 用法:
#   bash ~/ghdl.sh <用户名/仓库> [分支]
#   bash ~/ghdl.sh mmparko/dsh-purge
#   bash ~/ghdl.sh mmparko/dsh-purge master
set -uo pipefail

REPO="${1:-}"
BRANCH="${2:-}"
DEST="${HOME}/Downloads"

step() { printf "\n\033[1;36m===== %s =====\033[0m\n" "$1"; }
info() { printf "%s\n" "$1"; }
warn() { printf "\033[1;33m[提示] %s\033[0m\n" "$1"; }
bad()  { printf "\033[1;31m[失败] %s\033[0m\n" "$1"; }

if [ -z "$REPO" ]; then
  echo "用法: bash ~/ghdl.sh <用户名/仓库> [分支]"
  echo "例如: bash ~/ghdl.sh mmparko/dsh-purge"
  exit 1
fi
REPO="${REPO#https://github.com/}"
REPO="${REPO#http://github.com/}"
REPO="${REPO%.git}"
REPO="${REPO%/}"

mkdir -p "$DEST"
OUT="$DEST/$(printf '%s' "$REPO" | tr '/' '_').zip"

try_branch() {
  local br="$1" url
  step "下载 $REPO ($br)"
  for url in \
    "https://codeload.github.com/$REPO/zip/refs/heads/$br" \
    "https://ghfast.top/https://github.com/$REPO/archive/refs/heads/$br.zip" \
    "https://gh-proxy.com/https://github.com/$REPO/archive/refs/heads/$br.zip" \
    "https://ghproxy.net/https://github.com/$REPO/archive/refs/heads/$br.zip"
  do
    info "试: ${url%%/https*}"
    if curl -fL --retry 2 -m 600 -o "$OUT" "$url" 2>/dev/null && [ -s "$OUT" ]; then
      case "$(head -c 2 "$OUT")" in
        PK)
          info "已下载: $OUT  ($(du -h "$OUT" | cut -f1))"
          return 0 ;;
        *) warn "拿到的不是 zip，换下一个源" ;;
      esac
    fi
  done
  rm -f "$OUT"
  return 1
}

if [ -n "$BRANCH" ]; then
  try_branch "$BRANCH" || { bad "所有源都失败，检查网络或仓库名"; exit 1; }
else
  ok=0
  for br in main master; do
    if try_branch "$br"; then BRANCH="$br"; ok=1; break; fi
  done
  [ "$ok" = 1 ] || { bad "所有源都失败，检查网络或仓库名"; exit 1; }
fi

step "解压"
if ! command -v unzip >/dev/null 2>&1; then
  warn "没有 unzip，先装上"
  pkg install -y unzip
fi
DIR="$DEST/$(printf '%s' "$REPO" | tr '/' '_')"
rm -rf "$DIR"
mkdir -p "$DIR"
unzip -q -o "$OUT" -d "$DIR" && rm -f "$OUT"
TARGET=$(find "$DIR" -maxdepth 1 -mindepth 1 -type d | head -1)
[ -n "${TARGET:-}" ] && DIR="$TARGET"

printf '\n\033[1;32m[完成] 目录: %s\033[0m\n' "$DIR"
info "看看里面:"
ls -A "$DIR" | head -20 | sed 's/^/  /'
info "README: head -40 \"$DIR/README.md\""

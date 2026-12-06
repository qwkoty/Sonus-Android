#!/data/data/com.termux/files/usr/bin/bash
# 把主空间正在用的输入法装进工作资料（Island/壶中界）并设为默认
# 依赖: Shizuku 正在运行 + Termux 已被授权 + rish
# 用法: bash wb-ime.sh          自动找工作资料
#       bash wb-ime.sh 12       手动指定工作资料用户 id
set -uo pipefail

step() { printf "\n\033[1;36m===== %s =====\033[0m\n" "$1"; }
ok()   { printf "\033[1;32m[完成] %s\033[0m\n" "$1"; }
bad()  { printf "\033[1;31m[失败] %s\033[0m\n" "$1"; }
info() { printf "%s\n" "$1"; }

# rish 调用：遇到 Request timeout 自动重试 3 次
R() {
  local out i
  for i in 1 2 3; do
    out=$(rish -c "$1" </dev/null 2>&1)
    case "$out" in
      *"Request timeout"*) sleep 1; continue ;;
    esac
    printf '%s\n' "$out"
    return 0
  done
  printf '%s\n' "$out"
  return 1
}

step "0/4 检查 Shizuku 通道"
command -v rish >/dev/null 2>&1 || { bad "没装 rish，先按 Shizuku 官方说明装一下"; exit 1; }
ID=$(R 'id')
case "$ID" in
  *uid=2000*) ok "rish 可用" ;;
  *) bad "rish 连不上，打开 Shizuku 让它保持运行后再试"; printf '%s\n' "$ID"; exit 1 ;;
esac

step "1/4 读取主空间当前输入法"
IME=$(R 'settings get secure default_input_method' | tr -d '\r\n ')
case "$IME" in
  ""|null|Null|NULL)
    bad "读不到当前输入法，先随便点一个输入框让输入法弹一次再重试"; exit 1 ;;
esac
PKG=${IME%%/*}
[ -n "$PKG" ] || { bad "输入法 id 格式不认识：$IME"; exit 1; }
info "输入法 id : $IME"
info "包名      : $PKG"

step "2/4 找到工作资料"
WORK="${1:-}"
if [ -z "$WORK" ]; then
  WORK=$(R 'pm list users' | sed -n 's/.*UserInfo{\([0-9][0-9]*\):[^:]*:\([0-9a-fA-F][0-9a-fA-F]*\)}.*/\1 \2/p' \
    | while read -r id fl; do
        [ "$id" = "0" ] && continue
        [ -n "$fl" ] || continue
        if (( (16#$fl & 0x1000) != 0 )); then echo "$id"; fi
      done | head -n 1)
fi
if [ -z "$WORK" ]; then
  bad "没自动找到工作资料，下面是全部用户，手动指定： bash wb-ime.sh <id>"
  R 'pm list users'
  exit 1
fi
ok "工作资料用户 id = $WORK"

step "3/4 把输入法装进去"
OUT=$(R "pm install-existing --user $WORK $PKG")
info "${OUT:-（无输出）}"
case "$OUT" in
  *"installed for user"*) ok "已装入工作资料" ;;
  *"not installed for"*|*"Unknown package"*) bad "主空间里没有这个包：$PKG"; exit 1 ;;
esac

step "4/4 设为工作资料的默认输入法"
R "ime enable --user $WORK $IME" >/dev/null
OUT=$(R "ime set --user $WORK $IME")
info "${OUT:-（无输出）}"
NOW=$(R "settings --user $WORK get secure default_input_method" | tr -d '\r\n ')
if [ "$NOW" = "$IME" ]; then
  ok "工作资料默认输入法已设为 $IME"
  info "进工作资料点任意输入框，就会出现和主空间一样的输入法了。"
  info "词库/皮肤不共享，属于正常；想同步就在输入法里登录同一账号。"
else
  bad "设置后读到的是：$NOW"
  info "如果为空，进工作资料手动打开一次输入法再重试本脚本。"
  exit 1
fi

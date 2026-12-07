#!/data/data/com.termux/files/usr/bin/bash
# WorkBuddy 手机端部署（国内镜像版，不需要 root，不碰 Docker Hub / proot-distro）
#
# 用法:
#   bash wb.sh              一键：下 rootfs → 装客户端 → VNC 登录 → 取 token → 签到 → 开每日自动
#   bash wb.sh token        token 过期后重新取
#   bash wb.sh refresh      用 refresh 凭证自动续期（不需要开图形界面）
#   bash wb.sh checkin      手动签到
#   bash wb.sh status       查看状态
#   bash wb.sh auto [off]   开关每日自动签到
#   bash wb.sh stop         关闭图形界面
set -uo pipefail

APP="$HOME/.wb"
ROOT="$HOME/.wb-root"
PREFIX_DIR="${PREFIX:-/data/data/com.termux/files/usr}"
MARK="$ROOT/root/.wb-ok"
INFO_FILE="$ROOT/root/.config/CodeBuddyExtension/Data/Public/auth/workbuddy-desktop.info"
WAIT=1500
MIRROR_BASE="https://mirrors.tuna.tsinghua.edu.cn/lxc-images/images/debian/bookworm"
ARCH_PATH="arm64"
LOADER="/lib/ld-linux-aarch64.so.1"
LIBPATH="/usr/lib/aarch64-linux-gnu:/usr/lib"
L2S="--link2symlink"

step() { printf "\n\033[1;36m===== %s =====\033[0m\n" "$1"; }
info() { printf "%s\n" "$1"; }
warn() { printf "\033[1;33m[提示] %s\033[0m\n" "$1"; }
bad()  { printf "\033[1;31m[失败] %s\033[0m\n" "$1"; }

detect_arch() {
  case "$(uname -m)" in
    aarch64|arm64)
      ARCH_PATH="arm64"
      LOADER="/lib/ld-linux-aarch64.so.1"
      LIBPATH="/usr/lib/aarch64-linux-gnu:/usr/lib" ;;
    x86_64|amd64)
      ARCH_PATH="amd64"
      LOADER="/lib64/ld-linux-x86-64.so.2"
      LIBPATH="/usr/lib/x86_64-linux-gnu:/usr/lib:/lib32" ;;
    *) bad "这个架构 ($(uname -m)) 不支持，需要用 64 位 Termux"; return 1 ;;
  esac
}

# 统一入口：在 rootfs 里以 root 身份执行命令。
# 直接 proot /usr/bin/env 在本机会报 execve ENOENT（proot 解析 ELF 解释器失败），
# 所以显式用容器内的 ld.so 启动，实测可用；同时清掉 Termux 的 LD_PRELOAD 干扰。
RUN() {
  env -u LD_PRELOAD proot $L2S -0 -r "$ROOT" \
    -b /dev -b /proc -b /sys \
    -w /root \
    "$LOADER" --library-path "$LIBPATH" \
    /usr/bin/env -i \
      HOME=/root TERM=xterm-256color LANG=C.UTF-8 \
      PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
      "$@"
}

# 启动自检：带 link2symlink 起不来就退回不带，两种都不行才报错
probe_run() {
  if RUN true >/dev/null 2>&1; then return 0; fi
  warn "带 link2symlink 启动失败，改用普通模式"
  L2S=""
  if RUN true >/dev/null 2>&1; then return 0; fi
  bad "容器无法启动，输出如下："
  RUN true 2>&1 | tail -20
  return 1
}

mkdir -p "$APP"

# ---------- 内嵌: 取 token 的 JS（在客户端进程内运行） ----------
write_token_js() {
cat > "$APP/wb-token.js" <<'JS'
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const REL=['CodeBuddyExtension','Data','Public','auth','workbuddy-desktop.info'];
function find(){
  const home=process.env.HOME||process.env.USERPROFILE||'',l=[];
  if(process.env.LOCALAPPDATA)l.push(path.join(process.env.LOCALAPPDATA,...REL));
  if(process.env.APPDATA)l.push(path.join(process.env.APPDATA,...REL));
  if(home){l.push(path.join(home,'Library','Application Support',...REL));l.push(path.join(home,'.config',...REL));}
  for(const p of l){try{if(fs.existsSync(p))return p;}catch(e){}}
  function walk(d,dep){
    if(dep>7)return null;
    let es=[];try{es=fs.readdirSync(d,{withFileTypes:true});}catch(e){return null;}
    for(const e of es){if(e.isFile()&&e.name==='workbuddy-desktop.info')return path.join(d,e.name);}
    for(const e of es){if(e.isDirectory()){const r=walk(path.join(d,e.name),dep+1);if(r)return r;}}
    return null;
  }
  for(const r of [home,'/root','/home']){if(r){const p=walk(r,0);if(p)return p;}}
  return null;
}
function u32(n){const b=Buffer.alloc(4);b.writeUInt32BE(n>>>0,0);return b;}
function lp(s){const b=Buffer.from(String(s),'utf8');return Buffer.concat([u32(b.length),b]);}
function aad(k,s){return Buffer.concat([Buffer.from('WB-AAD\0','utf8'),Buffer.from([1]),lp('WBEV1'),lp('sym-v1'),u32(s),lp(k),Buffer.from([2,0,0])]);}
function key(){
  const m=process._linkedBinding('electron_browser_workbuddy_storage');
  let r=m.loggerGet();if(Buffer.isBuffer(r))r=r.toString('utf8');
  const o=JSON.parse(r);if(!o||!o.atRestSecretKey)throw new Error('no atRestSecretKey');
  return crypto.createHash('sha256').update(String(o.atRestSecretKey),'utf8').digest();
}
function dec(env,k){
  const o=JSON.parse(Buffer.from(env,'base64').toString('utf8'));
  const d=crypto.createDecipheriv('aes-256-gcm',k,Buffer.from(o.nonce,'base64'));
  d.setAuthTag(Buffer.from(o.authTag,'base64'));
  d.setAAD(aad(o.keyId,o.suite));
  return Buffer.concat([d.update(Buffer.from(o.ciphertext,'base64')),d.final()]).toString('utf8');
}
function juid(t){
  try{const o=JSON.parse(Buffer.from(t.split('.')[1].replace(/-/g,'+').replace(/_/g,'/'),'base64').toString('utf8'));
  for(const k of ['uid','userId','user_id','sub','accountId'])if(o[k])return String(o[k]);}catch(e){}
  return '';
}
const f=find();
if(!f){console.error('找不到登录态文件，请先在 VNC 里完成登录');process.exit(2);}
const c=JSON.parse(fs.readFileSync(f,'utf8')),a=c.auth||c;
let t=a.accessToken;
if(!t){console.error('没有 accessToken');process.exit(3);}
if(typeof t==='object'){if(!t.envelope){console.error('accessToken 格式不认识');process.exit(4);}t=dec(t.envelope,key());}
const dom=String(a.domain||c.domain||'www.workbuddy.cn');
let u=a.uid||a.userId||a.user_id||(a.user&&(a.user.uid||a.user.id))||'';
u=u?String(u):juid(t);
let rt='';
try{
  const r0=a.refreshToken;
  if(r0&&typeof r0==='object'&&r0.envelope)rt=dec(r0.envelope,key());
  else if(typeof r0==='string')rt=r0;
}catch(e){}
let e=Number(a.refreshExpiresAt||0);
if(!e&&a.refreshExpiresIn)e=Date.now()+Number(a.refreshExpiresIn)*1000;
const blob='WB1.'+Buffer.from(JSON.stringify({d:dom,t:t,u:u,r:rt,e:e}),'utf8').toString('base64').replace(/\+/g,'-').replace(/\//g,'_').replace(/=+/g,'');
console.log(blob);
JS
}

# ---------- 内嵌: 手机端签到程序 ----------
write_app_py() {
cat > "$APP/app.py" <<'PY'
import base64, datetime, json, os, signal, subprocess, sys, time
import urllib.error, urllib.request

APP = os.path.join(os.environ.get("HOME", "."), ".wb")
TOK = os.path.join(APP, "accounts.json")
OLD = os.path.join(APP, "token.json")
LOG = os.path.join(APP, "checkin.log")
PID = os.path.join(APP, "daemon.pid")
DOM = "www.workbuddy.cn"


def log(m):
    line = "[%s] %s" % (datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), m)
    print(line, flush=True)
    try:
        os.makedirs(APP, exist_ok=True)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except Exception:
        pass


def load():
    """返回账号列表"""
    try:
        with open(TOK, "r", encoding="utf-8") as f:
            o = json.load(f)
        if isinstance(o, dict) and isinstance(o.get("accounts"), list):
            return o["accounts"]
        if isinstance(o, dict) and o.get("accessToken"):
            return [o]
    except Exception:
        pass
    try:
        with open(OLD, "r", encoding="utf-8") as f:
            o = json.load(f)
        if isinstance(o, dict) and o.get("accessToken"):
            save([o])
            try:
                os.remove(OLD)
            except Exception:
                pass
            return [o]
    except Exception:
        pass
    return []


def save(accts):
    os.makedirs(APP, exist_ok=True)
    with open(TOK, "w", encoding="utf-8") as f:
        json.dump({"accounts": accts}, f, ensure_ascii=False)
    try:
        os.chmod(TOK, 0o600)
    except Exception:
        pass


def jwt(t):
    try:
        s = t.split(".")[1]
        s += "=" * (-len(s) % 4)
        return json.loads(base64.urlsafe_b64decode(s.encode()).decode())
    except Exception:
        return {}


def api(acct, path):
    dom = (acct.get("domain") or DOM).replace("https://", "").replace("http://", "").strip().rstrip("/")
    req = urllib.request.Request(
        "https://" + dom + path,
        data=b"{}",
        method="POST",
        headers={
            "Authorization": "Bearer " + str(acct.get("accessToken") or ""),
            "Content-Type": "application/json",
            "X-User-Id": str(acct.get("uid") or ""),
            "Accept": "application/json",
            "User-Agent": "WorkBuddy",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8"))
        except Exception:
            return e.code, {}
    except Exception as e:
        return 0, {"error": str(e)}


def checkin():
    accts = load()
    if not accts:
        log("还没导入凭证，先运行： bash ~/wb.sh token")
        return 2
    rc = 0
    changed = False
    for a in accts:
        if not a.get("uid"):
            a["uid"] = str(jwt(a.get("accessToken") or "").get("uid") or "")
            changed = True
        who = a.get("uid") or "未知账号"
        st, data = api(a, "/v2/billing/meter/daily-checkin")
        if st == 401 and apply_refresh(a):
            changed = True
            st, data = api(a, "/v2/billing/meter/daily-checkin")
        code = data.get("code") if isinstance(data, dict) else None
        if st == 401:
            log("[%s] 凭证已失效，需要重新取 token： bash ~/wb.sh token" % who)
            rc = max(rc, 3)
        elif st == 200 and code == 0:
            log("[%s] 签到成功，今日积分已领取。" % who)
        elif code == 10001:
            log("[%s] 今天已经签到过了。" % who)
        else:
            log("[%s] 签到未成功：HTTP %s  %s" % (who, st, json.dumps(data, ensure_ascii=False)))
            rc = max(rc, 1)
    if changed:
        save(accts)
    return rc


def _ts(v, base=None):
    """把时间字段统一成绝对秒：兼容 毫秒时间戳 / 秒时间戳 / 剩余秒数(如 5183999)"""
    try:
        n = float(v or 0)
    except Exception:
        return 0
    if n <= 0:
        return 0
    if n > 1e12:            # 毫秒
        return int(n // 1000)
    if n > 1e8:             # 秒级时间戳（1973 年以后）
        return int(n)
    return int((base if base else time.time()) + n)   # 剩余秒数


def do_import(blob):
    blob = (blob or "").strip()
    if not blob:
        print("粘贴 WB1. 开头的那一行：", flush=True)
        blob = sys.stdin.readline()
    if blob.startswith("WB1."):
        blob = blob[4:]
    blob = blob.replace("\n", "").replace("\r", "").replace(" ", "")
    blob += "=" * (-len(blob) % 4)
    o = json.loads(base64.urlsafe_b64decode(blob.encode()).decode())
    acct = {"domain": o.get("d") or DOM, "accessToken": o.get("t") or "", "uid": str(o.get("u") or "")}
    if o.get("r"):
        acct["refreshToken"] = o.get("r")
    if o.get("e"):
        acct["refreshExpiresAt"] = _ts(o.get("e"))
    if not acct["accessToken"]:
        log("凭证里没有 token")
        return 1
    if not acct["uid"]:
        acct["uid"] = str(jwt(acct["accessToken"]).get("uid") or "")
    accts = [x for x in load() if str(x.get("uid") or "") != acct["uid"] or not acct["uid"]]
    accts.append(acct)
    save(accts)
    exp = jwt(acct["accessToken"]).get("exp")
    when = datetime.datetime.fromtimestamp(int(exp)).strftime("%Y-%m-%d") if exp else "未知"
    log("凭证已导入（uid=%s），当前共 %d 个账号，到期约 %s" % (acct["uid"] or "?", len(accts), when))
    return 0


def post_refresh(a):
    dom = (a.get("domain") or DOM).replace("https://", "").replace("http://", "").strip().rstrip("/")
    req = urllib.request.Request(
        "https://" + dom + "/v2/auth/token/refresh",
        data=b"{}",
        method="POST",
        headers={
            "X-Refresh-Token": str(a.get("refreshToken") or ""),
            "X-Auth-Refresh-Source": "plugin",
            "X-Domain": dom,
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": "WorkBuddy",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            return r.status, json.loads(r.read().decode("utf-8"))
    except urllib.error.HTTPError as e:
        try:
            return e.code, json.loads(e.read().decode("utf-8"))
        except Exception:
            return e.code, {}
    except Exception as e:
        return 0, {"error": str(e)}


def apply_refresh(a):
    """用 refreshToken 换新 accessToken，成功返回 True"""
    if not a.get("refreshToken"):
        return False
    st, data = post_refresh(a)
    d = data.get("data") if isinstance(data, dict) else None
    if st != 200 or not isinstance(d, dict) or not d.get("accessToken"):
        return False
    a["accessToken"] = d.get("accessToken")
    if d.get("refreshToken"):
        a["refreshToken"] = d.get("refreshToken")
    if d.get("refreshExpiresAt") or d.get("refreshExpiresIn"):
        a["refreshExpiresAt"] = _ts(d.get("refreshExpiresAt") or d.get("refreshExpiresIn"))
    a["lastRefreshTime"] = int(time.time())
    return True


def do_refresh(force=False):
    accts = load()
    if not accts:
        log("还没导入凭证，先运行： bash ~/wb.sh token")
        return 2
    rc = 0
    changed = False
    for a in accts:
        who = a.get("uid") or "未知账号"
        exp = int(jwt(a.get("accessToken") or "").get("exp") or 0)
        left = (exp - int(time.time())) if exp else 0
        if not force and left > 3 * 86400:
            log("[%s] 到期还有 %d 天，暂不续期" % (who, left // 86400))
            continue
        if not a.get("refreshToken"):
            log("[%s] 这份凭证没有续期能力，只能重新登录： bash ~/wb.sh gui" % who)
            rc = max(rc, 3)
            continue
        if apply_refresh(a):
            ne = int(jwt(a["accessToken"]).get("exp") or 0)
            when = datetime.datetime.fromtimestamp(ne).strftime("%Y-%m-%d") if ne else "未知"
            log("[%s] 续期成功，新到期 %s" % (who, when))
            changed = True
        else:
            log("[%s] 续期失败（refresh 可能已超 60 天），需要重新登录： bash ~/wb.sh gui" % who)
            rc = max(rc, 3)
    if changed:
        save(accts)
    return rc


def read_pid():
    try:
        with open(PID, "r") as f:
            return int(f.read().strip())
    except Exception:
        return 0


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except Exception:
        return False


def status():
    accts = load()
    if not accts:
        log("状态：未导入凭证")
        return 1
    log("账号数：%d" % len(accts))
    for a in accts:
        exp = jwt(a.get("accessToken", "")).get("exp") or _ts(a.get("expiresAt"))
        rexp = _ts(a.get("refreshExpiresAt"))
        log("  uid=%s  到期=%s  续期=%s" % (
            a.get("uid") or "(空)",
            datetime.datetime.fromtimestamp(int(exp)).strftime("%Y-%m-%d") if exp else "未知",
            ("可用到 " + datetime.datetime.fromtimestamp(int(rexp)).strftime("%Y-%m-%d")) if (a.get("refreshToken") and rexp) else "无（需重新登录）"))
    pid = read_pid()
    log("自动签到：%s" % ("运行中 (PID %d)" % pid if pid and alive(pid) else "未开启"))
    return 0


def auto_on():
    pid = read_pid()
    if pid and alive(pid):
        log("自动签到已经在运行 (PID %d)" % pid)
        return 0
    try:
        os.remove(PID)
    except Exception:
        pass
    p = subprocess.Popen([sys.executable, "-u", os.path.abspath(__file__), "daemon"],
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True, cwd=APP)
    log("已开启自动签到（PID %d），每天 00:05" % p.pid)
    return 0


def auto_off():
    pid = read_pid()
    if pid and alive(pid):
        try:
            os.kill(pid, signal.SIGTERM)
        except Exception:
            pass
        log("已关闭自动签到 (PID %d)" % pid)
    else:
        log("自动签到当前没有运行")
    try:
        os.remove(PID)
    except Exception:
        pass
    return 0


def daemon():
    with open(PID, "w") as f:
        f.write(str(os.getpid()))
    log("守护进程启动 (PID %d)，每天 00:05 自动签到" % os.getpid())
    try:
        while True:
            now = datetime.datetime.now()
            t = now.replace(hour=0, minute=5, second=0, microsecond=0)
            if now >= t:
                t += datetime.timedelta(days=1)
            log("下次签到：%s" % t.strftime("%Y-%m-%d %H:%M"))
            time.sleep(max(1, (t - now).total_seconds()))
            try:
                do_refresh(False)
            except Exception:
                pass
            checkin()
            time.sleep(90)
    finally:
        try:
            os.remove(PID)
        except Exception:
            pass


cmd = sys.argv[1] if len(sys.argv) > 1 else "checkin"
if cmd == "checkin":
    sys.exit(checkin())
elif cmd == "import":
    sys.exit(do_import(" ".join(sys.argv[2:]) if len(sys.argv) > 2 else ""))
elif cmd == "refresh":
    sys.exit(do_refresh(force=len(sys.argv) > 2 and sys.argv[2] in ("force", "-f")))
elif cmd == "status":
    sys.exit(status())
elif cmd == "auto":
    sys.exit(auto_off() if len(sys.argv) > 2 and sys.argv[2] in ("off", "stop", "0") else auto_on())
elif cmd == "daemon":
    sys.exit(daemon())
else:
    print("用法: app.py [checkin|import|status|auto [off]|daemon]")
    sys.exit(1)
PY
}

ensure_python() {
  if ! command -v python3 >/dev/null 2>&1; then
    pkg install -y python || pkg install -y python3 || { bad "Python 安装失败"; return 1; }
  fi
}

ensure_tools() {
  local miss=""
  command -v proot >/dev/null 2>&1 || miss="$miss proot"
  command -v curl >/dev/null 2>&1 || miss="$miss curl"
  command -v xz >/dev/null 2>&1 || miss="$miss xz-utils"
  [ -z "$miss" ] && return 0
  info "安装 Termux 依赖:$miss"
  pkg install -y $miss || { bad "依赖安装失败"; return 1; }
}

bin_path() { cat "$ROOT/opt/.wb-bin" 2>/dev/null; }

rootfs_ok() {
  [ -f "$ROOT/.wb-rootfs-ok" ] && [ -x "$ROOT/usr/bin/env" ] && [ -x "$ROOT/usr/bin/apt-get" ]
}

stop_gui() {
  if [ -x "$ROOT/bin/bash" ]; then
    RUN bash -lc 'pkill -f workbuddy 2>/dev/null; pkill -x x11vnc 2>/dev/null; pkill -x Xvfb 2>/dev/null; true' >/dev/null 2>&1
  fi
  for n in gui vnc xvfb; do
    if [ -f "$APP/$n.pid" ]; then
      p=$(cat "$APP/$n.pid" 2>/dev/null)
      [ -n "${p:-}" ] && kill "$p" 2>/dev/null
      rm -f "$APP/$n.pid"
    fi
  done
}

latest_snapshot() {
  curl -sS -m 25 "$MIRROR_BASE/$ARCH_PATH/default/" \
    | tr '<' '\n' | grep -oE '[0-9]{8}_[0-9]{2}:[0-9]{2}' | sort -u | tail -1
}

fetch_rootfs() {
  local ts dir url i sz
  sz=$(stat -c %s "$APP/rootfs.tar.xz" 2>/dev/null || echo 0)
  if [ "$sz" -gt 50000000 ]; then
    info "复用已下载的 rootfs.tar.xz（$((sz / 1048576))MB）"
    return 0
  fi
  ts="${WB_TS:-}"
  [ -n "$ts" ] || ts=$(latest_snapshot)
  [ -n "$ts" ] || { bad "取不到镜像列表（网络不通？）"; return 1; }
  dir="$MIRROR_BASE/$ARCH_PATH/default/$ts"
  url="$dir/rootfs.tar.xz"
  info "镜像: $url"
  for i in 1 2 3; do
    if curl -fL --retry 3 -m 1800 -o "$APP/rootfs.tar.xz" "$url"; then return 0; fi
    warn "下载失败，重试 $i"
    sleep 3
  done
  return 1
}

init_rootfs() {
  [ -d "$ROOT/etc" ] || { bad "rootfs 里没有 /etc，解压不完整"; return 1; }
  mkdir -p "$ROOT/root" "$ROOT/etc/apt" 2>/dev/null
  rm -f "$ROOT/etc/resolv.conf" 2>/dev/null
  printf 'nameserver 114.114.114.114\nnameserver 223.5.5.5\n' > "$ROOT/etc/resolv.conf" \
    || { bad "写 resolv.conf 失败"; return 1; }
  rm -f "$ROOT/etc/apt/sources.list" 2>/dev/null
  cat > "$ROOT/etc/apt/sources.list" <<'EOS'
deb http://mirrors.tuna.tsinghua.edu.cn/debian bookworm main contrib non-free non-free-firmware
deb http://mirrors.tuna.tsinghua.edu.cn/debian bookworm-updates main contrib non-free non-free-firmware
deb http://mirrors.tuna.tsinghua.edu.cn/debian-security bookworm-security main contrib non-free non-free-firmware
EOS
  rm -f "$ROOT"/etc/apt/sources.list.d/*.list 2>/dev/null || true
  touch "$ROOT/.wb-rootfs-ok"
}

rootfs_unpacked() {
  [ -x "$ROOT/usr/bin/env" ] || return 1
  [ -x "$ROOT/usr/bin/apt-get" ] || return 1
  [ -f "$ROOT/etc/debian_version" ] || return 1
  [ -e "$ROOT/lib/ld-linux-aarch64.so.1" ] || [ -e "$ROOT/lib/ld-linux-x86-64.so.2" ] \
    || [ -e "$ROOT/lib64/ld-linux-x86-64.so.2" ] || return 1
  return 0
}

extract_rootfs() {
  [ -s "$APP/rootfs.tar.xz" ] || { bad "rootfs 文件为空"; return 1; }
  rm -rf "$ROOT"; mkdir -p "$ROOT"
  info "解压中，约 466MB，请稍等..."
  local ok=0
  # 本机内核禁止创建硬链接，先用 proot 的 link2symlink 把硬链接改成软链接
  proot --link2symlink -0 -r / -w "$ROOT" \
    "$PREFIX_DIR/bin/tar" -xf "$APP/rootfs.tar.xz" -C "$ROOT" 2>"$APP/tar.err" && ok=1
  if [ "$ok" = "0" ]; then
    warn "proot 解压失败，退回普通 tar"
    rm -rf "$ROOT"; mkdir -p "$ROOT"
    tar -xf "$APP/rootfs.tar.xz" -C "$ROOT" 2>"$APP/tar.err" && ok=1
  fi
  if [ "$ok" = "0" ]; then
    warn "改用 --hard-dereference（用复制代替硬链接）"
    rm -rf "$ROOT"; mkdir -p "$ROOT"
    tar --hard-dereference -xf "$APP/rootfs.tar.xz" -C "$ROOT" 2>"$APP/tar.err" && ok=1
  fi
  if [ "$ok" = "0" ]; then
    rm -rf "$ROOT"
    bad "解压失败，最后几行报错："
    tail -5 "$APP/tar.err" 2>/dev/null
    return 1
  fi
  rootfs_unpacked || { rm -rf "$ROOT"; bad "解压出来的系统不完整，已清掉，请重跑"; return 1; }
  init_rootfs || { rm -rf "$ROOT"; return 1; }
  rm -f "$APP/rootfs.tar.xz"
}

# 容器内 DNS 不可用（Android 不放行直连 DNS），
# 在 Termux 侧解析出 IP 写进容器的 /etc/hosts，这样 apt 走 hosts 就能上网
prepare_hosts() {
  local h ip tuna_ip=""
  mkdir -p "$ROOT/etc"
  [ -f "$ROOT/etc/hosts" ] || : > "$ROOT/etc/hosts"
  for h in mirrors.tuna.tsinghua.edu.cn download.codebuddy.cn www.workbuddy.cn workbuddy.cn api.workbuddy.cn; do
    ip=$(curl -sS -m 10 -o /dev/null -w '%{remote_ip}' "http://$h/" 2>/dev/null)
    if [ -z "$ip" ] || [ "$ip" = "0.0.0.0" ]; then
      ip=$(curl -sS -m 10 -o /dev/null -w '%{remote_ip}' "https://$h/" 2>/dev/null)
    fi
    if [ -n "$ip" ] && [ "$ip" != "0.0.0.0" ]; then
      grep -v " $h$" "$ROOT/etc/hosts" > "$ROOT/etc/hosts.new" 2>/dev/null || :
      printf '%s %s\n' "$ip" "$h" >> "$ROOT/etc/hosts.new"
      mv "$ROOT/etc/hosts.new" "$ROOT/etc/hosts"
      info "hosts: $h -> $ip"
      [ "$h" = "mirrors.tuna.tsinghua.edu.cn" ] && tuna_ip="$ip"
    else
      warn "解析不到 $h，容器内可能连不上网"
    fi
  done
  # 每次强制重写回域名源（历史上改过 IP 源，残留会导致索引对不上）
  rm -f "$ROOT/etc/apt/sources.list"
  cat > "$ROOT/etc/apt/sources.list" <<'EOS'
deb http://mirrors.tuna.tsinghua.edu.cn/debian bookworm main contrib non-free non-free-firmware
deb http://mirrors.tuna.tsinghua.edu.cn/debian bookworm-updates main contrib non-free non-free-firmware
deb http://mirrors.tuna.tsinghua.edu.cn/debian-security bookworm-security main contrib non-free non-free-firmware
EOS
  info "apt 源已重置为清华域名源"
}

fetch_deb() {
  local url="https://download.codebuddy.cn/workbuddy/saas/linux-arm64-deb/WorkBuddy-linux-arm64-deb-5.6.2.40046327-c7b525f3.deb"
  local i
  if [ -s "$APP/wb.deb" ]; then
    info "复用已下载的客户端安装包"
    return 0
  fi
  for i in 1 2 3; do
    if curl -fL --retry 3 -m 900 -o "$APP/wb.deb" "$url"; then return 0; fi
    warn "客户端下载失败，重试 $i"
    sleep 3
  done
  return 1
}

install_all() {
  step "0/6 环境检查"
  command -v pkg >/dev/null 2>&1 || { bad "必须在 Termux 里运行"; exit 1; }
  detect_arch || exit 1
  termux-wake-lock 2>/dev/null || warn "拿不到 wake-lock，安装期间请插电、别锁屏"
  info "剩余空间："; df -h "$HOME" | tail -1
  ensure_python || exit 1
  ensure_tools || exit 1

  if rootfs_ok && [ -f "$MARK" ]; then
    info "已装过 WorkBuddy，跳过下载与安装"
    return 0
  fi

  if ! rootfs_ok; then
    if rootfs_unpacked; then
      info "rootfs 已解压完成，直接初始化"
      init_rootfs || exit 1
    else
      [ -d "$ROOT" ] && warn "发现不完整的 rootfs（上次中断），会重新解压"
      step "1/6 下载 Debian 根文件系统（国内镜像）"
      fetch_rootfs || { bad "下载失败，检查网络后重跑"; exit 1; }
      step "2/6 解压并初始化"
      extract_rootfs || exit 1
    fi
    info "rootfs 就绪：$ROOT"
  else
    info "复用已有 rootfs：$ROOT"
  fi

  probe_run || exit 1
  prepare_hosts
  step "3/6 容器内安装 WorkBuddy（最慢，请耐心）"
  fetch_deb || { bad "客户端安装包下载失败"; exit 1; }
  mkdir -p "$ROOT/tmp"
  cp "$APP/wb.deb" "$ROOT/tmp/wb.deb" || { bad "安装包送不进去"; exit 1; }
  cat > "$ROOT/root/install.sh" <<'EOS'
set -u
export DEBIAN_FRONTEND=noninteractive
apt-get -o Acquire::Retries=3 update >/tmp/upd.log 2>&1
tail -6 /tmp/upd.log
if ! apt-get -s install -y --no-install-recommends libgtk-3-0 >/tmp/chk.log 2>&1; then
  echo "[容器] apt 索引对不上，装不了。最后几行："
  tail -5 /tmp/chk.log
  exit 1
fi
BASE="ca-certificates procps dbus dbus-x11 xvfb x11vnc fonts-noto-cjk xdg-utils xz-utils"
apt-get install -y --no-install-recommends $BASE || apt-get install -y $BASE || true
LIBS="libgtk-3-0 libnotify4 libnss3 libxss1 libxtst6 libatspi2.0-0 libuuid1 libsecret-1-0 \
libgbm1 libdrm2 libxkbcommon0 libxcomposite1 libxdamage1 libxrandr2 libpango-1.0-0 \
libcairo2 libatk1.0-0 libatk-bridge2.0-0 libcups2 libpulse0 libegl1 libgles2 libx11-xcb1"
if ! apt-get install -y --no-install-recommends $LIBS; then
  echo "[容器] 整组失败，逐个尝试（兼容 xxx-t64 改名）"
  for p in $LIBS libasound2; do
    if apt-get install -y --no-install-recommends "$p" >/dev/null 2>&1; then echo "  ok   $p"
    elif apt-get install -y --no-install-recommends "${p}t64" >/dev/null 2>&1; then echo "  ok   ${p}t64"
    else echo "  skip $p"; fi
  done
fi
apt-get install -y --no-install-recommends libasound2 >/dev/null 2>&1 \
  || apt-get install -y --no-install-recommends libasound2t64 >/dev/null 2>&1 || true
URL="(客户端已由 Termux 侧下载)"
[ -s /tmp/wb.deb ] || { echo "[容器] 没找到 /tmp/wb.deb，安装包没送进来"; exit 1; }
dpkg -i /tmp/wb.deb || apt-get -f install -y || true
BIN=""
for c in /opt/WorkBuddy/workbuddy /opt/workbuddy/workbuddy /usr/bin/workbuddy /usr/share/workbuddy/workbuddy; do
  [ -x "$c" ] && BIN="$c" && break
done
[ -n "$BIN" ] || BIN=$(find /opt /usr -maxdepth 3 -name workbuddy -type f -perm -u+x 2>/dev/null | head -1)
[ -n "$BIN" ] || { echo "[容器] 没找到可执行文件"; ls -la /opt; exit 1; }
echo "$BIN" > /opt/.wb-bin
touch /root/.wb-ok
echo "[容器] 完成: $BIN"
EOS
  RUN bash /root/install.sh || { bad "容器内安装失败，看上面报错"; exit 1; }
}

# 后台起一个容器内程序（独立 proot 进程，互不拖累）
wb_bg() {
  local name="$1"; shift
  nohup env -u LD_PRELOAD proot $L2S -0 -r "$ROOT" -b /dev -b /proc -b /sys -w /root \
    "$LOADER" --library-path "$LIBPATH" \
    /usr/bin/env -i HOME=/root TERM=xterm-256color LANG=C.UTF-8 DISPLAY=:1 \
      PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
      "$@" >"$APP/$name.log" 2>&1 &
  echo $! > "$APP/$name.pid"
}

start_gui() {
  step "4/6 启动虚拟桌面"
  local BIN
  stop_gui
  sleep 1
  # Termux 被杀过的话残留的 X 锁会让 Xvfb 报 "Server is already active for display 1"
  RUN sh -c 'pkill -x Xvfb 2>/dev/null; pkill -x x11vnc 2>/dev/null; rm -f /tmp/.X1-lock /tmp/.X11-unix/X1; true' >/dev/null 2>&1
  rm -f "$ROOT/tmp/.X1-lock" "$ROOT/tmp/.X11-unix/X1" 2>/dev/null
  sleep 1
  termux-wake-lock 2>/dev/null || warn "拿不到 wake-lock，切换应用时容器可能被杀"
  wb_bg xvfb /usr/bin/Xvfb :1 -screen 0 1280x800x24
  sleep 3
  wb_bg vnc /usr/bin/x11vnc -display :1 -forever -nopw -shared -rfbport 5900 -localhost -noshm
  sleep 2
  BIN=$(bin_path)
  [ -n "${BIN:-}" ] || BIN=/opt/WorkBuddy/workbuddy
  wb_bg gui /usr/bin/dbus-run-session -- "$BIN" --no-sandbox --disable-gpu --disable-dev-shm-usage
  sleep 8
  if python3 -c 'import socket,sys
s=socket.socket(); s.settimeout(2)
try: s.connect(("127.0.0.1",5900))
except Exception: sys.exit(1)' 2>/dev/null; then
    info "[本机] 5900 端口已开放，可以连了"
  else
    warn "5900 端口没开放，日志如下："
    tail -8 "$APP/vnc.log" 2>/dev/null
    tail -8 "$APP/xvfb.log" 2>/dev/null
    return 1
  fi
  echo ""
  echo "================================================================"
  echo " 用手机上的 VNC 客户端（bVNC / VNC Viewer）连接："
  echo "     地址 127.0.0.1    端口 5900"
  echo " 连上后在 WorkBuddy 窗口里登录。登录完回这里运行： bash ~/wb.sh token"
  echo "================================================================"
}

# 客户端登录后写入的位置可能随版本变化，这里在容器内自动找
find_info() {
  local p
  if [ -s "$INFO_FILE" ]; then return 0; fi
  [ -x "$ROOT/bin/bash" ] || return 1
  p=$(RUN find /root /home -maxdepth 8 -type f -name 'workbuddy-desktop.info' 2>/dev/null | head -n1)
  if [ -n "${p:-}" ] && [ -s "$ROOT$p" ]; then INFO_FILE="$ROOT$p"; info "登录态文件：$INFO_FILE"; return 0; fi
  p=$(RUN find /root /home -maxdepth 8 -type f -name '*.info' -path '*/auth/*' 2>/dev/null | head -n1)
  if [ -n "${p:-}" ] && [ -s "$ROOT$p" ]; then INFO_FILE="$ROOT$p"; info "登录态文件：$INFO_FILE"; return 0; fi
  return 1
}

wait_login() {
  step "5/6 等待登录"
  local w=0
  while [ "$w" -lt "$WAIT" ]; do
    if [ -s "$INFO_FILE" ] || find_info >/dev/null 2>&1; then
      info "检测到登录状态，继续。"
      sleep 3
      return 0
    fi
    sleep 5
    w=$((w + 5))
    [ $((w % 30)) -eq 0 ] && info "已等 $((w / 60)) 分 $((w % 60)) 秒……请在 VNC 里登录"
  done
  warn "等待超时。窗口还开着，登录完可以单独运行： bash wb.sh token"
  return 1
}

get_token() {
  step "取凭证"
  [ -x "$ROOT/bin/bash" ] || { bad "rootfs 还没准备好"; return 1; }
  probe_run || return 1
  if ! find_info; then
    bad "容器里没找到登录态文件（客户端可能没真正登录成功）"
    warn "下面是容器 /root/.config 的实际情况，请截图发我："
    RUN sh -c 'ls -la /root/.config 2>/dev/null; for d in /root/.config/*/; do echo "--- $d"; ls -la "$d" 2>/dev/null | head -8; done' 2>&1 | head -60
    return 1
  fi
  write_token_js
  cp "$APP/wb-token.js" "$ROOT/root/wb-token.js" || { bad "复制脚本失败"; return 1; }
  stop_gui
  sleep 2
  BIN=$(bin_path)
  OUT=$(RUN bash -lc "BIN='${BIN:-/opt/WorkBuddy/workbuddy}'; ELECTRON_RUN_AS_NODE=1 \"\$BIN\" /root/wb-token.js" 2>&1)
  BLOB=$(printf '%s\n' "$OUT" | grep -m1 '^WB1\.' | tr -d '\r')
  if [ -z "$BLOB" ]; then
    bad "没取到凭证，客户端输出如下："
    printf '%s\n' "$OUT"
    return 1
  fi
  printf '%s\n' "$BLOB" > "$APP/token.txt"
  return 0
}

vnc() {
  step "图形桌面诊断"
  info "--- xvfb.log ---"; tail -6 "$APP/xvfb.log" 2>/dev/null || info "(无)"
  info "--- vnc.log ---"; tail -8 "$APP/vnc.log" 2>/dev/null || info "(无)"
  info "--- gui.log ---"; tail -6 "$APP/gui.log" 2>/dev/null || info "(无)"
  probe_run >/dev/null 2>&1
  RUN bash -lc 'echo "--- 容器内进程 ---"; ps -ef 2>/dev/null | grep -E "Xvfb|x11vnc|workbuddy" | grep -v grep || echo "一个都没有"' 2>&1
  info "--- 宿主侧连通性 ---"
  python3 -c 'import socket,sys
s=socket.socket(); s.settimeout(2)
try:
    s.connect(("127.0.0.1",5900)); print("5900 可连")
except Exception as e:
    print("5900 不通:", e)' 2>&1
}

diag() {
  step "环境诊断"
  probe_run >/dev/null 2>&1
  prepare_hosts
  du -sh "$ROOT" 2>/dev/null
  RUN bash -c '
echo "== /etc/hosts =="; tail -4 /etc/hosts
echo "== sources.list =="; cat /etc/apt/sources.list
echo "== sources.list.d =="; ls -l /etc/apt/sources.list.d/ 2>&1
echo "== /etc/apt/apt.conf.d 里的代理 =="; grep -ril proxy /etc/apt/apt.conf.d/ 2>/dev/null || echo "(无)"
echo "== /var/lib/apt/lists =="; ls /var/lib/apt/lists 2>&1 | head -10
echo "== dpkg 包数 =="; grep -c "^Package:" /var/lib/dpkg/status 2>/dev/null
echo "== DNS =="; getent hosts mirrors.tuna.tsinghua.edu.cn || echo "DNS 解析失败"
echo "== apt-get update =="; apt-get update 2>&1 | tail -25; echo "update_rc=${PIPESTATUS[0]}"
echo "== 能否找到包 =="; apt-cache policy libgtk-3-0 | head -4
' 2>&1
  info "--- 登录态文件 ---"
  if find_info >/dev/null 2>&1; then
    ls -l "$INFO_FILE" 2>&1
  else
    info "没找到 workbuddy-desktop.info，容器里的 .config 目录："
    RUN sh -c 'for d in /root/.config/*/; do echo "--- $d"; ls -la "$d" 2>/dev/null | head -6; done' 2>&1 | head -40
  fi
}

all_flow() {
  write_app_py
  write_token_js
  install_all
  start_gui
  wait_login || return 1
  get_token || return 1
  step "6/6 导入并开启自动签到"
  python3 -u "$APP/app.py" import "$(cat "$APP/token.txt")"
  python3 -u "$APP/app.py" checkin
  python3 -u "$APP/app.py" auto
  echo ""
  echo "================================================================"
  echo " 完成。以后每天 00:05 自动签到，不需要再开 VNC。"
  echo " 状态: bash wb.sh status      手动签: bash wb.sh checkin"
  echo " token 支持自动续期: bash wb.sh refresh（每天自动签到前也会先续期）"
  echo "================================================================"
}

case "${1:-all}" in
  all|install|run|"") all_flow ;;
  token) write_token_js; get_token && step "导入" && python3 -u "$APP/app.py" import "$(cat "$APP/token.txt")" ;;
  refresh) ensure_python && write_app_py && python3 -u "$APP/app.py" refresh "${2:-}" ;;
  checkin) ensure_python && write_app_py && python3 -u "$APP/app.py" checkin ;;
  status) ensure_python && write_app_py && python3 -u "$APP/app.py" status ;;
  auto) ensure_python && write_app_py && python3 -u "$APP/app.py" auto "${2:-}" ;;
  stop) stop_gui; info "已关闭图形界面" ;;
  gui) [ -x "$ROOT/bin/bash" ] || { bad "rootfs 还没准备好"; exit 1; }
       termux-wake-lock 2>/dev/null || warn "拿不到 wake-lock"
       probe_run || exit 1
       start_gui ;;
  diag) detect_arch >/dev/null 2>&1; diag ;;
  vnc) vnc ;;
  *) echo "用法: $0 [all|token|refresh [force]|checkin|status|auto [off]|stop|gui|diag|vnc]"; exit 1 ;;
esac

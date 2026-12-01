#!/data/data/com.termux/files/usr/bin/bash
# 清理已失效的凭证
#   bash wb-clean.sh          只预览，不删
#   bash wb-clean.sh --yes    真正清理（会先备份 accounts.json）
set -uo pipefail
command -v python3 >/dev/null 2>&1 || pkg install -y python >/dev/null 2>&1
python3 -u - "${1:-}" <<'PY'
import base64, datetime, json, os, shutil, sys, time

DO = (sys.argv[1] if len(sys.argv) > 1 else "") in ("--yes", "-y", "yes")
APP = os.path.join(os.environ.get("HOME", "."), ".wb")
TOK = os.path.join(APP, "accounts.json")
NOW = int(time.time())


def load():
    with open(TOK, "r", encoding="utf-8") as f:
        o = json.load(f)
    if isinstance(o, dict) and isinstance(o.get("accounts"), list):
        return o["accounts"]
    if isinstance(o, dict) and o.get("accessToken"):
        return [o]
    return []


def jwt(t):
    try:
        s = t.split(".")[1]
        s += "=" * (-len(s) % 4)
        return json.loads(base64.urlsafe_b64decode(s.encode()).decode())
    except Exception:
        return {}


def ts(v):
    try:
        v = int(v)
    except Exception:
        return 0
    return v // 1000 if v > 10 ** 12 else v


def fmt(v):
    return datetime.datetime.fromtimestamp(v).strftime("%Y-%m-%d %H:%M") if v else "无"


def state(a):
    exp = int(jwt(a.get("accessToken") or "").get("exp") or 0)
    rexp = ts(a.get("refreshExpiresAt"))
    has_r = bool(a.get("refreshToken"))
    if exp > NOW:
        return "ok", exp, rexp
    if has_r and (rexp == 0 or rexp > NOW):
        return "renew", exp, rexp
    return "dead", exp, rexp


try:
    accts = load()
except Exception as e:
    print("读不到 %s：%s" % (TOK, e))
    sys.exit(1)
if not accts:
    print("没有账号记录：%s" % TOK)
    sys.exit(1)

seen, keep, dead, dup = {}, [], [], []
for a in accts:
    uid = str(a.get("uid") or "")
    if uid and uid in seen:
        dup.append(uid)
        continue
    st, exp, rexp = state(a)
    line = "  %-42s access到期 %s  refresh到期 %s" % ((uid or "(无uid)")[:40], fmt(exp), fmt(rexp))
    if st == "dead":
        dead.append(a)
        print(line + "  -> 已失效，待清理")
    else:
        seen[uid] = True
        keep.append(a)
        print(line + ("  -> 可续期" if st == "renew" else "  -> 正常"))

print("")
print("共 %d 条：保留 %d，已失效 %d，重复 %d" % (len(accts), len(keep), len(dead), len(dup)))

if not dead and not dup:
    print("没有需要清理的凭证。")
    sys.exit(0)
if not DO:
    print("这是预览。确认清理请执行： bash ~/wb-clean.sh --yes")
    sys.exit(0)

bak = TOK + ".bak-" + datetime.datetime.now().strftime("%Y%m%d%H%M%S")
shutil.copy(TOK, bak)
with open(TOK, "w", encoding="utf-8") as f:
    json.dump({"accounts": keep}, f, ensure_ascii=False)
try:
    os.chmod(TOK, 0o600)
except Exception:
    pass
print("已清理 %d 条，备份在 %s" % (len(dead) + len(dup), bak))
PY

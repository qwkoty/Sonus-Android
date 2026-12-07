#!/data/data/com.termux/files/usr/bin/bash
# 手动运行：先看距续期还剩多久 → 到点才续期 → 然后签到
# 用法: bash wb-daily.sh            到期前 24 小时内才续期
#       WB_AHEAD_H=72 bash wb-daily.sh   改成提前 72 小时续期
set -uo pipefail
AHEAD="${WB_AHEAD_H:-24}"
command -v python3 >/dev/null 2>&1 || pkg install -y python >/dev/null 2>&1
python3 -u - "$AHEAD" <<'PY'
import base64, datetime, json, os, sys, time
import urllib.error, urllib.request

AHEAD_H = float(sys.argv[1]) if len(sys.argv) > 1 else 24.0
AHEAD = AHEAD_H * 3600
APP = os.path.join(os.environ.get("HOME", "."), ".wb")
TOK = os.path.join(APP, "accounts.json")
LOG = os.path.join(APP, "checkin.log")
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
    try:
        with open(TOK, "r", encoding="utf-8") as f:
            o = json.load(f)
        if isinstance(o, dict) and isinstance(o.get("accounts"), list):
            return o["accounts"]
        if isinstance(o, dict) and o.get("accessToken"):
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


def api(a, path):
    dom = (a.get("domain") or DOM).replace("https://", "").replace("http://", "").strip().rstrip("/")
    req = urllib.request.Request(
        "https://" + dom + path, data=b"{}", method="POST",
        headers={
            "Authorization": "Bearer " + str(a.get("accessToken") or ""),
            "Content-Type": "application/json",
            "X-User-Id": str(a.get("uid") or ""),
            "X-Domain": dom,
            "Accept": "application/json",
            "User-Agent": "WorkBuddy",
        })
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
    if not a.get("refreshToken"):
        return False
    dom = (a.get("domain") or DOM).replace("https://", "").replace("http://", "").strip().rstrip("/")
    req = urllib.request.Request(
        "https://" + dom + "/v2/auth/token/refresh", data=b"{}", method="POST",
        headers={
            "X-Refresh-Token": str(a.get("refreshToken")),
            "X-Auth-Refresh-Source": "plugin",
            "X-Domain": dom,
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": "WorkBuddy",
        })
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            body = json.loads(r.read().decode("utf-8"))
    except Exception:
        return False
    d = body.get("data") if isinstance(body, dict) else None
    if not isinstance(d, dict) or not d.get("accessToken"):
        return False
    a["accessToken"] = d["accessToken"]
    if d.get("refreshToken"):
        a["refreshToken"] = d["refreshToken"]
    if d.get("refreshExpiresAt") or d.get("refreshExpiresIn"):
        v = d.get("refreshExpiresAt") or d.get("refreshExpiresIn")
        v = float(v)
        if v > 1e12:
            v = int(v // 1000)
        elif v <= 1e8:
            v = int(time.time() + v)
        a["refreshExpiresAt"] = int(v)
    return True


def human(sec):
    sec = int(max(0, sec))
    d, r = divmod(sec, 86400)
    h, r = divmod(r, 3600)
    m = r // 60
    if d:
        return "%d天%d小时%d分" % (d, h, m)
    if h:
        return "%d小时%d分" % (h, m)
    return "%d分" % m


accts = load()
if not accts:
    log("还没导入凭证，先运行： bash ~/wb.sh token")
    sys.exit(2)

now = int(time.time())
due = []
changed = False

log("共 %d 个账号，续期阈值：剩余不足 %g 小时才续期" % (len(accts), AHEAD_H))
for a in accts:
    who = a.get("uid") or "未知账号"
    exp = int(jwt(a.get("accessToken") or "").get("exp") or 0)
    rexp = int(a.get("refreshExpiresAt") or 0)
    if not exp:
        if rexp:
            log("  [%s] access 到期未知｜refresh 可用到 %s" % (
                who, datetime.datetime.fromtimestamp(rexp).strftime("%Y-%m-%d %H:%M")))
        else:
            log("  [%s] 读不出到期时间，本次直接尝试续期" % who)
        due.append(a)
        continue
    exp_s = datetime.datetime.fromtimestamp(exp).strftime("%m-%d %H:%M")
    left = exp - now
    if left > AHEAD:
        log("  [%s] 到期 %s｜距离续期还有 %s（共剩 %s）" % (who, exp_s, human(left - AHEAD), human(left)))
    else:
        log("  [%s] 到期 %s｜已到续期时间（剩余 %s）" % (who, exp_s, human(left)))
        due.append(a)

for a in due:
    who = a.get("uid") or "未知账号"
    if not a.get("refreshToken"):
        log("  [%s] 没有 refresh 凭证，只能重新登录： bash ~/wb.sh gui" % who)
        continue
    if apply_refresh(a):
        ne = int(jwt(a["accessToken"]).get("exp") or 0)
        changed = True
        log("  [%s] 续期成功，新到期 %s" % (who, datetime.datetime.fromtimestamp(ne).strftime("%m-%d %H:%M") if ne else "未知"))
    else:
        log("  [%s] 续期失败（refresh 可能已过期），需要重新登录： bash ~/wb.sh gui" % who)

if changed:
    save(accts)

log("开始签到")
rc = 0
for a in accts:
    who = a.get("uid") or "未知账号"
    st, data = api(a, "/v2/billing/meter/daily-checkin")
    if st == 401 and apply_refresh(a):
        changed = True
        st, data = api(a, "/v2/billing/meter/daily-checkin")
    code = data.get("code") if isinstance(data, dict) else None
    if st == 200 and code == 0:
        log("  [%s] 签到成功，今日积分已领取" % who)
    elif code == 10001:
        log("  [%s] 今天已经签到过了" % who)
    elif st == 401:
        log("  [%s] 凭证失效，需要重新登录： bash ~/wb.sh gui" % who)
        rc = max(rc, 3)
    else:
        log("  [%s] 签到失败：HTTP %s  %s" % (who, st, json.dumps(data, ensure_ascii=False)))
        rc = max(rc, 1)

if changed:
    save(accts)
sys.exit(rc)
PY

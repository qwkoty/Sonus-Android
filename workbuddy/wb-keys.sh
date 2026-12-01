#!/data/data/com.termux/files/usr/bin/bash
# 诊断登录态字段（是否有可续期的 refresh 凭证）
set -uo pipefail
ROOT="$HOME/.wb-root"
LOADER="/lib/ld-linux-aarch64.so.1"
LIBPATH="/usr/lib/aarch64-linux-gnu:/usr/lib"
L2S="--link2symlink"
case "$(uname -m)" in
  x86_64|amd64) LOADER="/lib64/ld-linux-x86-64.so.2"; LIBPATH="/usr/lib/x86_64-linux-gnu:/usr/lib:/lib32" ;;
esac

RUN() {
  env -u LD_PRELOAD proot $L2S -0 -r "$ROOT" \
    -b /dev -b /proc -b /sys -w /root \
    "$LOADER" --library-path "$LIBPATH" \
    /usr/bin/env -i HOME=/root TERM=xterm-256color LANG=C.UTF-8 \
      PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin "$@"
}

[ -d "$ROOT" ] || { echo "[失败] 找不到 $ROOT"; exit 1; }

cat > "$ROOT/root/wb-keys.js" <<'JS'
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const REL=['CodeBuddyExtension','Data','Public','auth','workbuddy-desktop.info'];
function find(){
  const home=process.env.HOME||'/root',list=[
    path.join(home,'.config',...REL),
    path.join(home,'.local','share',...REL),
    path.join(home,'Library','Application Support',...REL),
  ];
  for(const p of list){try{if(fs.existsSync(p))return p;}catch(e){}}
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
function shape(v,d){
  if(d>3)return typeof v;
  if(Array.isArray(v))return 'array('+v.length+')';
  if(v&&typeof v==='object'){const o={};for(const k of Object.keys(v).slice(0,30))o[k]=shape(v[k],d+1);return o;}
  if(typeof v==='string')return v.length>80?('<str len='+v.length+'>'):v;
  return v;
}
try{
  const f=find();
  if(!f){console.log(JSON.stringify({error:'找不到登录态文件'}));process.exit(2);}
  const c=JSON.parse(fs.readFileSync(f,'utf8'));
  const a=c.auth||c;
  let t=a.accessToken;
  if(t&&typeof t==='object'&&t.envelope)t=dec(t.envelope,key());
  let out={file:path.basename(path.dirname(path.dirname(path.dirname(f))))+'/'+path.basename(f)};
  out.topKeys=Object.keys(c);
  out.authKeys=Object.keys(a);
  out.structure=shape(c,0);
  if(typeof t==='string'){
    out.tokenLen=t.length;
    try{
      const p=JSON.parse(Buffer.from(t.split('.')[1].replace(/-/g,'+').replace(/_/g,'/'),'base64').toString('utf8'));
      out.jwtKeys=Object.keys(p);
      if(p.exp)out.expires=new Date(p.exp*1000).toISOString();
      if(p.uid)out.uid=String(p.uid);
    }catch(e){}
  }
  const cand=Object.keys(a).filter(k=>/refresh|renew|grant|session/i.test(k));
  out.refreshLike=cand;
  for(const k of cand)out['len_'+k]=String(a[k]||'').length;
  console.log(JSON.stringify(out,null,2));
}catch(e){console.log(JSON.stringify({error:String(e&&e.message||e)}));}
JS

BIN=$(RUN bash -c 'command -v workbuddy 2>/dev/null || ls -1 /opt/WorkBuddy/workbuddy 2>/dev/null || find /opt -maxdepth 3 -type f -name workbuddy 2>/dev/null | head -1' | tr -d '\r')
[ -n "${BIN:-}" ] || { echo "[失败] 容器里找不到 workbuddy 客户端"; exit 1; }
echo "[信息] 客户端: $BIN"
OUT=$(RUN /usr/bin/env ELECTRON_RUN_AS_NODE=1 "$BIN" /root/wb-keys.js 2>&1)
printf '%s\n' "$OUT" | tail -60

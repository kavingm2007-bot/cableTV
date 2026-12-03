// Shared API (used by the local server AND by Vercel). No packages needed.
// Admin login: env vars ADMIN_USERNAME / ADMIN_PASSWORD / ADMIN_RECOVERY_CODE (hosting) or env/admin.env (local).
// Customer + staff accounts: Upstash Redis (KV_REST_API_URL + KV_REST_API_TOKEN) on Vercel, or env/*.json locally. Passwords are scrypt-hashed.
// Sessions are signed cookies, so they work on serverless too.
'use strict';
const fs=require('fs'),path=require('path'),crypto=require('crypto');
const ROOT=path.join(__dirname,'..','..'),ENV_DIR=path.join(ROOT,'env');
const ADMIN_FILE=path.join(ENV_DIR,'admin.env'),CUST_FILE=path.join(ENV_DIR,'customers.json'),STAFF_FILE=path.join(ENV_DIR,'staff.json');
const KV_URL=process.env.KV_REST_API_URL||process.env.UPSTASH_REDIS_REST_URL,KV_TOK=process.env.KV_REST_API_TOKEN||process.env.UPSTASH_REDIS_REST_TOKEN;
const ON_VERCEL=!!process.env.VERCEL;
if(!ON_VERCEL){try{fs.mkdirSync(ENV_DIR,{recursive:true})}catch(e){}}

const ENV_ADMIN=!!(process.env.ADMIN_PASSWORD||'').trim();
function readAdmin(){const o={};if(ENV_ADMIN){['ADMIN_USERNAME','ADMIN_PASSWORD','ADMIN_RECOVERY_CODE'].forEach(k=>{if(process.env[k])o[k]=process.env[k].trim().replace(/^(["'])(.*)\1$/,'$2')});if(!o.ADMIN_USERNAME)o.ADMIN_USERNAME='admin';return o}
  if(!fs.existsSync(ADMIN_FILE))return o;
  fs.readFileSync(ADMIN_FILE,'utf8').replace(/^\uFEFF/,'').split(/\r?\n/).forEach(l=>{const m=l.match(/^\s*([A-Z_]+)\s*=\s*(.*)$/);if(m)o[m[1]]=m[2].trim().replace(/^(["'])(.*)\1$/,'$2')});return o}
function writeAdminPw(pw){let t=fs.readFileSync(ADMIN_FILE,'utf8');t=/^ADMIN_PASSWORD=/m.test(t)?t.replace(/^ADMIN_PASSWORD=.*$/m,'ADMIN_PASSWORD='+pw):t+'\nADMIN_PASSWORD='+pw+'\n';fs.writeFileSync(ADMIN_FILE,t,{mode:0o600})}

async function kv(cmd){const r=await fetch(KV_URL,{method:'POST',headers:{Authorization:'Bearer '+KV_TOK,'Content-Type':'application/json'},body:JSON.stringify(cmd)});const j=await r.json();if(j.error)throw new Error(j.error);return j.result}
async function load(name,file){if(KV_URL){const v=await kv(['GET','cabletv:'+name]);return v?JSON.parse(v):{users:{}}}
  if(ON_VERCEL)return {users:{}};try{return JSON.parse(fs.readFileSync(file,'utf8'))}catch(e){return {users:{}}}}
async function save(name,file,d){if(KV_URL){await kv(['SET','cabletv:'+name,JSON.stringify(d)]);return}
  if(ON_VERCEL)throw new Error('NO_DB');fs.writeFileSync(file,JSON.stringify(d,null,1),{mode:0o600})}
async function getAdminOv(){if(!KV_URL)return null;const v=await kv(['GET','cabletv:admin']);return v?JSON.parse(v):null}
const loadC=()=>load('customers',CUST_FILE),saveC=d=>save('customers',CUST_FILE,d),loadS=()=>load('staff',STAFF_FILE),saveS=d=>save('staff',STAFF_FILE,d);

const same=(a,b)=>{const x=crypto.createHash('sha256').update(String(a)).digest(),y=crypto.createHash('sha256').update(String(b)).digest();return crypto.timingSafeEqual(x,y)};
const hashPw=(pw,salt)=>crypto.scryptSync(pw,salt,64).toString('hex');
function mkPw(pw){const salt=crypto.randomBytes(16).toString('hex');return {salt,hash:hashPw(pw,salt)}}
function chkPw(u,pw){return same(hashPw(pw,u.salt),u.hash)}

// signed-cookie sessions (no server memory needed)
let RND=null;
function secret(){if(process.env.SESSION_SECRET)return process.env.SESSION_SECRET;const p=readAdmin().ADMIN_PASSWORD;if(p)return crypto.createHash('sha256').update('cabletv|'+p).digest('hex');return RND||(RND=crypto.randomBytes(32).toString('hex'))}
const mac=b=>crypto.createHmac('sha256',secret()).update(b).digest('base64url');
function sign(o){const b=Buffer.from(JSON.stringify(o)).toString('base64url');return b+'.'+mac(b)}
function verify(t){const i=String(t||'').indexOf('.');if(i<1)return null;const b=t.slice(0,i),m=t.slice(i+1),e=mac(b);if(m.length!==e.length||!crypto.timingSafeEqual(Buffer.from(m),Buffer.from(e)))return null;
  try{const o=JSON.parse(Buffer.from(b,'base64url').toString());return o.exp>Date.now()?o:null}catch(x){return null}}
const FAILS=new Map();
const ip=req=>String(req.headers['x-forwarded-for']||req.socket.remoteAddress||'').split(',')[0];
function tooMany(k){const f=FAILS.get(k);return f&&f.n>=5&&Date.now()-f.t<10*60e3}
function fail(k){const f=FAILS.get(k);FAILS.set(k,{n:(f&&Date.now()-f.t<10*60e3?f.n:0)+1,t:Date.now()})}
function sess(req){const m=(req.headers.cookie||'').match(/(?:^|;\s*)sid=([A-Za-z0-9_\-.]+)/);return m?verify(m[1]):null}
function login(res,role,username,req){const t=sign({role,username,exp:Date.now()+8*3600e3});
  res.setHeader('Set-Cookie','sid='+t+'; HttpOnly; SameSite=Strict; Path=/; Max-age=28800'+(req&&req.headers['x-forwarded-proto']==='https'?'; Secure':''))}
function json(res,code,o){res.writeHead(code,{'Content-Type':'application/json','Cache-Control':'no-store'});res.end(JSON.stringify(o))}
async function body(req){const b=req.body;
  if(b!==undefined&&b!==null){if(Buffer.isBuffer(b)){try{return JSON.parse(b.toString())}catch(e){return {}}}if(typeof b==='string'){try{return JSON.parse(b)}catch(e){return {}}}return b}
  return new Promise(r=>{let d='';req.on('data',c=>{d+=c;if(d.length>20000)req.destroy()});req.on('end',()=>{try{r(JSON.parse(d||'{}'))}catch(e){r({})}})})}
const S=(v,n)=>String(v==null?'':v).trim().slice(0,n||200);

const API={
 async login(req,res){const b=await body(req),u=S(b.username,40).toLowerCase(),p=S(b.password,100),role=b.role==='Admin'?'Admin':b.role==='Staff'?'Staff':'Customer';
  const k=ip(req)+'|'+u;if(tooMany(k))return json(res,429,{error:'Too many attempts. Try again in 10 minutes.'});
  if(role==='Admin'){const a=readAdmin(),ov=await getAdminOv();
    if(a.ADMIN_USERNAME&&same(u,a.ADMIN_USERNAME.toLowerCase())&&(ov?chkPw(ov,p):same(p,a.ADMIN_PASSWORD||''))){login(res,'admin',u,req);return json(res,200,{ok:true,role:'admin'})}}
  else if(role==='Staff'){const c=(await loadS()).users[u];if(c&&chkPw(c,p)){login(res,'staff',u,req);return json(res,200,{ok:true,role:'staff'})}}
  else{const c=(await loadC()).users[u];if(c&&chkPw(c,p)){login(res,'customer',u,req);return json(res,200,{ok:true,role:'customer'})}}
  fail(k);json(res,401,{error:'Wrong username or password.'})},
 async register(req,res){const b=await body(req),u=S(b.username,30).toLowerCase(),p=S(b.password,100);
  if(!/^[a-z0-9_.]{4,30}$/.test(u))return json(res,400,{error:'Username: 4-30 letters, numbers, . or _'});
  if(p.length<8)return json(res,400,{error:'Password must be at least 8 characters.'});
  if(!/^[6-9]\d{9}$/.test(S(b.mobile))||!/^\S+@\S+\.\S+$/.test(S(b.email))||!S(b.name))return json(res,400,{error:'Name, valid mobile and email are required.'});
  const d=await loadC();if(d.users[u]||(await loadS()).users[u]||u===(readAdmin().ADMIN_USERNAME||'').toLowerCase())return json(res,409,{error:'That username is taken.'});
  d.users[u]=Object.assign(mkPw(p),{name:S(b.name),mobile:S(b.mobile),email:S(b.email).toLowerCase(),ad:S(b.ad,300),ar:S(b.ar,80),created:new Date().toISOString()});
  await saveC(d);json(res,200,{ok:true})},
 async forgot(req,res){const b=await body(req),role=b.role==='Admin'?'Admin':'Customer',u=S(b.username,40).toLowerCase(),np=S(b.newPassword,100);
  const k='f|'+ip(req)+'|'+u;if(tooMany(k))return json(res,429,{error:'Too many attempts. Try again in 10 minutes.'});
  if(np.length<8)return json(res,400,{error:'New password must be at least 8 characters.'});
  if(role==='Admin'){const a=readAdmin();
    if(ENV_ADMIN&&a.ADMIN_USERNAME&&same(u,a.ADMIN_USERNAME.toLowerCase())&&a.ADMIN_RECOVERY_CODE&&same(S(b.proof).toUpperCase(),a.ADMIN_RECOVERY_CODE.toUpperCase())){
      if(!KV_URL)return json(res,503,{error:'Database not connected. Add Upstash Redis in Vercel Storage so the new password can be saved.'});
      await kv(['SET','cabletv:admin',JSON.stringify(mkPw(np))]);return json(res,200,{ok:true})}
    if(a.ADMIN_USERNAME&&same(u,a.ADMIN_USERNAME.toLowerCase())&&a.ADMIN_RECOVERY_CODE&&same(S(b.proof).toUpperCase(),a.ADMIN_RECOVERY_CODE.toUpperCase())){writeAdminPw(np);return json(res,200,{ok:true})}}
  else{const d=await loadC(),c=d.users[u];
    if(c&&S(b.proof)===c.mobile&&S(b.email).toLowerCase()===c.email){Object.assign(c,mkPw(np));await saveC(d);return json(res,200,{ok:true})}}
  fail(k);json(res,400,{error:'Details do not match.'})},
 async 'staff/create'(req,res){const s=sess(req);if(!s||s.role!=='admin')return json(res,403,{error:'Only the admin can create staff accounts.'});
  const b=await body(req),u=S(b.username,30).toLowerCase(),p=S(b.password,100);
  if(!/^[a-z0-9_.]{4,30}$/.test(u))return json(res,400,{error:'Username: 4-30 letters, numbers, . or _'});
  if(p.length<8)return json(res,400,{error:'Password must be at least 8 characters.'});
  if(!S(b.name)||!/^[6-9]\d{9}$/.test(S(b.mobile))||!S(b.area))return json(res,400,{error:'Staff name, valid mobile and area are required.'});
  const d=await loadS();if(d.users[u]||(await loadC()).users[u]||u===(readAdmin().ADMIN_USERNAME||'').toLowerCase())return json(res,409,{error:'That username is taken.'});
  const n=Object.keys(d.users).length+1;d.users[u]=Object.assign(mkPw(p),{id:'Staff '+n,name:S(b.name),mobile:S(b.mobile),area:S(b.area,80),cash:!!b.cash,created:new Date().toISOString()});
  await saveS(d);json(res,200,{ok:true,id:'Staff '+n})},
 async staff(req,res){const s=sess(req);if(!s||s.role!=='admin')return json(res,403,{error:'Admin only'});
  json(res,200,{staff:Object.entries((await loadS()).users).map(([u,c])=>({username:u,id:c.id,name:c.name,mobile:c.mobile,area:c.area,cash:c.cash}))})},
 health(req,res){const a=readAdmin();json(res,200,{adminConfigured:!!a.ADMIN_PASSWORD,adminUsernameLength:(a.ADMIN_USERNAME||'').length,adminPasswordLength:(a.ADMIN_PASSWORD||'').length,database:!!KV_URL||!ON_VERCEL,onVercel:ON_VERCEL})},
 async subscribers(req,res){const s=sess(req);if(!s||(s.role!=='admin'&&s.role!=='staff'))return json(res,403,{error:'Not allowed'});
  let d=await load('subs',SUBS_FILE);if(!d.list){d={list:genSubs()};try{await save('subs',SUBS_FILE,d)}catch(e){if(String(e.message)!=='NO_DB')throw e}}
  json(res,200,{subs:d.list})},
 async me(req,res){const s=sess(req);if(!s)return json(res,401,{error:'Not signed in'});
  const o={role:s.role,username:s.username};
  if(s.role==='customer'){const c=(await loadC()).users[s.username]||{};o.profile={name:c.name,mobile:c.mobile,email:c.email,ad:c.ad,ar:c.ar}}
  if(s.role==='staff'){const c=(await loadS()).users[s.username]||{};o.profile={id:c.id,name:c.name,mobile:c.mobile,area:c.area}}
  json(res,200,o)},
 logout(req,res){res.setHeader('Set-Cookie','sid=; HttpOnly; Path=/; Max-age=0');json(res,200,{ok:true})}
};

const SUBS_FILE=path.join(ENV_DIR,'subscribers.json');
function genSubs(){const AR=['Anna Nagar','Velachery','Adyar','K.K. Nagar','T. Nagar'],SF={'Anna Nagar':'Suresh K','Velachery':'Mani R','Adyar':'Priya D','K.K. Nagar':'Mani R','T. Nagar':'Mani R'};
  const F=['Aarav','Bhuvan','Chitra','Deepa','Elango','Farah','Gopal','Hari','Indira','Jothi','Kavin','Latha','Mohan','Nila','Omkar','Prakash','Revathi','Sathya','Tamil','Uma','Vimal','Yazhini','Anand','Bala','Charan','Divya','Eswar','Gowri','Harish','Ishwar','Janani','Karthik','Lakshmi','Manoj','Naveen','Oviya','Pavan','Ramesh','Saranya','Thilak','Umesh','Vignesh','Yuvan','Abinaya','Dinesh','Geetha','Hema','Iniya','Kiran','Meena'];
  const L=['K','R','S','M','V','T','P','G','N','D','B','L','C','J','A','H','E','Y','F','W'],P={C:200,W:499,B:700},ST=['Main Rd','Lake View','Temple St','Beach Rd'],out=[];
  for(let i=0;i<1000;i++){const ar=AR[i%5],t=['C','W','B'][(Math.floor(i/5)+i%5)%3],p=P[t],un=i%4===0,two=un&&i%8===0,sh=i%5;
    const um=un?(two?['2026-11','2026-12']:['2026-12']):[],mob=String(9000000000+(i+1)*97531).slice(0,10);
    out.push({id:'CUST-'+(5001+i),n:F[i%50]+' '+L[Math.floor(i/50)%20],m:mob.slice(0,5)+' '+mob.slice(5),e:(F[i%50]+(i+1)).toLowerCase()+'@gmail.com',ad:(10+i%90)+', '+ST[i%4]+', '+ar+', Chennai',ar,t,sf:SF[ar],
      um,pd:!un,o:p*um.length,lp:un?'₹'+p+' · '+(two?'4 Oct':'4 Nov'):'₹'+p+' · '+(1+i%3)+' Dec',cb:t==='W'?'':'CBL-'+(4000+i),
      p:un?[['2026-11-04',p]]:[['2026-12-0'+(1+sh%3),p],['2026-11-0'+(2+sh%3),p]]})}
  return out}
async function handler(req,res){
  try{const u=new URL(req.url,'http://x');let r=u.searchParams.get('r');
    if(r==null)r=u.pathname.replace(/^\/api\/?/,'');
    r=r.replace(/^\/+|\/+$/g,'');
    const f=API[r];if(!f||(req.method!=='POST'&&r!=='me'&&r!=='staff'&&r!=='health'&&r!=='subscribers'))return json(res,404,{error:'Not found'});
    await f(req,res)}
  catch(e){if(String(e.message)==='NO_DB')return json(res,503,{error:'Database not connected. In Vercel open Storage, add Upstash Redis, then redeploy.'});
    console.error(e);json(res,500,{error:'Server error. Try again.'})}}
module.exports={handler};

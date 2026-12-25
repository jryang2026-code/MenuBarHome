// Creates an owner on a throwaway Home Assistant and prints a long-lived token.
const B=process.argv[2]||'http://127.0.0.1:8123';
for(let i=0;i<180;i++){try{const r=await fetch(B+'/api/onboarding');if(r.ok)break}catch{}await new Promise(r=>setTimeout(r,1000))}
const j=async(p,b,h={})=>{const r=await fetch(B+p,{method:'POST',headers:{'content-type':'application/json',...h},body:JSON.stringify(b)});if(!r.ok)throw new Error(p+' '+r.status+' '+await r.text());return r.json()};
const {auth_code}=await j('/api/onboarding/users',{client_id:B+'/',name:'smoke',username:'smoke',password:'smoke-pass',language:'en'});
const r=await fetch(B+'/auth/token',{method:'POST',body:new URLSearchParams({grant_type:'authorization_code',code:auth_code,client_id:B+'/'})});const tok=(await r.json()).access_token;
const ws=new WebSocket(B.replace('http','ws')+'/api/websocket');let id=0;const pend=new Map();
await new Promise((ok,no)=>{ws.onmessage=m=>{const d=JSON.parse(m.data);if(d.type==='auth_required')ws.send(JSON.stringify({type:'auth',access_token:tok}));else if(d.type==='auth_ok')ok();else if(d.type==='auth_invalid')no(new Error('auth'));else pend.get(d.id)?.(d)}});
const call=o=>new Promise(r=>{pend.set(++id,r);ws.send(JSON.stringify({id,...o}))});
const t=await call({type:'auth/long_lived_access_token',client_name:'smoke',lifespan:1});
console.log(t.result);ws.close();

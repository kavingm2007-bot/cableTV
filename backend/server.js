// Local server: serves the two pages and the API (same API code Vercel uses). Run: node backend/server.js
'use strict';
const http=require('http'),fs=require('fs'),path=require('path');
const {handler}=require('../api/_lib/app.js');
const ROOT=path.join(__dirname,'..'),PORT=+process.env.PORT||3000;
const PAGES={'/':'cabletv-welcome.html','/cabletv-welcome.html':'cabletv-welcome.html','/cabletv-preview.html':'cabletv-preview.html'};
http.createServer((req,res)=>{const p=req.url.split('?')[0];
  if(p.startsWith('/api/'))return handler(req,res);
  const f=PAGES[p];if(!f){res.writeHead(404);return res.end('Not found')}
  res.writeHead(200,{'Content-Type':'text/html; charset=utf-8','Cache-Control':'no-store'});res.end(fs.readFileSync(path.join(ROOT,f)))
}).on('error',e=>{console.log(e.code==='EADDRINUSE'?'Port '+PORT+' is already in use. Close the other server, or run with another port: PORT=3001 node backend/server.js':e.message);process.exit(1)})
.listen(PORT,()=>{const url='http://localhost:'+PORT;console.log('Server running. Open '+url+' in your browser (do not open the .html files directly).');
  try{const cp=require('child_process'),c=process.platform==='win32'?'start "" "'+url+'"':process.platform==='darwin'?'open "'+url+'"':'xdg-open "'+url+'"';cp.exec(c,()=>{})}catch(e){}});

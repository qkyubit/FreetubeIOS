// Desktop test harness for the player bundle: `npm run build && npm run dev`, then open
// http://127.0.0.1:8099/?v=<videoId>. In the app the page origin is https://www.youtube.com, so InnerTube
// and BotGuard requests are same-origin and googlevideo allows its CORS preflight; here a local relay stands in.
import http from 'node:http';
import { readFile } from 'node:fs/promises';

const ALLOWED = /^https:\/\/(www\.youtube\.com|jnn-pa\.googleapis\.com|[a-z0-9-]+\.googlevideo\.com)\//;
const page = async () => (await readFile(new URL('../App/Player/player.html', import.meta.url), 'utf8'))
  .replace('</body>', `<script>window.ftProxy='/proxy?u=';window.ftDebug=true;window.webkit={messageHandlers:{ft:{postMessage:(m)=>{(window.ftMessages??=[]).push(m);if(m.type!=='time')console.debug('[native]',JSON.stringify(m).slice(0,300))}}}};</script>
<script src="/player.js"></script>
<script>const v=new URLSearchParams(location.search).get('v');if(v)ftLoad({videoId:v,start:0,segments:[],invidious:new URLSearchParams(location.search).get('inv')??'https://yt.chocolatemoo53.com'});</script></body>`);

http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://127.0.0.1');
  try {
    if (url.pathname === '/') {
      res.writeHead(200, { 'content-type': 'text/html' }).end(await page());
    } else if (url.pathname === '/player.js') {
      // CORS so a https://www.youtube.com tab can pull the bundle in (same origin as the app, no relay).
      res.writeHead(200, { 'content-type': 'text/javascript', 'access-control-allow-origin': 'https://www.youtube.com' }).end(await readFile(new URL('../App/Player/player.js', import.meta.url)));
    } else if (url.pathname === '/proxy') {
      const target = url.searchParams.get('u');
      if (!target || !ALLOWED.test(target)) return res.writeHead(403).end('not allowed');
      const chunks = [];
      for await (const c of req) chunks.push(c);
      const headers = {};
      for (const [k, v] of Object.entries(req.headers)) {
        if (!['host', 'origin', 'referer', 'cookie', 'connection', 'accept-encoding', 'content-length'].includes(k)) headers[k] = v;
      }
      headers.origin = 'https://www.youtube.com';
      headers.referer = 'https://www.youtube.com/';
      const r = await fetch(target, { method: req.method, headers, body: chunks.length ? Buffer.concat(chunks) : undefined });
      const out = {};
      r.headers.forEach((v, k) => { if (!['content-encoding', 'content-length', 'set-cookie', 'transfer-encoding'].includes(k)) out[k] = v; });
      res.writeHead(r.status, out).end(Buffer.from(await r.arrayBuffer()));
    } else {
      res.writeHead(404).end();
    }
  } catch (e) {
    res.writeHead(502).end(String(e));
  }
}).listen(8099, '127.0.0.1', () => console.log('player harness on http://127.0.0.1:8099/?v=vcxyaS9mg1w'));

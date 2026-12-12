import { fetchFunction } from './helpers.js';
import { buildURL, getHeaders, parseLooseJSON } from 'bgutils-js/utils';
import { BotGuardClient } from 'bgutils-js/botguard';
import type { WebPoSignalOutput } from 'bgutils-js/shared-types';
import { WebPoMinter, createColdStartToken } from 'bgutils-js/webpo';

const REQUEST_KEY = 'O43z0dpjhgX20SCx4KAo';

// Every mint runs a fresh challenge from a fresh youtube.com page, with that page's ytcfg installed as
// `window.yt.config_`, as Materialious does. BotGuard reads `yt.config_` while it runs. Without it (or with another
// page's), the token mints without error and the player request accepts it, but SABR leaves it "attestation
// pending" (stream protection status 2) and stops sending media about a minute in. A challenge is also meant to
// run only once, so none is reused.
class BotguardService {
  /** Facts about the last mint, for the playback log. No token values. */
  lastMint = '';

  mintColdStartToken(contentBinding: string) {
    return createColdStartToken(contentBinding);
  }

  async mint(contentBinding: string): Promise<string> {
    const t0 = performance.now();
    // ?app=desktop: the iPhone user agent would otherwise be redirected to m.youtube.com (another origin).
    const page = await (await fetchFunction('https://www.youtube.com/?app=desktop')).text();
    const ytcfg = page.match(/ytcfg\.set\(({.+?})\);/s)?.[1];
    const atN = page.match(/window\.ytAtN\(\s*({[\s\S]*?})\s*\)/)?.[1];
    if (!ytcfg || !atN) throw new Error(`youtube.com page without ${ytcfg ? 'ytAtN challenge' : 'ytcfg'}`);
    const bg = parseLooseJSON(atN).R?.bgChallenge;
    const interpreterUrl: string | undefined = bg?.interpreterUrl?.privateDoNotAccessOrElseTrustedResourceUrlWrappedValue;
    if (!bg?.program || !interpreterUrl) throw new Error('no BotGuard challenge in the youtube.com page');
    (window as any).yt = { config_: JSON.parse(ytcfg) };

    // Google's BotGuard interpreter, loaded the way youtube.com loads it. Its URL carries its hash, so one load
    // serves every challenge that names it.
    if (!document.getElementById(bg.interpreterHash)) {
      await new Promise<void>((resolve, reject) => {
        const script = document.createElement('script');
        script.id = bg.interpreterHash;
        script.src = new URL(interpreterUrl, 'https://www.youtube.com').href;
        script.onload = () => resolve();
        script.onerror = () => reject(new Error(`BotGuard interpreter failed to load: ${script.src}`));
        document.head.appendChild(script);
      });
    }

    const client = await BotGuardClient.create({ globalObject: globalThis, globalName: bg.globalName, program: bg.program });
    try {
      const webPoSignalOutput: WebPoSignalOutput = [];
      const snapshot = await client.snapshot({ webPoSignalOutput });
      const res = await fetchFunction(buildURL('GenerateIT', true), { method: 'POST', headers: getHeaders(), body: JSON.stringify([REQUEST_KEY, snapshot]) });
      const [integrityToken, estimatedTtlSecs, mintRefreshThreshold, websafeFallbackToken] = await res.json() as [string?, number?, number?, string?];
      this.lastMint = `${integrityToken ? `integrity token, TTL ${estimatedTtlSecs}s` : websafeFallbackToken ? 'fallback token only' : `GenerateIT HTTP ${res.status}, no token`}, ${Math.round(performance.now() - t0)}ms`;
      // GenerateIT withholds the integrity token from some clients/IPs (the PC) but returns a fallback token,
      // which YouTube accepts as the PO token itself.
      if (!integrityToken) {
        if (websafeFallbackToken) return websafeFallbackToken;
        throw new Error(`GenerateIT returned no token (HTTP ${res.status})`);
      }
      const minter = await WebPoMinter.create({ integrityToken, estimatedTtlSecs, mintRefreshThreshold, websafeFallbackToken }, webPoSignalOutput);
      return await minter.mintAsWebsafeString(contentBinding);
    } finally {
      client.shutdown();
    }
  }
}

export const botguardService = new BotguardService();

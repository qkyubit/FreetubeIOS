import { fetchFunction } from './helpers.js';
import { buildURL, GOOG_API_KEY } from 'bgutils-js/utils';
import { BotGuardClient } from 'bgutils-js/botguard';
import type { WebPoSignalOutput } from 'bgutils-js/shared-types';
import { WebPoMinter, createColdStartToken } from 'bgutils-js/webpo';
import type { Innertube } from 'youtubei.js/web';

type Challenge = { interpreterHash: string; interpreterUrl: string; program: string; globalName: string };

export class BotguardService {
  private readonly waaRequestKey = 'O43z0dpjhgX20SCx4KAo';

  public botguardClient?: BotGuardClient;
  public initializationPromise?: Promise<BotGuardClient | undefined> | null = null;
  public integrityTokenBasedMinter?: WebPoMinter;
  public bgChallenge?: Challenge;
  private innertube?: Innertube;

  async init(innertube: Innertube) {
    this.innertube = innertube;
    if (this.initializationPromise) {
      return await this.initializationPromise;
    }

    return this.setup();
  }

  private async setup() {
    if (this.initializationPromise)
      return await this.initializationPromise;

    this.initializationPromise = this._initBotguard();

    try {
      this.botguardClient = await this.initializationPromise;
      return this.botguardClient;
    } finally {
      this.initializationPromise = null;
    }
  }

  private async _initBotguard() {
    // Challenge from InnerTube's att/get, as YouTube's own page does. Tokens minted from the waa/Create challenge
    // were accepted for the player request but SABR then withheld media ("attestation pending") or stopped
    // after ~60 s (googlevideo issue #45).
    const att = await this.innertube!.getAttestationChallenge('ENGAGEMENT_TYPE_UNBOUND');
    const bg = att.bg_challenge;
    const interpreterUrl = bg?.interpreter_url?.private_do_not_access_or_else_trusted_resource_url_wrapped_value;
    if (!bg || !interpreterUrl) {
      console.error('[BotguardService]', 'No BotGuard challenge in att/get response');
      return;
    }
    this.bgChallenge = { interpreterHash: bg.interpreter_hash, interpreterUrl, program: bg.program, globalName: bg.global_name };

    // Google's BotGuard interpreter, loaded the way youtube.com loads it.
    if (!document.getElementById(this.bgChallenge.interpreterHash)) {
      await new Promise<void>((resolve, reject) => {
        const script = document.createElement('script');
        script.id = this.bgChallenge!.interpreterHash;
        script.src = interpreterUrl.startsWith('//') ? `https:${interpreterUrl}` : interpreterUrl;
        script.onload = () => resolve();
        script.onerror = () => reject(new Error(`BotGuard interpreter failed to load: ${script.src}`));
        document.head.appendChild(script);
      });
    }

    this.botguardClient = await BotGuardClient.create({
      globalObject: globalThis,
      globalName: this.bgChallenge.globalName,
      program: this.bgChallenge.program
    });

    if (this.bgChallenge) {
      const webPoSignalOutput: WebPoSignalOutput = [];
      const botguardResponse = await this.botguardClient.snapshot({ webPoSignalOutput });

      const integrityTokenResponse = await fetchFunction(buildURL('GenerateIT', true), {
        method: 'POST',
        headers: {
          'content-type': 'application/json+protobuf',
          'x-goog-api-key': GOOG_API_KEY,
          'x-user-agent': 'grpc-web-javascript/0.1'
        },
        body: JSON.stringify([ this.waaRequestKey, botguardResponse ])
      });

      const integrityTokenResponseData = await integrityTokenResponse.json();
      if (!Array.isArray(integrityTokenResponseData) || !integrityTokenResponseData[0])
        console.error('[BotguardService]', 'GenerateIT', integrityTokenResponse.status, JSON.stringify(integrityTokenResponseData).slice(0, 300));
      const [integrityToken, estimatedTtlSecs, mintRefreshThreshold, websafeFallbackToken] = integrityTokenResponseData as [string?, number?, number?, string?];

      if (!integrityToken && !websafeFallbackToken) {
        console.error('[BotguardService]', 'Could not get integrity token. Interpreter Hash:', this.bgChallenge.interpreterHash);
        return;
      }
      if (integrityToken) {
        this.integrityTokenBasedMinter = await WebPoMinter.create({ integrityToken, estimatedTtlSecs, mintRefreshThreshold }, webPoSignalOutput);
      } else {
        // GenerateIT withholds the integrity token from some clients/IPs but still returns a websafe fallback
        // token; YouTube accepts that directly as the PO token (verified with SABR from Node).
        console.warn('[BotguardService]', 'No integrity token; using the websafe fallback token as PO token');
        this.integrityTokenBasedMinter = { mintAsWebsafeString: async () => websafeFallbackToken! } as unknown as WebPoMinter;
      }
    }

    return this.botguardClient;
  }

  public mintColdStartToken(contentBinding: string) {
    return createColdStartToken(contentBinding);
  }

  public isInitialized() {
    return !!this.botguardClient && !!this.integrityTokenBasedMinter;
  }

  public dispose() {
    if (this.botguardClient && this.bgChallenge) {
      this.botguardClient.shutdown();
      this.botguardClient = undefined;
      this.integrityTokenBasedMinter = undefined;

      const script = document.getElementById(this.bgChallenge.interpreterHash!);
      if (script) {
        script.remove();
      }
    }
  }

  public async reinit() {
    if (this.initializationPromise)
      return this.initializationPromise;
    this.dispose();
    return this.setup();
  }
}

export const botguardService = new BotguardService();
// FreeTube-style player for the iOS app: YouTube.js + BotGuard PO tokens + SABR (googlevideo) + Shaka Player.
// Based on googlevideo/examples/sabr-shaka-example (MIT). Runs in a WKWebView whose page origin is
// https://www.youtube.com; the native side drives it through window.ft* and listens on messageHandlers.ft.
import shaka from 'shaka-player/dist/shaka-player.ui.js';
import type { Types } from 'youtubei.js/web';
import { Constants, Innertube, Platform, UniversalCache, Utils, YT } from 'youtubei.js/web';
import { SabrStreamingAdapter } from 'googlevideo/sabr-streaming-adapter';
import { buildSabrFormat, createFormatKey } from 'googlevideo/utils';
import { ShakaPlayerAdapter } from './ShakaPlayerAdapter.js';
import { fetchFunction } from './helpers.js';
import { botguardService } from './BotguardService.js';
import controlsCSS from 'shaka-player/dist/controls.css';

// The stock adapter only re-requests after a redirect, context update or reload. When the server answers with no
// media and just a backoff (stream protection status 2, "attestation pending"), YouTube's player waits and asks
// again; do the same, via the adapter's follow-up path so each retry gets a new request number and playback cookie.
const MAX_BACKOFF_RETRIES = 2;
class FtSabrStreamingAdapter extends SabrStreamingAdapter {
  private emptyCounts = new Map<string, number>();
  /** Set when the server keeps withholding media; playback then falls back to Invidious. */
  stuck = false;
  /** Mints a fresh streaming PO token; tried once per video before giving up on YouTube. */
  remint?: () => Promise<void>;
  private reminting?: Promise<void>; // shared by the audio and video streams
  private remintedKeys = new Set<string>();
  private remintWorked = false;
  private lastStatus?: number;

  async handleResponse(response: any): Promise<any> {
    const self = this as any;
    const meta = self.requestMetadataManager.getRequestMetadata(response.url);
    const out = await super.handleResponse(response);
    const si = meta?.streamInfo;
    const key = meta?.format ? createFormatKey(meta.format) || '' : '';
    const status = si?.streamProtectionStatus?.status;
    if (status && status !== this.lastStatus) {
      this.lastStatus = status;
      console.info(`[ft] SABR stream protection status ${status} (${({ 1: 'token accepted', 2: 'attestation pending', 3: 'rejected' } as any)[status] ?? '?'})`);
    }
    if ((window as any).ftDebug && !response.data?.byteLength) console.info('[sabr] empty', meta ? JSON.stringify({ itag: meta.format?.itag, init: meta.isInit, si: meta.streamInfo, err: meta.error }).slice(0, 700) : 'no metadata for ' + String(response.url).slice(0, 80));
    if (response.data?.byteLength) {
      this.emptyCounts.delete(key);
      if (this.reminting && !this.remintWorked) { this.remintWorked = true; console.info('[ft] SABR media flowing again after the re-mint'); }
      return out;
    }
    if (!meta?.isSABR || !si?.nextRequestPolicy || si.redirect || si.reloadPlaybackContext || si.sabrContextUpdate) return out;
    const n = (this.emptyCounts.get(key) ?? 0) + 1;
    this.emptyCounts.set(key, n);
    if (n > MAX_BACKOFF_RETRIES && this.remint && !this.remintedKeys.has(key)) {
      this.remintedKeys.add(key);
      this.emptyCounts.delete(key);
      if (!this.reminting) console.warn(`[ft] SABR still withholding media (protection status ${si.streamProtectionStatus?.status ?? '?'}) ; minting a fresh PO token`);
      await (this.reminting ??= this.remint().catch((e) => console.error('[ft] PO token re-mint failed', e)));
      return self.makeFollowupRequest(response, `sabr://${meta.format?.width ? 'video' : 'audio'}?key=${key}`, true, meta.byteRange);
    }
    if (n > MAX_BACKOFF_RETRIES) {
      this.emptyCounts.delete(key);
      this.stuck = true;
      throw new Error(`SABR: no media after ${MAX_BACKOFF_RETRIES} retries (stream protection status ${si.streamProtectionStatus?.status ?? '?'})`);
    }
    const backoff = Number(si.nextRequestPolicy.backoffTimeMs ?? 0);
    console.info(`[ft] SABR no media (protection status ${si.streamProtectionStatus?.status ?? '-'}), retry ${n} after ${backoff}ms`);
    // super.handleResponse already set the adapter's backoff delay, which makeFollowupRequest waits for.
    if (!self.activeDelayPromise) await new Promise((r) => setTimeout(r, 500));
    return self.makeFollowupRequest(response, `sabr://${meta.format?.width ? 'video' : 'audio'}?key=${key}`, true, meta.byteRange);
  }
}

type Segment = { start: number; end: number; category: string };
type LoadArgs = { videoId: string; start?: number; segments?: Segment[]; invidious?: string };

// MARK: native bridge

function post(type: string, data: Record<string, unknown> = {}) {
  (window as any).webkit?.messageHandlers?.ft?.postMessage({ type, ...data });
}

function describe(e: unknown): string {
  if (e instanceof shaka.util.Error) {
    // SABR adapter errors carry [message, requestMetadata]; the format blob is long, the server's reason is what matters.
    const [msg, meta] = (e.data ?? []) as [unknown, any];
    if (meta?.info || meta?.streamInfo || meta?.error) {
      const m = meta.info ?? meta;
      const brief = { itag: m.format?.itag, init: m.isInit, streamInfo: m.streamInfo, error: m.error };
      return `shaka ${e.severity}/${e.category}/${e.code} ${msg} ${JSON.stringify(brief).slice(0, 600)}`;
    }
    return `shaka ${e.severity}/${e.category}/${e.code} ${JSON.stringify(e.data).slice(0, 600)}`;
  }
  if (e instanceof Error) return `${e.name}: ${e.message}`;
  try { return JSON.stringify(e).slice(0, 400); } catch { return String(e); }
}

// Every console line goes to the app's playback log.
for (const level of ['log', 'info', 'warn', 'error'] as const) {
  const orig = console[level].bind(console);
  console[level] = (...args: unknown[]) => {
    orig(...args);
    post('log', { level, msg: args.map((a) => (typeof a === 'string' ? a : describe(a))).join(' ') });
  };
}
window.addEventListener('error', (e) => post('log', { level: 'error', msg: `uncaught: ${e.message} @ ${e.filename}:${e.lineno}` }));
window.addEventListener('unhandledrejection', (e) => post('log', { level: 'error', msg: `unhandled rejection: ${describe(e.reason)}` }));

// MARK: state

const video = document.getElementById('video') as HTMLVideoElement;
const container = document.getElementById('container') as HTMLDivElement;
let player: shaka.Player;
let sabr: FtSabrStreamingAdapter | undefined;
let innertube: Innertube;
let ready: Promise<void>;
let segments: Segment[] = [];
let contentBinding: string | undefined;
let poToken: string | undefined;
// YouTube withholds SABR media from some IPs ("attestation pending" forever, whatever PO token is sent). Then
// play through the Invidious instance's local=true proxy, so googlevideo never sees this device.
let source: 'youtube' | 'invidious' = 'youtube';
// Invidious video info, fetched alongside the YouTube attempt so a fallback does not wait on a slow instance.
let invidiousInfo: Promise<any> | undefined;
function fetchInvidious(videoId: string, instance: string): Promise<any> {
  const base = instance.replace(/\/+$/, '');
  const p = fetch(`${base}/api/v1/videos/${encodeURIComponent(videoId)}?local=true`, { credentials: 'omit' }).then(async (r) => {
    const d = await r.json().catch(() => ({}));
    if (!r.ok || d.error) throw new Error(`Invidious ${base}: ${d.error ?? `HTTP ${r.status}`}`);
    return d;
  });
  p.catch(() => {}); // only matters if the fallback runs
  return p;
}
let current: LoadArgs | undefined;
let bufferingSince = 0; // performance.now() when Shaka started buffering, 0 when not
let stallStep = 0; // watchdog progress for the current stall
let stallReloads = 0; // watchdog reloads for the current video; reset when it plays again
let coldStartToken: string | undefined;
let minting = false;

// YouTube.js extracts the n/sig decipher functions from YouTube's own player script and needs them run.
// Same as upstream and FreeTube; the code comes from www.youtube.com, no user input is interpolated.
Platform.shim.eval = async (data: Types.BuildScriptResult) => new Function(data.output)();

async function init() {
  const style = document.createElement('style');
  style.textContent = controlsCSS;
  document.head.append(style);

  shaka.polyfill.installAll();
  if (!shaka.Player.isBrowserSupported()) throw new Error('Shaka Player is not supported in this web view');

  // Session (visitor ID, client version, device fields) from YouTube itself, as its own page and the upstream
  // example get it; cookies stay blocked, so it is new each launch. A made-up local session claimed Windows/Chrome
  // with a months-old client version while BotGuard saw an iPhone. If YouTube cannot be reached, YouTube.js still
  // falls back to a local session.
  innertube = await Innertube.create({ cache: new UniversalCache(false), fetch: fetchFunction, user_agent: navigator.userAgent });
  const ua = navigator.userAgent;
  const ctx = innertube.session.context.client;
  const localSession = ctx.osName === 'Windows';
  const safari = /Version\/([\d.]+).*Safari/.exec(ua);
  if (safari && (localSession || !ctx.browserName)) Object.assign(ctx, { browserName: 'Safari', browserVersion: safari[1] });
  if (localSession) { // local fallback: report the browser this page really runs in
    const ios = /(iPhone|iPad).*? OS ([\d_]+)/.exec(ua);
    const mac = /Mac OS X ([\d_]+)/.exec(ua);
    if (ios) Object.assign(ctx, { osName: ios[1], osVersion: ios[2].replace(/_/g, '.') });
    else if (mac) Object.assign(ctx, { osName: 'Macintosh', osVersion: mac[1] });
  }
  console.info('[ft] client', JSON.stringify({ session: localSession ? 'local' : 'youtube', ua, platform: navigator.platform, osName: ctx.osName, osVersion: ctx.osVersion, browser: `${ctx.browserName} ${ctx.browserVersion}` }));
  console.info('[ft] Innertube ready, client', innertube.session.context.client.clientName, innertube.session.context.client.clientVersion);

  player = new shaka.Player();
  (window as any).ftShaka = player; // inspection from the desktop harness
  // ponytail: 1080p cap; above that the SABR server returned empty responses on iPhone. Lift once higher tiers are proven.
  player.configure({
    abr: { enabled: true },
    restrictions: { maxHeight: 1080 },
    // Public Invidious proxies answer a good share of range requests with 502; retry hard, fail fast per attempt.
    manifest: { retryParameters: { maxAttempts: 8, baseDelay: 400, backoffFactor: 1.5, timeout: 15000 } },
    streaming: { bufferingGoal: 60, rebufferingGoal: 2, retryParameters: { maxAttempts: 10, baseDelay: 400, backoffFactor: 1.5, timeout: 20000 } },
  });
  await player.attach(video);
  const ui = new shaka.ui.Overlay(player, container, video);
  ui.configure({
    overflowMenuButtons: ['quality', 'language', 'captions', 'playback_rate', 'picture_in_picture', 'loop'],
    seekBarColors: { base: 'rgba(255,255,255,0.3)', buffered: 'rgba(255,255,255,0.54)', played: '#f44336' },
    seekOnTaps: false, // the app handles double taps natively (WebPlayer.swift)
    doubleClickForFullscreen: false,
    forceLandscapeOnFullscreen: false,
  });
  // iPhone WebKit has no element fullscreen, so Shaka would hand the video to AVKit (no Shaka UI, no app
  // control of orientation). Route its video-fullscreen calls to the app, which fills the screen with this
  // page and rotates. The begin/end events keep Shaka's fullscreen button in sync.
  let appFullscreen = false;
  const setFullscreen = (on: boolean) => {
    if (on === appFullscreen) return;
    appFullscreen = on;
    post('fullscreen', { on, wide: !video.videoHeight || video.videoWidth >= video.videoHeight });
    video.dispatchEvent(new Event(on ? 'webkitbeginfullscreen' : 'webkitendfullscreen'));
  };
  Object.defineProperty(video, 'webkitSupportsFullscreen', { get: () => true });
  Object.defineProperty(video, 'webkitDisplayingFullscreen', { get: () => appFullscreen });
  (video as any).webkitEnterFullscreen = () => setFullscreen(true);
  (video as any).webkitExitFullscreen = () => setFullscreen(false);
  (window as any).ftFullscreen = setFullscreen;
  // When the player shrinks back from fullscreen, WebKit keeps the video's layer at the fullscreen frame (no
  // video layer frame update is sent), so the picture is black while audio plays. Resizing the element does not
  // help; display:none for a frame drops its renderer and WebKit builds a new layer at the right size.
  const redraw = () => {
    video.style.display = 'none';
    requestAnimationFrame(() => requestAnimationFrame(() => { video.style.display = ''; }));
  };
  (window as any).ftRedrawVideo = redraw;
  video.addEventListener('webkitendfullscreen', () => { setTimeout(redraw, 300); setTimeout(redraw, 1300); });

  // Double tap on the left/right 40%: back/forward 10 s; further quick taps on that side add 10 s each (like
  // YouTube). Captured on the document before Shaka sees it; the first tap still reaches Shaka (shows controls).
  let lastTap = 0, lastSide = 0, chaining = false;
  document.addEventListener('touchend', (e) => {
    if (e.changedTouches.length !== 1 || e.touches.length) return;
    const t = e.changedTouches[0];
    const r = container.getBoundingClientRect();
    if ((t.target as Element | null)?.closest?.('.shaka-bottom-controls, .shaka-settings-menu, .shaka-overflow-menu')) return;
    const x = (t.clientX - r.left) / r.width;
    const side = x < 0.4 ? -1 : x > 0.6 ? 1 : 0;
    const now = performance.now();
    const quick = side !== 0 && side === lastSide && now - lastTap < 350;
    lastTap = now;
    lastSide = side;
    if (!quick) { chaining = false; return; }
    e.preventDefault();
    e.stopPropagation();
    const delta = side * 10;
    seekBy(delta);
    post('seek', { delta, chained: chaining });
    chaining = true;
  }, { capture: true, passive: false });
  // Recoverable errors are retried by Shaka (and the SABR adapter); only a critical one stops playback.
  player.addEventListener('error', (e: any) => {
    // Errors during load() surface through its rejection; a critical one mid-playback falls back to Invidious.
    if (loading || (e.detail?.severity === shaka.util.Error.Severity.CRITICAL && fallBack(describe(e.detail)))) return;
    if (e.detail?.severity === shaka.util.Error.Severity.CRITICAL) post('error', { msg: describe(e.detail) });
    else console.warn('[ft] recoverable', describe(e.detail));
  });
  // Shaka's own retries were invisible in the log; they carry the HTTP status or timeout of each failure.
  player.getNetworkingEngine()?.addEventListener('retry', (e: any) => console.warn(`[ft] retrying request via ${source}: ${describe(e.error).slice(0, 200)}`));
  player.addEventListener('variantchanged', () => {
    const v = player.getVariantTracks().find((t) => t.active);
    if (v) console.info(`[ft] variant ${v.height}p ${v.videoCodec}/${v.audioCodec}`);
  });

  // Stall log and watchdog. Shaka skips small gaps itself; this covers data that stops arriving.
  const ranges = () => Array.from({ length: video.buffered.length }, (_, i) => `${video.buffered.start(i).toFixed(1)}-${video.buffered.end(i).toFixed(1)}`).join(' ') || 'none';
  const netState = () => {
    const n = (window as any).ftNet;
    return n ? `inflight ${n.inflight}, last HTTP ${n.lastStatus} ${Math.round((performance.now() - n.lastAt) / 1000)}s ago, slowest ${Math.round(n.slowest)}ms` : 'no requests yet';
  };
  player.addEventListener('buffering', (e: any) => {
    if (e.buffering) {
      bufferingSince = performance.now();
      console.info(`[ft] buffering at ${video.currentTime.toFixed(1)}s via ${source}; buffered ${ranges()}; ${netState()}`);
    } else if (bufferingSince) {
      console.info(`[ft] resumed after ${Math.round(performance.now() - bufferingSince)}ms`);
      bufferingSince = 0;
      stallStep = 0;
      stallReloads = 0;
    }
  });
  setInterval(() => {
    if (!bufferingSince || loading || video.paused) return;
    const ms = performance.now() - bufferingSince;
    if (ms > 8000 && stallStep === 0) {
      stallStep = 1;
      const t = video.currentTime;
      // Jump to the next buffered range if one starts just ahead, else nudge the playhead.
      const next = Array.from({ length: video.buffered.length }, (_, i) => video.buffered.start(i)).find((s) => s > t && s - t < 3);
      console.warn(`[ft] stalled ${Math.round(ms / 1000)}s at ${t.toFixed(1)}s; buffered ${ranges()}; ${netState()}; ${next ? `jumping to ${next.toFixed(1)}s` : 'nudging'}`);
      video.currentTime = next ?? t + 0.1;
    } else if (ms > 20000 && stallStep === 1 && current) {
      stallStep = 2;
      const at = video.currentTime || current.start;
      // Two reloads with no progress: the source is not sending video. Try the other one once (YouTube <->
      // Invidious), then give up with an error instead of reloading forever.
      if (stallReloads >= 2) {
        if (source === 'invidious' && !triedYouTubeAgain) {
          triedYouTubeAgain = true;
          console.warn(`[ft] Invidious sent no video after ${stallReloads} reloads; trying YouTube again`);
          source = 'youtube';
          stallReloads = 0;
          run({ ...current, segments, start: at });
        } else if (!fallBack(`stalled ${stallReloads} times`)) {
          post('error', { msg: `Playback stalled: no video arrived from ${source} after ${stallReloads} reloads. ${netState()}` });
        }
        return;
      }
      stallReloads++;
      console.warn(`[ft] still stalled after ${Math.round(ms / 1000)}s; ${netState()}; reload ${stallReloads} at ${at.toFixed(1)}s`);
      run({ ...current, segments, start: at });
    }
  }, 1000);

  let lastSent = 0;
  video.addEventListener('timeupdate', () => {
    const t = video.currentTime;
    const seg = segments.find((s) => t >= s.start && t < s.end - 0.5);
    if (seg) {
      video.currentTime = seg.end;
      post('skipped', { category: seg.category });
    }
    if (Math.abs(t - lastSent) >= 5) {
      lastSent = t;
      post('time', { t, duration: Number.isFinite(video.duration) ? video.duration : 0 });
    }
  });
  video.addEventListener('pause', () => post('time', { t: video.currentTime, duration: Number.isFinite(video.duration) ? video.duration : 0 }));
  video.addEventListener('ended', () => post('ended'));
  video.addEventListener('playing', () => post('playing', { duration: Number.isFinite(video.duration) ? video.duration : 0 }));
  console.info('[ft] player ready');
}

// MARK: playback

async function mintContentPoToken() {
  if (!contentBinding || minting) return;
  minting = true;
  try {
    coldStartToken = botguardService.mintColdStartToken(contentBinding);
    // One token, bound to the video ID, for the player request and SABR, as YouTube's site and Materialious do.
    poToken = await botguardService.mint(contentBinding);
    console.info(`[ft] PO token minted (${botguardService.lastMint})`);
  } catch (e) {
    console.error('[ft] PO token mint failed', e);
  } finally {
    minting = false;
  }
}

// WEB with a content-bound PO token is what YouTube's own site sends; VISIONOS (upstream example's choice)
// needs no token but gets bot-checked on some IPs. Whichever answers OK is reused for SABR reloads.
const PLAYER_CLIENTS = ['WEB', 'VISIONOS'] as const;
let playerClient: (typeof PLAYER_CLIENTS)[number] = 'WEB';

async function playerRequest(videoId: string, reloadPlaybackContext?: unknown) {
  return innertube.actions.execute('/player', {
    videoId,
    contentCheckOk: true,
    racyCheckOk: true,
    ...(playerClient === 'WEB' ? (poToken ? { serviceIntegrityDimensions: { poToken } } : {}) : { client: playerClient }),
    playbackContext: {
      contentPlaybackContext: { signatureTimestamp: innertube.session.player?.signature_timestamp },
      ...(reloadPlaybackContext ? { reloadPlaybackContext } : {}),
    },
  });
}

async function load(args: LoadArgs) {
  const { videoId, start = 0, segments: segs = [] } = args;
  await ready;
  current = args;
  segments = segs;
  poToken = undefined;
  contentBinding = videoId;
  console.info(`[ft] loading ${videoId} at ${Math.round(start)}s via ${source}, ${segs.length} SponsorBlock segments`);
  const loadStart = performance.now();
  const step = (what: string) => console.info(`[ft] +${Math.round(performance.now() - loadStart)}ms ${what}`);
  bufferingSince = 0;
  stallStep = 0;
  await player.unload();
  sabr?.dispose();
  sabr = undefined;
  if (source === 'invidious') return loadInvidious(start, args.invidious!);
  invidiousInfo = args.invidious ? fetchInvidious(videoId, args.invidious) : undefined;

  await mintContentPoToken();
  step('PO tokens');
  const cpn = Utils.generateRandomString(16);
  let info: YT.VideoInfo | undefined;
  const refusals: string[] = [];
  for (const c of PLAYER_CLIENTS) {
    playerClient = c;
    const attempt = new YT.VideoInfo([await playerRequest(videoId)], innertube.actions, cpn);
    const status = attempt.playability_status?.status;
    console.info(`[ft] player ${c}${c === 'WEB' ? (poToken ? ' +PO token' : ' (no PO token)') : ''}: ${status} ${attempt.playability_status?.reason ?? ''}`);
    if (status === 'OK') { info = attempt; break; }
    refusals.push(`${c}: ${status} ${attempt.playability_status?.reason ?? ''}`);
  }
  if (!info) {
    // "Sign in to confirm you're not a bot" (LOGIN_REQUIRED) is YouTube flagging this IP address.
    if (refusals.some((r) => /LOGIN_REQUIRED|not a bot|unusual traffic/i.test(r))) {
      post('blocked', { reason: refusals.join(' | '), fallback: !!current?.invidious });
    }
    throw new Error(`YouTube refused playback — ${refusals.join(' | ')}`);
  }

  const isLive = !!info.basic_info.is_live;
  const isPostLiveDVR = !!info.basic_info.is_post_live_dvr ||
    (!!info.basic_info.is_live_content && !!(info.streaming_data?.dash_manifest_url || info.streaming_data?.hls_manifest_url));
  const client = innertube.session.context.client;

  sabr = new FtSabrStreamingAdapter({
    playerAdapter: new ShakaPlayerAdapter(),
    clientInfo: {
      osName: client.osName,
      osVersion: client.osVersion,
      clientName: parseInt(Constants.CLIENT_NAME_IDS[client.clientName as keyof typeof Constants.CLIENT_NAME_IDS]),
      clientVersion: client.clientVersion,
    },
  });
  sabr.remint = async () => {
    poToken = undefined;
    await mintContentPoToken();
  };
  sabr.onMintPoToken(async () => {
    if (!poToken) {
      if (isLive) await mintContentPoToken();
      else mintContentPoToken();
    }
    return poToken || coldStartToken || '';
  });
  // Audio and video requests can both ask for a reload at once; share one player request.
  let reloading: Promise<void> | undefined;
  sabr.onReloadPlayerResponse((ctx) => reloading ??= (async () => {
    console.info('[ft] SABR asked for a fresh player response');
    const re = new YT.VideoInfo([await playerRequest(videoId, ctx)], innertube.actions, cpn);
    console.info('[ft] reload', re.playability_status?.status, re.playability_status?.reason ?? '');
    sabr!.setStreamingURL(await innertube.session.player!.decipher(re.streaming_data?.server_abr_streaming_url));
    sabr!.setUstreamerConfig(re.player_config?.media_common_config.media_ustreamer_request_config?.video_playback_ustreamer_config);
  })().finally(() => { reloading = undefined; }));
  sabr.attach(player);

  let manifest: string | undefined;
  if (info.streaming_data) {
    if (isLive) {
      manifest = info.streaming_data.hls_manifest_url ?? (info.streaming_data.dash_manifest_url && `${info.streaming_data.dash_manifest_url}/mpd_version/7`);
    } else if (isPostLiveDVR) {
      manifest = info.streaming_data.hls_manifest_url || `${info.streaming_data.dash_manifest_url}/mpd_version/7`;
    } else {
      sabr.setStreamingURL(await innertube.session.player!.decipher(info.streaming_data.server_abr_streaming_url));
      sabr.setUstreamerConfig(info.player_config?.media_common_config.media_ustreamer_request_config?.video_playback_ustreamer_config);
      sabr.setServerAbrFormats(info.streaming_data.adaptive_formats.map(buildSabrFormat));
      manifest = `data:application/dash+xml;base64,${btoa(await info.toDash({
        manifest_options: { is_sabr: true, captions_format: 'vtt', include_thumbnails: false },
      }))}`;
    }
  }
  if (!manifest) throw new Error('No playable manifest in the player response');

  console.info(`[ft] ${isLive ? 'live' : isPostLiveDVR ? 'post-live DVR' : 'SABR VOD'} manifest, ${info.streaming_data?.adaptive_formats.length ?? 0} formats`);
  step('player response + manifest');
  await player.load(manifest, isLive ? undefined : start);
  step('Shaka loaded (first segments in)');
  video.addEventListener('playing', () => step('first frame'), { once: true });
  video.play().catch((e) => console.warn('[ft] autoplay blocked', describe(e)));
  post('loaded', { title: info.basic_info.title ?? '', duration: Number.isFinite(info.basic_info.duration) ? info.basic_info.duration : 0, isLive });
}

// MARK: Invidious fallback

async function loadInvidious(start: number, instance: string) {
  // The SABR adapter's dispose unregistered Shaka's http(s) plugins; plain fetch is all Invidious needs.
  for (const scheme of ['http', 'https']) {
    shaka.net.NetworkingEngine.registerScheme(scheme, shaka.net.HttpFetchPlugin.parse, shaka.net.NetworkingEngine.PluginPriority.FALLBACK);
  }
  // Prefetched copy if it worked; one fresh try otherwise (instances are often briefly slow or down).
  const d = await (invidiousInfo ?? Promise.reject()).catch(() => fetchInvidious(current!.videoId, instance));
  const mpd = invidiousDash(d);
  console.info(`[ft] Invidious manifest from ${instance}`);
  await player.load(`data:application/dash+xml;base64,${btoa(unescape(encodeURIComponent(mpd)))}`, start);
  video.play().catch((e) => console.warn('[ft] autoplay blocked', describe(e)));
  post('loaded', { title: d.title ?? '', duration: Number(d.lengthSeconds) || 0, isLive: !!d.liveNow });
}

/** DASH (SegmentBase) manifest from Invidious /api/v1/videos adaptiveFormats; URLs are the instance's proxy. */
function invidiousDash(d: any): string {
  const esc = (s: unknown) => String(s ?? '').replace(/&/g, '&amp;').replace(/"/g, '&quot;').replace(/</g, '&lt;');
  const seen = new Set<string>();
  const sets = new Map<string, any[]>();
  for (const f of d.adaptiveFormats ?? []) {
    if (!f.url || !f.init || !f.index || seen.has(String(f.itag))) continue;
    seen.add(String(f.itag));
    const mime = String(f.type).split(';')[0];
    if (!sets.has(mime)) sets.set(mime, []);
    sets.get(mime)!.push(f);
  }
  if (!sets.size) throw new Error('Invidious returned no adaptive formats');
  let id = 0;
  const adaptation = [...sets].map(([mime, fs]) => {
    const isVideo = mime.startsWith('video');
    const reps = fs.map((f) => {
      const codecs = /codecs="([^"]+)"/.exec(f.type)?.[1] ?? '';
      const [w, h] = String(f.size ?? '').split('x');
      const dims = isVideo ? `${w ? ` width="${esc(w)}"` : ''}${h ? ` height="${esc(h)}"` : ''}${f.fps ? ` frameRate="${esc(f.fps)}"` : ''}` : ` audioSamplingRate="${esc(f.audioSampleRate)}"`;
      const channels = isVideo ? '' : `<AudioChannelConfiguration schemeIdUri="urn:mpeg:dash:23003:3:audio_channel_configuration:2011" value="${esc(f.audioChannels ?? 2)}"/>`;
      return `<Representation id="${esc(f.itag)}" codecs="${esc(codecs)}" bandwidth="${esc(f.bitrate)}"${dims}>${channels}<BaseURL>${esc(f.url)}</BaseURL><SegmentBase indexRange="${esc(f.index)}"><Initialization range="${esc(f.init)}"/></SegmentBase></Representation>`;
    }).join('');
    return `<AdaptationSet id="${id++}" mimeType="${esc(mime)}" subsegmentAlignment="true">${reps}</AdaptationSet>`;
  }).join('');
  return `<?xml version="1.0" encoding="UTF-8"?><MPD xmlns="urn:mpeg:dash:schema:mpd:2011" profiles="urn:mpeg:dash:profile:isoff-on-demand:2011" type="static" minBufferTime="PT1.5S" mediaPresentationDuration="PT${Number(d.lengthSeconds) || 0}S"><Period>${adaptation}</Period></MPD>`;
}

// MARK: entry points for the native side

// Errors from a load that a newer one replaced (e.g. the Invidious retry) are not reported.
let loadGen = 0;
let loading = false;
function run(args: LoadArgs) {
  const gen = ++loadGen;
  loading = true;
  load(args).finally(() => { if (gen === loadGen) loading = false; })
    .catch((e) => { if (gen === loadGen && !fallBack(describe(e))) post('error', { msg: describe(e) }); });
}

/** Any YouTube failure (refused, withheld media, critical stream error) retries the same spot via Invidious. */
function fallBack(reason: string): boolean {
  if (source !== 'youtube' || !current?.invidious) return false;
  source = 'invidious';
  stallReloads = 0;
  console.warn(`[ft] YouTube playback failed (${reason.slice(0, 200)}); falling back to Invidious`);
  run({ ...current, segments, start: video.currentTime || current.start });
  return true;
}
let triedYouTubeAgain = false;
(window as any).ftLoad = (args: LoadArgs) => {
  source = 'youtube';
  stallReloads = 0;
  triedYouTubeAgain = false;
  run(args);
};
(window as any).ftPause = () => video.pause();
function seekBy(delta: number) {
  const end = Number.isFinite(video.duration) ? video.duration : Infinity;
  video.currentTime = Math.max(0, Math.min(end - 0.5, video.currentTime + delta));
}
(window as any).ftSeek = seekBy;
(window as any).ftSegments = (s: Segment[]) => { segments = s; console.info(`[ft] ${s.length} SponsorBlock segments`); };

ready = init().catch((e) => {
  post('error', { msg: `init failed: ${describe(e)}` });
  throw e;
});
post('boot');

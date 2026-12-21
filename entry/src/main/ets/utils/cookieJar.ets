import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'CookieJar';
const DOMAIN = 0x0012;
const HOST_ORIGIN = 'mobilelearn.chaoxing.com';
const HOST_DATA_XXT = 'data-xxt.aichaoxing.com';

interface JarCookie {
  name: string;
  value: string;
  domain: string;
  path: string;
  secure: boolean;
  hostOnly: boolean;
  expiresAt: number;
}

interface SessionStore {
  hostStore: Map<string, JarCookie[]>;
  session: JarCookie[];
}

interface ParsedUrl {
  host: string;
  path: string;
  isHttps: boolean;
}

function canonicalHost(host: string): string {
  return host === HOST_DATA_XXT ? HOST_ORIGIN : host;
}

function isIdentityCookie(cookie: JarCookie): boolean {
  return !cookie.hostOnly && cookie.domain === 'chaoxing.com';
}

function cookieMatches(cookie: JarCookie, host: string, path: string, isHttps: boolean): boolean {
  if (cookie.expiresAt !== -1 && cookie.expiresAt <= Date.now()) {
    return false;
  }
  if (cookie.hostOnly) {
    if (host !== cookie.domain) {
      return false;
    }
  } else if (host !== cookie.domain && !host.endsWith('.' + cookie.domain)) {
    return false;
  }
  const cookiePath = cookie.path;
  if (path !== cookiePath) {
    if (!path.startsWith(cookiePath)) {
      return false;
    }
    if (!cookiePath.endsWith('/') && path.charAt(cookiePath.length) !== '/') {
      return false;
    }
  }
  if (cookie.secure && !isHttps) {
    return false;
  }
  return true;
}

function defaultPath(requestPath: string): string {
  if (!requestPath.startsWith('/')) {
    return '/';
  }
  const lastSlash = requestPath.lastIndexOf('/');
  if (lastSlash <= 0) {
    return '/';
  }
  return requestPath.substring(0, lastSlash);
}

function parseSetCookie(header: string, requestHost: string, requestPath: string): JarCookie | null {
  const parts = header.split(';');
  const first = parts[0].trim();
  const eq = first.indexOf('=');
  if (eq <= 0) {
    return null;
  }
  const name = first.substring(0, eq).trim();
  const value = first.substring(eq + 1).trim();
  if (!name) {
    return null;
  }
  let domain = requestHost;
  let hostOnly = true;
  let path = defaultPath(requestPath);
  let secure = false;
  let expiresAt = -1;
  let maxAge: number | null = null;
  let expiresValue: number | null = null;
  for (let i = 1; i < parts.length; i++) {
    const attr = parts[i].trim();
    const attrEq = attr.indexOf('=');
    const attrName = (attrEq >= 0 ? attr.substring(0, attrEq) : attr).trim().toLowerCase();
    const attrValue = attrEq >= 0 ? attr.substring(attrEq + 1).trim() : '';
    if (attrName === 'domain' && attrValue) {
      domain = attrValue.replace(/^\./, '').toLowerCase();
      hostOnly = false;
    } else if (attrName === 'path' && attrValue) {
      path = attrValue;
    } else if (attrName === 'secure') {
      secure = true;
    } else if (attrName === 'max-age') {
      const parsedAge = Number.parseInt(attrValue, 10);
      if (!Number.isNaN(parsedAge)) {
        maxAge = parsedAge;
      }
    } else if (attrName === 'expires') {
      const parsedExp = Date.parse(attrValue);
      if (!Number.isNaN(parsedExp)) {
        expiresValue = parsedExp;
      }
    }
  }
  if (maxAge !== null) {
    expiresAt = maxAge <= 0 ? 0 : Date.now() + maxAge * 1000;
  } else if (expiresValue !== null) {
    expiresAt = expiresValue;
  }
  return { name: name, value: value, domain: domain, path: path, secure: secure, hostOnly: hostOnly, expiresAt: expiresAt };
}

function mergeByName(base: JarCookie[], override: JarCookie[]): JarCookie[] {
  const merged = new Map<string, JarCookie>();
  for (const cookie of base) {
    merged.set(cookie.name, cookie);
  }
  for (const cookie of override) {
    merged.set(cookie.name, cookie);
  }
  return Array.from(merged.values());
 }

/**
 * 对齐上游 ChaoxingHttpCookieJar 的会话级 Cookie 合并（终局语义）：
 * 每客户端一个 jar（Harmony 按传入 cookies 字符串哈希分会话，DB cookies 字符串为种子导入）；
 * /fanyalogin 整表替换身份会话、/apis/login/userLogin4Uname.do 身份按名合并入会话并清除 hostStore 同名身份项；
 * data-xxt 的 cookie 改域为 mobilelearn 并按 canonical host 分桶；load 时 session 按名被 hostCookies 覆盖、须 expiresAt>now 且 matches；
 * 非 chaoxing.com 且 canonical != mobilelearn 时只回 hostCookies。
 */
export class ChaoxingCookieJar {
  private static readonly sessions: Map<string, SessionStore> = new Map();

  private static sessionFor(sessionKey: string): SessionStore {
    let store = ChaoxingCookieJar.sessions.get(sessionKey);
    if (!store) {
      store = { hostStore: new Map<string, JarCookie[]>(), session: [] };
      ChaoxingCookieJar.sessions.set(sessionKey, store);
    }
    return store;
  }

  static importCookiesString(sessionKey: string, cookiesString: string): void {
    if (!cookiesString || ChaoxingCookieJar.sessions.has(sessionKey)) {
      return;
    }
    const store = ChaoxingCookieJar.sessionFor(sessionKey);
    const pairs = cookiesString.split(';');
    for (const pair of pairs) {
      const trimmed = pair.trim();
      const eq = trimmed.indexOf('=');
      if (eq <= 0) {
        continue;
      }
      const name = trimmed.substring(0, eq).trim();
      const value = trimmed.substring(eq + 1).trim();
      if (!name) {
        continue;
      }
      store.session.push({
        name: name, value: value, domain: 'chaoxing.com', path: '/', secure: false, hostOnly: false, expiresAt: -1
      });
    }
  }

  private static saveHostCookies(store: SessionStore, requestHost: string, cookies: JarCookie[]): void {
    const host = canonicalHost(requestHost);
    let bucket = store.hostStore.get(host);
    if (!bucket) {
      bucket = [];
      store.hostStore.set(host, bucket);
    }
    for (const cookie of cookies) {
      let mapped = cookie;
      if (cookie.domain === HOST_DATA_XXT) {
        mapped = {
          name: cookie.name, value: cookie.value, domain: HOST_ORIGIN, path: cookie.path,
          secure: cookie.secure, hostOnly: cookie.hostOnly, expiresAt: cookie.expiresAt
        };
      }
      const existing = bucket.findIndex(item => item.name === mapped.name);
      if (existing >= 0) {
        bucket[existing] = mapped;
      } else {
        bucket.push(mapped);
      }
    }
  }

  static saveFromResponse(sessionKey: string, requestUrl: string, setCookieHeaders: string[]): void {
    if (!setCookieHeaders || setCookieHeaders.length === 0) {
      return;
    }
    const parsed = ChaoxingCookieJar.parseUrl(requestUrl);
    const cookies: JarCookie[] = [];
    for (const header of setCookieHeaders) {
      const cookie = parseSetCookie(header, parsed.host, parsed.path);
      if (cookie) {
        cookies.push(cookie);
      } else if (header) {
        hilog.warn(DOMAIN, TAG, 'drop malformed Set-Cookie: %{public}s', header.substring(0, 80));
      }
    }
    if (cookies.length === 0) {
      return;
    }
    const store = ChaoxingCookieJar.sessionFor(sessionKey);
    if (parsed.host.endsWith('chaoxing.com') && parsed.path === '/fanyalogin') {
      const identity = cookies.filter(cookie => isIdentityCookie(cookie));
      store.session = identity.slice();
      const rest = cookies.filter(cookie => !identity.includes(cookie));
      const groups = new Map<string, JarCookie[]>();
      for (const cookie of rest) {
        const host = canonicalHost(cookie.domain);
        const group = groups.get(host) ?? [];
        group.push(cookie);
        groups.set(host, group);
      }
      groups.forEach((hostCookies, host) => ChaoxingCookieJar.saveHostCookies(store, host, hostCookies));
      return;
    }
    if (parsed.path === '/apis/login/userLogin4Uname.do') {
      const identity = cookies.filter(cookie => isIdentityCookie(cookie));
      const identityNames = new Set<string>(identity.map(cookie => cookie.name));
      const keep = store.session.filter(cookie => !identityNames.has(cookie.name));
      store.session = mergeByName(keep, identity);
      store.hostStore.forEach((hostCookies, host) => {
        store.hostStore.set(host, hostCookies.filter(cookie =>
          !(isIdentityCookie(cookie) && identityNames.has(cookie.name))));
      });
      ChaoxingCookieJar.saveHostCookies(store, parsed.host, cookies.filter(cookie => !identity.includes(cookie)));
      return;
    }
    ChaoxingCookieJar.saveHostCookies(store, parsed.host, cookies);
  }

  static loadForRequest(sessionKey: string, requestUrl: string): string {
    const parsed = ChaoxingCookieJar.parseUrl(requestUrl);
    const host = canonicalHost(parsed.host);
    const store = ChaoxingCookieJar.sessions.get(sessionKey);
    if (!store) {
      return '';
    }
    const now = Date.now();
    const bucket = store.hostStore.get(host) ?? [];
    const hostCookies = bucket.filter(cookie =>
      (cookie.expiresAt === -1 || cookie.expiresAt > now) && cookieMatches(cookie, host, parsed.path, parsed.isHttps));
    if (!parsed.host.endsWith('chaoxing.com') && host !== HOST_ORIGIN) {
      return ChaoxingCookieJar.joinCookies(hostCookies);
    }
    const sessionCookies = store.session.filter(cookie =>
      (cookie.expiresAt === -1 || cookie.expiresAt > now) && cookieMatches(cookie, host, parsed.path, parsed.isHttps));
    return ChaoxingCookieJar.joinCookies(mergeByName(sessionCookies, hostCookies));
  }

  static snapshot(sessionKey: string): string {
    return ChaoxingCookieJar.loadForRequest(sessionKey, 'https://' + HOST_ORIGIN + '/');
  }

  private static joinCookies(cookies: JarCookie[]): string {
    return cookies.map(cookie => cookie.name + '=' + cookie.value).join('; ');
  }

  private static parseUrl(rawUrl: string): ParsedUrl {
    const schemeEnd = rawUrl.indexOf('://');
    const isHttps = schemeEnd >= 0 ? rawUrl.substring(0, schemeEnd).toLowerCase() === 'https' : true;
    const afterScheme = schemeEnd >= 0 ? rawUrl.substring(schemeEnd + 3) : rawUrl;
    const slashIdx = afterScheme.indexOf('/');
    const host = (slashIdx >= 0 ? afterScheme.substring(0, slashIdx) : afterScheme).toLowerCase();
    const pathAndRest = slashIdx >= 0 ? afterScheme.substring(slashIdx) : '/';
    const qIdx = pathAndRest.indexOf('?');
    const path = qIdx >= 0 ? pathAndRest.substring(0, qIdx) : pathAndRest;
    return { host: host, path: path !== '' ? path : '/', isHttps: isHttps };
  }
}

export function cookieSessionKey(cookies: string): string {
  let hash = 0;
  for (let i = 0; i < cookies.length; i++) {
    hash = ((hash << 5) - hash + cookies.charCodeAt(i)) | 0;
  }
  return 's' + hash.toString(36) + ':' + cookies.length;
}

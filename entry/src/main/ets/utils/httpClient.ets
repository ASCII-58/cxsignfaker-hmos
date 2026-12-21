import http from '@ohos.net.http';
import fs from '@ohos.file.fs';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ChaoxingCookieJar, cookieSessionKey } from './cookieJar';

const TAG = 'HttpClient';
const DOMAIN = 0x0010;

/** 对齐上游 chaoxingUserAgent 默认值：官方学习通 Android 客户端 UA（LCR007 排查实验） */
const CHAOXING_APP_UA = 'Dalvik/2.1.0 (Linux; U; Android 12; SM-N9006 Build/8aba9e4.0) ' +
  '(schild:2d97f7b9439f21333c946878fc4d6ccb) (device:SM-N9006) Language/zh_CN ' +
  'com.chaoxing.mobile/ChaoXingStudy_3_6.7.5_android_phone_10941_314 ' +
  '(@Kalimdor)_68f184fd763546c1a04ab3a09b3deebb';

interface UrlParts {
  scheme: string;
  host: string;
  path: string;
  rest: string;
}

interface DoRequestResult {
  code: number;
  body: string;
  setCookie: string[];
}

/** 原始响应（body 为文本；cookies = 会话 jar 合并后的完整 Cookie 串） */
export interface RawHttpResponse {
  code: number;
  body: string;
  cookies: string;
}

/** 对齐上游 ChaoxingSignRoute：签到域双 host 路由 */
const HOST_ORIGIN = 'mobilelearn.chaoxing.com';
const HOST_DATA_XXT = 'data-xxt.aichaoxing.com';

/**
 * 网络请求统一助手：收敛 http.createHttp/destroy 样板
 * 调用方自行决定如何解释响应码与响应体
 */
export class Http {
  /**
   * GET 请求，返回原始响应
   */
  static async get(url: string, cookies?: string, extraHeaders?: Record<string, string>): Promise<RawHttpResponse> {
    return await Http.request(url, http.RequestMethod.GET, undefined, cookies, extraHeaders);
  }

  /**
   * POST 请求（application/x-www-form-urlencoded），返回原始响应
   */
  static async postForm(url: string, formBody: string, cookies?: string,
    extraHeaders?: Record<string, string>): Promise<RawHttpResponse> {
    return await Http.request(url, http.RequestMethod.POST, formBody, cookies, extraHeaders);
  }

  /**
   * POST 请求（application/json），body 为序列化后的 JSON，返回原始响应
   */
  static async postJson(url: string, data: object, extraHeaders?: Record<string, string>): Promise<RawHttpResponse> {
    const header: Record<string, string> = { 'Content-Type': 'application/json' };
    if (extraHeaders) {
      const headerKeys = Object.keys(extraHeaders);
      for (let i = 0; i < headerKeys.length; i++) {
        header[headerKeys[i]] = extraHeaders[headerKeys[i]];
      }
    }
    return await Http.request(url, http.RequestMethod.POST, JSON.stringify(data), undefined, header);
  }

  /**
   * GET 并解析 JSON 响应体
   */
  static async getJson(url: string, cookies?: string, extraHeaders?: Record<string, string>): Promise<object> {
    return JSON.parse((await Http.get(url, cookies, extraHeaders)).body) as object;
  }

  /**
   * GET JSONP 响应（形如 callback({...})）并解析为对象
   */
  static async getJsonp(url: string, callback: string, cookies?: string,
    extraHeaders?: Record<string, string>): Promise<object> {
    const body = (await Http.get(url, cookies, extraHeaders)).body
      .replace(`${callback}(`, '')
      .replace(/\)$/, '');
    return JSON.parse(body) as object;
  }

  /**
   * GET 二进制内容，非 200 抛错
   */
  static async getBuffer(url: string, extraHeaders?: Record<string, string>): Promise<ArrayBuffer> {
    const header: Record<string, string> = {};
    if (extraHeaders) {
      const headerKeys = Object.keys(extraHeaders);
      for (let i = 0; i < headerKeys.length; i++) {
        header[headerKeys[i]] = extraHeaders[headerKeys[i]];
      }
    }
    if (!header['User-Agent']) {
      // cldisk 等云盘 CDN 校验 UA：无 UA 或浏览器 UA 均返回 403（对齐上游全局 OkHttpClient 拦截器行为）
      header['User-Agent'] = CHAOXING_APP_UA;
    }
    const httpRequest = http.createHttp();
    try {
      const result = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        header: header,
        connectTimeout: 30000,
        readTimeout: 30000
      });
      if (result.responseCode !== 200) {
        throw new Error(`下载失败(${result.responseCode})`);
      }
      return result.result as ArrayBuffer;
    } finally {
      httpRequest.destroy();
    }
  }

  private static async doRequest(url: string, method: http.RequestMethod, extraData: string | undefined,
    header: Record<string, string>): Promise<DoRequestResult> {
    const httpRequest = http.createHttp();
    try {
      const result = await httpRequest.request(url, {
        method: method,
        extraData: extraData,
        header: header
      });
      const rawSetCookie = result.header ? (result.header['set-cookie'] as string[] | undefined) : undefined;
      const setCookie: string[] = rawSetCookie
        ? (Array.isArray(rawSetCookie) ? rawSetCookie : [rawSetCookie as string])
        : [];
      return { code: result.responseCode, body: result.result.toString(), setCookie: setCookie };
    } finally {
      httpRequest.destroy();
    }
  }

  /** 解析 URL 的 scheme/host/path（手动解析，避免 URL 全局的兼容问题） */
  private static splitUrl(url: string): UrlParts {
    const schemeEnd = url.indexOf('://');
    const scheme = schemeEnd >= 0 ? url.substring(0, schemeEnd) : 'https';
    const afterScheme = schemeEnd >= 0 ? url.substring(schemeEnd + 3) : url;
    const slashIdx = afterScheme.indexOf('/');
    const host = slashIdx >= 0 ? afterScheme.substring(0, slashIdx) : afterScheme;
    const pathAndRest = slashIdx >= 0 ? afterScheme.substring(slashIdx) : '/';
    const qIdx = pathAndRest.indexOf('?');
    const path = qIdx >= 0 ? pathAndRest.substring(0, qIdx) : pathAndRest;
    const rest = qIdx >= 0 ? pathAndRest.substring(qIdx) : '';
    return { scheme: scheme, host: host, path: path, rest: rest };
  }

  private static async request(url: string, method: http.RequestMethod, extraData?: string, cookies?: string,
    extraHeaders?: Record<string, string>): Promise<RawHttpResponse> {
    const sessionKey = cookies ? cookieSessionKey(cookies) : '';
    if (cookies) {
      ChaoxingCookieJar.importCookiesString(sessionKey, cookies);
    }
    const parts = Http.splitUrl(url);
    const effectiveCookie = cookies ? ChaoxingCookieJar.loadForRequest(sessionKey, url) : '';
    const header: Record<string, string> = {};
    if (effectiveCookie) {
      header['Cookie'] = effectiveCookie;
    }
    if (method === http.RequestMethod.POST) {
      header['Content-Type'] = 'application/x-www-form-urlencoded';
    }
    if (extraHeaders) {
      const headerKeys = Object.keys(extraHeaders);
      for (let i = 0; i < headerKeys.length; i++) {
        header[headerKeys[i]] = extraHeaders[headerKeys[i]];
      }
    }
    if (!header['User-Agent']) {
      header['User-Agent'] = CHAOXING_APP_UA;
    }
    // ChaoxingSignRoute：mobilelearn 实际发 data-xxt + Host 头；data-xxt 加 Host 头；其余直通
    const isSignHost = parts.host === HOST_ORIGIN || parts.host === HOST_DATA_XXT;
    const routedUrl = parts.host === HOST_ORIGIN
      ? parts.scheme + '://' + HOST_DATA_XXT + parts.path + parts.rest
      : url;
    const routedHeader: Record<string, string> = {};
    const headerKeys2 = Object.keys(header);
    for (let i = 0; i < headerKeys2.length; i++) {
      routedHeader[headerKeys2[i]] = header[headerKeys2[i]];
    }
    if (isSignHost) {
      routedHeader['Host'] = HOST_ORIGIN;
    }
    const fallbackHeader: Record<string, string> = {};
    const fallbackKeys = Object.keys(header);
    for (let i = 0; i < fallbackKeys.length; i++) {
      fallbackHeader[fallbackKeys[i]] = header[fallbackKeys[i]];
    }
    let outcome: DoRequestResult;
    try {
      outcome = await Http.doRequest(routedUrl, method, extraData, routedHeader);
    } catch (requestError) {
      if (!isSignHost) {
        throw new Error((requestError as Error).message);
      }
      outcome = await Http.doRequest(url, method, extraData, fallbackHeader);
    }
    if (isSignHost && outcome.code === 404) {
      outcome = await Http.doRequest(url, method, extraData, fallbackHeader);
    }
    if (cookies && outcome.setCookie.length > 0) {
      ChaoxingCookieJar.saveFromResponse(sessionKey, url, outcome.setCookie);
    }
    return {
      code: outcome.code,
      body: outcome.body,
      cookies: cookies ? ChaoxingCookieJar.snapshot(sessionKey) : ''
    };
  }
}

/**
 * 将二进制内容写入文件
 */
export function writeBufferToFile(filePath: string, buffer: ArrayBuffer): void {
  const file = fs.openSync(filePath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  fs.writeSync(file.fd, buffer);
  fs.closeSync(file);
  hilog.debug(DOMAIN, TAG, `Wrote ${buffer.byteLength} bytes to file`);
}

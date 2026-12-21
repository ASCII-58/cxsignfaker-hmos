import { ChaoXingApi } from './PublicAPI';
import { CourseAndActivity } from './classFun';
import { Http } from './httpClient';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { JSON, util } from '@kit.ArkTS';
import { systemDateTime } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { ChaoxingUtils } from './utils';

const TAG = 'SignService';
const DOMAIN = 0x0002; // 日志域（自定义即可）

// 常量定义
const SIGN_TIME_MARKER = '<p class="signtime">';
const SIGN_EXPIRED_MARKER = '下次早点哦';
const SIGN_NO_PERMISSION_MARKER = '校验失败，未查询到活动数据';
const NO_SIGN_OFF_EVENT = 4999; // 上游约定：signOutPublishTimeStamp==4999 表示无签退
const NEXT_SIGN_INTERVAL_MS = 200; // 对齐上游：代签用户之间的间隔

export interface UserQueryObject {
  uid: string;
  fid: string;
  name: string;
}

export interface CommonSignParams {
  activeId: string;
  latitude: string;
  longitude: string;
  address: string;
  enc?: string;
  objectId?: string;
  signCode?: string;
  validate?: string;
  location?: string;
  courseId?: string;
  currentFaceId?: string;
  faceEnc?: string;
  faceCode?: string;
  enc2?: string;
  faceFailCode?: string;
  faceFailConfirmed?: string;
}

/** 完整活动详情（getPPTActiveInfo 的 data 字段） */
export interface SignDetailResult extends SignInfoResult {
  ifNeedVCode: number;
  openCheckFaceFlag: number;
  ifphoto: boolean;
  locationLatitude: string;
  locationLongitude: string;
  locationRange: number;
  ifopenAddress: number;
  ifrefreshewm: number;
  otherId: string;
}

/** 签到结果统一解析（对齐上游 checkSignResult 终局的全部状态） */
export interface SignOutcome {
  kind: string; // success | already | captcha | ended | qrcodeExpired | wrongPosition | face | faceFail | antiCheat | error
  message: string;
  needCaptcha: boolean;
  /** validate_<enc2> 携带的二级 enc（对齐上游 signEnc2） */
  signEnc2?: string | null;
  /** faceFail_<code> 的失败码（对齐上游 failCode） */
  faceFailCode?: number | null;
}

/** 待签到的用户信息（含 puid，与上游签到参数一致） */
export interface SignUserParam {
  cookies: string;
  uname: string;
  uid: string;
  fid: string;
}

export interface SignInfoResult {
  signInId: number;
  signOutId: number;
  signOutPublishTimeStamp: number;
}

export function getFaceFailReason(code: number | null | undefined): string {
  return code === 2 ? '活体检测失败' : '未通过人脸校验';
}

export function parseSignResult(rawInput: string): SignOutcome {
  const raw = rawInput.trim();
  if (raw === '签到环境异常，请重新进入签到页') {
    return { kind: 'antiCheat', message: '同一张人脸照片多次使用被学习通拦截', needCaptcha: false };
  }
  if (raw.startsWith('[face]')) {
    return { kind: 'face', message: raw.substring(6), needCaptcha: false };
  }
  if (raw === 'success2') {
    return { kind: 'ended', message: '迟到或签到已结束', needCaptcha: false };
  }
  if (raw === 'fail-need-qrcode') {
    return { kind: 'error', message: '签到失败：服务端要求提交二维码参数（enc），请重新扫描老师展示的二维码', needCaptcha: false };
  }
  if (raw === '签到失败，请重新扫描。') {
    return { kind: 'qrcodeExpired', message: '签到二维码已过期，请重新扫码', needCaptcha: false };
  }
  if (raw.startsWith('checkFace_')) {
    const suffix = raw.substring('checkFace_'.length);
    return { kind: 'error', message: raw, needCaptcha: false, signEnc2: suffix.trim() !== '' ? suffix : null };
  }
  if (raw.startsWith('errorLocation')) {
    const distance = parseFloat(raw.split('_')[1]);
    let message = '位置不在设置范围内';
    if (!isNaN(distance)) {
      message += `，距离签到点${distance}米`;
    }
    return { kind: 'wrongPosition', message: message, needCaptcha: false };
  }
  if (raw === '您已签到过了') {
    return { kind: 'already', message: '您已签到过了', needCaptcha: false };
  }
  if (raw.includes('同一设备不允许重复签到')) {
    return { kind: 'error', message: '同一设备不允许重复签到', needCaptcha: false };
  }
  if (raw === 'validate' || raw.startsWith('validate_')) {
    let signEnc2: string | null = null;
    if (raw.startsWith('validate_')) {
      const suffix = raw.substring('validate_'.length);
      signEnc2 = suffix.trim() !== '' ? suffix : null;
    }
    return { kind: 'captcha', message: '需要验证码', needCaptcha: true, signEnc2: signEnc2 };
  }
  if (raw.startsWith('faceFail_')) {
    const codeNum = Number(raw.substring('faceFail_'.length));
    const failCode = Number.isInteger(codeNum) ? codeNum : null;
    return { kind: 'faceFail', message: getFaceFailReason(failCode), needCaptcha: false, faceFailCode: failCode };
  }
  if (raw === 'success') {
    return { kind: 'success', message: '签到成功', needCaptcha: false };
  }
  if (raw.includes('<html') || raw.includes('500 Internal Server Error')) {
    return { kind: 'error', message: '服务端错误 (500)', needCaptcha: false };
  }
  return { kind: 'error', message: raw, needCaptcha: false };
}

/**
 * 超星签到核心：预签到/行为分析/执行签到/签退/签到详情
 * 验证码见 captchaApi.ets，人脸见 faceApi.ets
 */
export class Sign {
  static readonly NEXT_SIGN_INTERVAL_MS = NEXT_SIGN_INTERVAL_MS;

  /**
   * preSign 响应里提取到的 enc 缓存
   * key = 活动 ID + 会话 Cookie：按「活动 + 登录会话」双维度隔离，
   * 杜绝多用户并行预签到互相覆盖、以及跨活动沿用过期 enc（原先 lastPreSignEnc 单值缓存的缺陷）
   */
  private static readonly preSignEncCache: Map<string, string> = new Map();
  /** 缓存条目上限，超出后整体清空（可用条目本就极少，无需 LRU） */
  private static readonly ENC_CACHE_MAX_SIZE = 64;

  /** 构造 enc 缓存键：活动与会话同时参与，任一不同都视为不同的签到上下文 */
  private static buildEncCacheKey(activityId: string, cookies: string): string {
    return `${activityId}|${cookies}`;
  }

  /** 写入 enc 缓存，超出容量上限时整体清空 */
  private static cacheEnc(key: string, enc: string): void {
    if (Sign.preSignEncCache.size >= Sign.ENC_CACHE_MAX_SIZE) {
      Sign.preSignEncCache.clear();
    }
    Sign.preSignEncCache.set(key, enc);
  }

  /**
   * 预签到（对齐上游：POST ext 表单 + 分析回传）
   * 可签到状态下校验用户是否在班级（对齐上游 checkSignStatusThrowException）
   * @returns -1 = 无权限（校验失败/不在班级） | 0 = 已签到 | 1 = 可签到 | 2 = 已截止
   */
  static async PreSignIn(activePrimaryId: string, classId: string, courseId: string, uid: number,
    cookies: string, ext: string = ''): Promise<number> {
    const url = ChaoXingApi.URL_PRE_SIGN.buildUrl({
      activePrimaryId: activePrimaryId,
      classId: classId,
      courseId: courseId,
      uid: uid
    }).toString();
    const response = await Http.postForm(url, `ext=${encodeURIComponent(ext)}`, cookies);
    hilog.debug(DOMAIN, TAG, 'PreSignIn request sent');
    for (let s = 0; s < 6; s++) {
      const slice = response.body.substring(s * 3000, (s + 1) * 3000).replace(/\s+/g, ' ');
      if (slice) {
        hilog.info(DOMAIN, TAG, `PreSign part${s}: ${slice}`);
      }
    }
    const encPositions: number[] = [];
    let searchFrom = 0;
    while (encPositions.length < 10) {
      const idx = response.body.indexOf('enc', searchFrom);
      if (idx < 0) {
        break;
      }
      encPositions.push(idx);
      searchFrom = idx + 3;
    }
    const contexts = encPositions.map(i =>
      response.body.substring(Math.max(0, i - 40), i + 60).replace(/\s+/g, ' '));
    hilog.info(DOMAIN, TAG, `PreSign enc contexts: ${JSON.stringify(contexts)}`);
    const encPatterns: RegExp[] = [
      /name="enc"[^>]*value="([^"]{8,})"/,
      /enc\s*=\s*['"]([A-Za-z0-9+/=_-]{10,})['"]/,
      /"enc"\s*:\s*"([^"]{8,})"/
    ];
    // 先失效本会话本活动的旧值：本次 preSign 未返回 enc 时，不应沿用上一次的残留
    const encCacheKey = Sign.buildEncCacheKey(activePrimaryId, cookies);
    Sign.preSignEncCache.delete(encCacheKey);
    for (const p of encPatterns) {
      const m = p.exec(response.body);
      if (m && m[1]) {
        Sign.cacheEnc(encCacheKey, m[1]);
        hilog.info(DOMAIN, TAG, `PreSign enc found: ${m[1]}`);
        break;
      }
    }
    if (response.code === 302 || response.body.includes(SIGN_NO_PERMISSION_MARKER)) {
      return -1;
    }
    // 对齐上游 1.20.2 终局：preSign 不再调 postAnalysis（方法与端点已删除）
    if (response.body.includes(SIGN_EXPIRED_MARKER)) {
      return 2;
    }
    if (response.body.includes(SIGN_TIME_MARKER)) {
      return 0;
    }
    // 对齐上游：仅明确判定"不在班级"才返回无权限，无法判定（null）视为可签到
    if (await CourseAndActivity.checkClassValid(cookies, classId) === false) {
      return -1;
    }
    return 1;
  }

  /**
   * 执行签到（对齐上游各 Signer 的参数构造，仅附加有值的可选参数）
   */
  static async DoSignInV2(cookies: string, commonQueryParams: CommonSignParams, userQueryParams: UserQueryObject,
    validate?: string): Promise<string> {
    const deviceCode = await Sign.generateDeviceCode();
    const commonParams: CommonSignParams = {
      activeId: commonQueryParams.activeId,
      latitude: commonQueryParams.latitude,
      longitude: commonQueryParams.longitude,
      address: commonQueryParams.address
    };
    if (commonQueryParams.enc) {
      commonParams.enc = commonQueryParams.enc;
    }
    if (commonQueryParams.objectId) {
      commonParams.objectId = commonQueryParams.objectId;
    }
    if (commonQueryParams.signCode) {
      commonParams.signCode = commonQueryParams.signCode;
    }
    if (commonQueryParams.location) {
      commonParams.location = commonQueryParams.location;
    }
    if (commonQueryParams.currentFaceId && commonQueryParams.faceEnc) {
      commonParams.currentFaceId = commonQueryParams.currentFaceId;
      commonParams.faceEnc = commonQueryParams.faceEnc;
      commonParams.courseId = commonQueryParams.courseId;
    }
    if (commonQueryParams.faceFailCode !== undefined) {
      commonParams.faceFailCode = commonQueryParams.faceFailCode;
    }
    if (commonQueryParams.faceFailConfirmed !== undefined) {
      commonParams.faceFailConfirmed = commonQueryParams.faceFailConfirmed;
    }
    let builder = ChaoXingApi.URL_SIGN.buildUrl(commonParams)
      .buildUrl(userQueryParams)
      .buildUrl({ deviceCode: deviceCode });
    if (commonParams.currentFaceId) {
      const faceParams: Record<string, string> = { 'ifCFP': '0' };
      if (commonQueryParams.faceCode) {
        faceParams['faceCode'] = commonQueryParams.faceCode;
      }
      if (commonParams.faceFailConfirmed === undefined) {
        faceParams['faceFailConfirmed'] = '0';
      }
      builder = builder.buildUrl(faceParams);
    }
    // 对齐上游终局：validate 恒发（null 也发空串）
    builder = builder.buildUrl({ 'validate': validate ? validate : '' });
    if (commonQueryParams.enc2) {
      builder = builder.buildUrl({ 'enc2': commonQueryParams.enc2 });
    }
    const requestUrl = builder.toString();
    hilog.info(DOMAIN, TAG, `DoSignInV2 request: ${requestUrl}`);
    const body = (await Http.get(requestUrl, cookies,
      { 'Origin': 'https://mobilelearn.chaoxing.com', 'X-Requested-With': 'XMLHttpRequest' })).body;
    hilog.info(DOMAIN, TAG, `DoSignInV2 response: ${body}`);
    return body;
  }

  /**
   * 签退
   */
  static async DoSignOut(cookies: string, signInId: number, signOutId: number): Promise<string> {
    const url = ChaoXingApi.URL_SIGN_OUT.buildUrl({
      'signInId': signInId,
      'signOutId': signOutId
    }).toString();
    return (await Http.get(url, cookies)).body;
  }

  /**
   * 获取签到详细信息（newsign/signDetail，含签退信息；4999 视为无签退归零）
   */
  static async GetSignInfo(cookies: string, activityId: string): Promise<SignInfoResult> {
    const url = ChaoXingApi.URL_GET_SIGN_INFO.buildUrl({ 'activeId': activityId }).toString();
    const jsonResult = await Http.getJson(url, cookies);
    const signOutPublishTimeStamp = (jsonResult?.['signOutPublishTimeStamp'] as number) ?? -1;
    return {
      signInId: (jsonResult?.['signInId'] as number) ?? 0,
      signOutId: (jsonResult?.['signOutId'] as number) ?? 0,
      signOutPublishTimeStamp: signOutPublishTimeStamp === NO_SIGN_OFF_EVENT ? 0 : signOutPublishTimeStamp
    };
  }

  /**
   * 获取活动完整详情（getPPTActiveInfo 的 data，含验证码/人脸/拍照/位置要求）
   */
  static async GetActiveDetail(cookies: string, activityId: string): Promise<SignDetailResult> {
    const url = ChaoXingApi.URL_IF_PHOTO.buildUrl({ 'activeId': activityId }).toString();
    const body = await Http.getJson(url, cookies);
    hilog.info(DOMAIN, TAG, `GetActiveDetail raw: ${JSON.stringify(body).substring(0, 800)}`);
    const data = (body?.['data'] ?? JSON.parse('{}')) as object;
    const signOutPublishTimeStamp = (data?.['signOutPublishTimeStamp'] as number) ?? -1;
    return {
      signInId: (data?.['signInId'] as number) ?? 0,
      signOutId: (data?.['signOutId'] as number) ?? 0,
      signOutPublishTimeStamp: signOutPublishTimeStamp === NO_SIGN_OFF_EVENT ? 0 : signOutPublishTimeStamp,
      ifNeedVCode: (data?.['ifNeedVCode'] as number) ?? 0,
      openCheckFaceFlag: (data?.['openCheckFaceFlag'] as number) ?? 0,
      ifphoto: (data?.['ifphoto'] as boolean) ?? false,
      locationLatitude: `${data?.['locationLatitude'] ?? ''}`,
      locationLongitude: `${data?.['locationLongitude'] ?? ''}`,
      locationRange: (data?.['locationRange'] as number) ?? 0,
      ifopenAddress: (data?.['ifopenAddress'] as number) ?? 0,
      ifrefreshewm: (data?.['ifrefreshewm'] as number) ?? 0,
      otherId: `${data?.['otherId'] ?? ''}`
    };
  }

  /**
   * 从签到页面 HTML 提取 enc（位置签到 LCR007 排查实验）
   */
  static async GetSignEnc(cookies: string, activityId: string): Promise<string> {
    try {
      const cacheKey = Sign.buildEncCacheKey(activityId, cookies);
      const cachedEnc = Sign.preSignEncCache.get(cacheKey);
      if (cachedEnc) {
        hilog.info(DOMAIN, TAG, `SignEnc from preSign: ${cachedEnc}`);
        return cachedEnc;
      }
      const url = ChaoXingApi.URL_SIGN_PAGE.buildUrl({ 'activeId': activityId }).toString();
      const response = await Http.get(url, cookies);
      hilog.info(DOMAIN, TAG, `SignPage head: ${response.body.substring(0, 600)}`);
      const patterns: RegExp[] = [
        /enc=['"]([0-9a-zA-Z]{8,})['"]/,
        /"enc"\s*:\s*"([^"]{8,})"/,
        /enc=([0-9a-fA-F]{16,})/
      ];
      for (const p of patterns) {
        const m = p.exec(response.body);
        if (m && m[1]) {
          hilog.info(DOMAIN, TAG, `SignEnc found: ${m[1]}`);
          Sign.cacheEnc(cacheKey, m[1]);
          return m[1];
        }
      }
      hilog.info(DOMAIN, TAG, 'SignEnc not found in page');
      return '';
    } catch (error) {
      hilog.error(DOMAIN, TAG, `GetSignEnc failed: ${(error as Error).message}`);
      return '';
    }
  }

  /**
   * 获取位置签到要求信息（getPPTActiveInfo 的 data）
   */
  static async GetLocationSignInfo(cookies: string, activityId: string): Promise<object> {
    try {
      const url = ChaoXingApi.URL_GET_LOCATION_SIGN_INFO.buildUrl({ 'activeId': activityId }).toString();
      const body = await Http.getJson(url, cookies);
      return body?.['data'] as object ?? JSON.parse('{}') as object;
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Get location sign info failed: ${error.message}`);
      return JSON.parse('{}') as object;
    }
  }

  /**
   * 检查手势/签到码是否正确
   */
  static async CheckSignCode(cookies: string, activityId: string, signCode: string): Promise<boolean> {
    try {
      const url = ChaoXingApi.URL_CHECK_SIGN_CODE.buildUrl({
        'activeId': activityId,
        'signCode': signCode
      }).toString();
      const jsonResult = await Http.getJson(url, cookies);
      return (jsonResult?.['result'] as number) === 1;
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Check sign code failed: ${error.message}`);
      return false;
    }
  }

  /**
   * 获取云盘上传 token
   */
  static async GetToken(cookies: string): Promise<string> {
    try {
      const jsonResult = await Http.getJson(ChaoXingApi.URL_GET_TOKEN, cookies);
      const token: string = jsonResult?.['_token'] as string;
      hilog.info(DOMAIN, TAG, `token obtained: ${token ? 'success' : 'failed'}`);
      return token;
    } catch (error) {
      const errorMsg = `GetToken failed: ${error instanceof Error ? error.message : String(error)}`;
      hilog.error(DOMAIN, TAG, errorMsg);
      return errorMsg;
    }
  }

  /**
   * 生成设备码（对齐上游 deviceCode：sha256(双UUID去-) 后 Base64(raw+raw)，88 字符）
   */
  static async generateDeviceCode(): Promise<string> {
    try {
      const uuidRaw =
        ChaoxingUtils.generateUUIDv4().replace(/-/g, '') + ChaoxingUtils.generateUUIDv4().replace(/-/g, '');
      const md = cryptoFramework.createMd('SHA256');
      await md.update({ data: new util.TextEncoder().encodeInto(uuidRaw) });
      const digest = await md.digest();
      const doubled = new Uint8Array(digest.data.length * 2);
      doubled.set(digest.data, 0);
      doubled.set(digest.data, digest.data.length);
      return new util.Base64Helper().encodeToStringSync(doubled);
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Generate device code failed: ${(error as Error).message}`);
      return ChaoxingUtils.generateUUIDv4();
    }
  }
}

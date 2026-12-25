import { image } from '@kit.ImageKit';
import http from '@ohos.net.http';
import { ChaoxingUtils } from './utils';
import { JSON, url } from '@kit.ArkTS';
import { ChaoXingApi } from './PublicAPI';
import { DatabaseManager, InsertUserResult } from './DataBase';
import { common, StartupTask } from '@kit.AbilityKit';
import { BusinessError, request } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import urlTools from './urlTools'
import CryptoJS from '@ohos/crypto-js';
import { Http } from './httpClient';

const TAG = 'LoginService';
const DOMAIN = 0x0001;

// 常量定义
const HTTP_TIMEOUT_MS = 60000; // 图片下载等长请求超时
const LOGIN_TIMEOUT_MS = 8000; // 登录超时：启动后台刷新不能长时间挂起
const ERROR_MAX_REDIRECTS = 'Number of redirects hit maximum amount';
const HTTP_SUCCESS_CODE = 200;
const USER_INFO_CACHE_TTL_MS = 300000; // 5 minutes cache TTL

export interface UserInfo {
  msg: string,
  uname: string,
  pic: string,
  uid: number,
  fid: string,
  puid:string,
  clientId: string,
  /** 学校名候选（来自 msg.schoolname 与 msg.unitConfigInfos），用于排行榜上报 */
  schoolNames: string[]
  /** 环信 IM 加密密码（来自 msg.accountInfo.imAccount.password），用于群聊获取签到 */
  imEncryptedPassword?: string
}

export interface LoginResult {
  ok: boolean
  message: string
  cookies?: string
  /** 账号密码错误等凭证问题，供深链导入区分"账密错误"与"已添加" */
  credentialError?: boolean
}

/** 深链导入结果：message 为面向用户的文案，成功时附带已写入的用户详情 */
export interface UrlImportResult {
  message: string
  success: boolean
  userName: string
  userPhone: string
  userUid: number
  userPic: string
}

// Cache entry interface for user info
interface UserInfoCacheEntry {
  data: UserInfo;
  timestamp: number;
}

// Simple in-memory cache for user info (uses hashed key for efficiency and security)
const userInfoCache: Map<string, UserInfoCacheEntry> = new Map();

/**
 * Generate a short hash key from cookies string for cache lookup
 * This is more efficient and secure than using the full cookies string
 */
function generateCacheKey(cookies: string): string {
  return CryptoJS.MD5(cookies).toString().substring(0, 16);
}

export class loginFunction {
  /**
   * Clear the user info cache
   */
  static clearUserInfoCache(): void {
    userInfoCache.clear();
    hilog.debug(DOMAIN, TAG, 'User info cache cleared');
  }

  /**
   * 登录学习通，获取set-cookie
   * @param {string} LoginString 需要加密的消息
   * @returns {Promise<string>} 求到的cookie,异常为空
   */
  static async LoginChaoXing(LoginString: string): Promise<LoginResult> {
    hilog.debug(DOMAIN, TAG, 'Attempting login');
    const httpRequest = http.createHttp();
    const url = ChaoXingApi.URL_LOGIN;
    const PostBody = LoginString;
    try {
      const result = await httpRequest.request(url, {
        method: http.RequestMethod.POST,
        extraData: PostBody,
        header: {
          'Content-Type': 'application/x-www-form-urlencoded; charset=UTF-8',
          'X-Requested-With': 'XMLHttpRequest'
        },
        connectTimeout: LOGIN_TIMEOUT_MS,
        readTimeout: LOGIN_TIMEOUT_MS,
      });
      // 处理响应
      if (result.responseCode === HTTP_SUCCESS_CODE) {
        const ResultBody = JSON.parse(result.result.toString()) as object;
        hilog.debug(DOMAIN, TAG, `Login response status: ${ResultBody?.['status']}`);
        if (ResultBody?.['status'] === true) {
          const set_cookies: string[] = result.header['set-cookie']
          hilog.info(DOMAIN, TAG, 'Login successful');
          return {
            ok: true,
            message: '登录成功',
            cookies: ChaoxingUtils.processSetCookieHeaders(set_cookies)
          };
        } else {
          hilog.error(DOMAIN, TAG, 'Login failed: Invalid username or password');
          return {
            ok: false,
            message: '账号或密码错误',
            credentialError: true
          };
        }
      } else {
        hilog.error(DOMAIN, TAG, `Login failed: Network error (${result.responseCode})`);
        return {
          ok: false,
          message: `网络错误(${result.responseCode})`
        };
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Login exception: ${error.message}`);
      if (error.message === ERROR_MAX_REDIRECTS) {
        return {
          ok: false,
          message: '服务器错误，请稍后重试'
        };
      }
      return {
        ok: false,
        message: '登录失败，请稍后重试'
      };
    } finally {
      // 无论成功或失败，都必须销毁请求对象
      httpRequest.destroy();
    }
  }

  /**
   * 获取用户的用户名和头像
   * @param {string} cookies 用户对应的cookie
   * @param {boolean} useCache 是否使用缓存，默认为true
   * @returns {Promise<UserInfo>} msg : 请求是否成功, uname: 用户名, pic: 头像url地址, uid: 用户uid, fid: 学校id
   */
  static async getUserInfo(cookies: string, useCache: boolean = true): Promise<UserInfo> {
    // Generate a hash-based cache key for efficiency and security
    const cacheKey = generateCacheKey(cookies);

    // Check cache first if caching is enabled
    if (useCache) {
      const cachedEntry = userInfoCache.get(cacheKey);
      if (cachedEntry && (Date.now() - cachedEntry.timestamp < USER_INFO_CACHE_TTL_MS)) {
        hilog.debug(DOMAIN, TAG, 'Returning cached user info');
        return cachedEntry.data;
      }
    }

    try {
      const result = await Http.get(ChaoXingApi.URL_GET_USER_INFO, cookies)
      if (result.code >= 300 || result.code < 200) {
        hilog.error(DOMAIN, TAG, `Get user info failed: Server error (${result.code})`);
        return {
          'msg': 'service error',
          'uname': '',
          'pic': '',
          'uid': 0,
          'fid': '',
          'puid':'',
          'clientId': '',
          'schoolNames': []
        }
      } else {
        const JsonResult = JSON.parse(result.body) as object;
        const Json = (JsonResult as object)?.['msg'] as object
        const uname: string = (Json as object)?.['name'] || ''
        const pic: string = (Json as object)?.['pic'] || ''
        const uid: number = (Json as object)?.['uid'] || 0
        const fid: string = (Json as object)?.['fid'] || ''
        // 接口实际返回数值型 puid，request 上传 data[].value 要求字符串，必须显式转换
        const puid: string = String((Json as object)?.['puid'] || '')
        const clientId: string = (Json as object)?.['clientId'] || ''
        const accountInfo = (Json as object)?.['accountInfo'] as object
        const imAccount = accountInfo?.['imAccount'] as object
        const imEncryptedPassword: string = imAccount?.['password'] || ''
        // 对齐上游 parseFidList：fid→schoolname + unitConfigInfos[].schoolname
        const schoolNames: string[] = []
        const addSchool = (name: string): void => {
          const trimmed = (name || '').trim() || '未知学校'
          if (schoolNames.indexOf(trimmed) < 0) {
            schoolNames.push(trimmed)
          }
        }
        const schoolname: string = (Json as object)?.['schoolname'] || ''
        if (fid) {
          addSchool(schoolname)
        }
        const unitInfo = (Json as object)?.['unitConfigInfos'] as object[]
        if (unitInfo instanceof Array) {
          for (const entry of unitInfo) {
            if (entry && entry['schoolname']) {
              addSchool(String(entry['schoolname']))
            }
          }
        }
        const userInfo: UserInfo = {
          'msg': (uname && pic) ? 'successful' : 'fetch error',
          'uname': uname,
          'pic': pic,
          'uid': uid,
          'fid': fid,
          'puid':puid,
          'clientId': clientId,
          'schoolNames': schoolNames,
          'imEncryptedPassword': imEncryptedPassword
        }

        // Cache the successful result using hashed key
        if (userInfo.msg === 'successful') {
          userInfoCache.set(cacheKey, {
            data: userInfo,
            timestamp: Date.now()
          });
          hilog.debug(DOMAIN, TAG, 'User info cached');
        }

        return userInfo;
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Get user info failed: ${error.message}`);
      return {
        'msg': 'service error',
        'uname': '',
        'pic': '',
        uid: 0,
        fid: '',
        puid:'',
        clientId: '',
        schoolNames: []
      }
    }
  }

  /**
   * 通过url添加其他用户
   * @param stringURL
   */
  static async LoginByURL(stringURL: string): Promise<UrlImportResult> {
    const fail = (message: string): UrlImportResult => ({
      message, success: false, userName: '', userPhone: '', userUid: 0, userPic: ''
    })
    if (!stringURL || stringURL.trim().length === 0) {
      hilog.error(DOMAIN, TAG, 'LoginByURL: Empty URL provided');
      return fail('请提供有效的URL')
    }

    try {
      let urlParse = urlTools.parseUrlParams(stringURL)
      let phone = urlParse['phone']
      let pwd = urlParse['pwd']

      if (!phone || !pwd) {
        hilog.error(DOMAIN, TAG, 'LoginByURL: Missing phone or password in URL');
        return fail('URL格式错误：缺少必需参数')
      }

      hilog.debug(DOMAIN, TAG, `Parsing login URL for phone: ${phone?.substring(0, 3)}***`);
      let AESPhone = ChaoxingUtils.encryptByAES(phone)
      let body = ChaoxingUtils.getLoginBody(AESPhone, pwd);
      const loginResult = await loginFunction.LoginChaoXing(body)

      if (!loginResult.ok || !loginResult.cookies) {
        hilog.error(DOMAIN, TAG, 'LoginByURL: Failed to get cookie');
        return fail(loginResult.credentialError ? '账密错误' : loginResult.message)
      }

      const cookie = loginResult.cookies
      let userInfo = await loginFunction.getUserInfo(cookie, false)

      if (userInfo.msg !== 'successful') {
        hilog.error(DOMAIN, TAG, 'LoginByURL: Failed to get user info');
        return fail('获取用户信息失败')
      }

      const dbManager = DatabaseManager.getInstance()
      const insertResult = await dbManager.insertUser({
        phone: phone,
        pwd: pwd,
        uid: userInfo.uid,
        cookies: cookie
      })

      switch (insertResult) {
        case InsertUserResult.Success:
          hilog.info(DOMAIN, TAG, 'User added successfully via URL');
          return {
            message: '添加成功', success: true,
            userName: userInfo.uname, userPhone: phone, userUid: userInfo.uid, userPic: userInfo.pic
          }
        case InsertUserResult.PhoneExists:
          return fail('已添加')
        default:
          hilog.error(DOMAIN, TAG, `Failed to add user via URL. code=${insertResult}`);
          return fail('添加失败，请稍后重试')
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Login by URL failed: ${error.message}`);
      return fail('请使用正确的url')
    }
  }

  /**
   * 获取图片数据
   * @param {string} url 头像url
   * @returns {Promise<image.PixelMap>} 头像数据
   * */
  static async GetPic(url: string): Promise<image.PixelMap | null> {
    const httpRequest = http.createHttp();
    try {
      const result = await httpRequest.request(url, {
        method: http.RequestMethod.GET,
        header: { 'User-Agent':ChaoXingApi.UA },
        readTimeout: HTTP_TIMEOUT_MS,
        connectTimeout: HTTP_TIMEOUT_MS
      })

      if (result.responseCode === HTTP_SUCCESS_CODE) {
        const RawData = result.result as ArrayBuffer

        // 创建图像源
        let imageSource = image.createImageSource(RawData);
        // 创建PixelMap
        let pixelMap: image.PixelMap = await imageSource.createPixelMap();
        return pixelMap
      } else {
        hilog.error(DOMAIN, TAG, `Failed to fetch image: ${result.responseCode}`);
        return null
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Error fetching image: ${error.message}`);
      return null
    }
    finally {
      httpRequest.destroy()
    }
  }
}

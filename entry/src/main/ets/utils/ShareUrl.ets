const ANDROID_SHARE_BASE = 'http://cdn.aquamarine5.fun/'
const HARMONY_SHARE_BASE = 'https://cx.ascii58.dpdns.org/'

/** 分享链接的目标平台：安卓端用上游 CDN，鸿蒙端用会跳 cxsignhmos://import 的下载站 */
export type SharePlatform = 'android' | 'harmony'

export class ShareUrl {
  static build(platform: SharePlatform, phone: string, pwd: string, name: string): string {
    const base = platform === 'harmony' ? HARMONY_SHARE_BASE : ANDROID_SHARE_BASE
    return `${base}?phone=${phone}&pwd=${encodeURIComponent(pwd)}&name=${encodeURIComponent(name)}`
  }
}

export default ShareUrl

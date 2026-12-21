import { hilog } from '@kit.PerformanceAnalysisKit';
import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { Http } from './httpClient';
import { DatabaseManager } from './DataBase';
import { loginFunction, UserInfo } from './Login';
import { ChaoxingUtils } from './utils';
import {
  SETTINGS_PREF_NAME,
  PREF_LB_SYNC_ENABLED,
  PREF_LB_DISPLAY_NAME,
  PREF_LB_HIDE_SCHOOL,
  PREF_LB_UUID,
  PREF_LB_LAST_UPLOAD_DATE,
  PREF_LB_LAST_UPLOAD_MS
} from './settingsKeys';

const TAG = 'LeaderboardReporter';
const DOMAIN = 0x0010;

const WORKER_URL = 'https://crash.ascii58.dpdns.org';
/** 与 Worker 环境变量 LB_TOKEN 一致的共享口令 */
const LB_TOKEN = '549200ccc8254e17bf4d9e126b211f811b619f3e7d3542c6854868f28fa55d25';

/** 每日聚合上报负载：只有匿名 uuid、展示名、学校与分类计数，不含真实 uid/姓名/活动信息 */
export interface LeaderboardPayload {
  uuid: string
  name: string
  school_name: string
  latest_date: string
  other_sign: number
  photo_sign: number
  gesture_sign: number
  click_sign: number
  location_sign: number
  qrcode_sign: number
  password_sign: number
  total_sign_count: number
}

export interface SyncOutcome {
  total: number
  synced: number
  failed: number
  skipped: number
}

/** 榜单条目：对齐上游展示字段（展示名 + 学校 + 总签到次数/代签次数 + 分类次数） */
export interface LeaderboardEntry {
  uuid: string
  name: string
  school_name: string
  total_sign_count: number
  other_sign: number
  photo_sign: number
  gesture_sign: number
  click_sign: number
  location_sign: number
  qrcode_sign: number
  password_sign: number
  latest_date: string
  updated_at: number
}

interface LeaderboardResponse {
  ok: boolean
  list: LeaderboardEntry[]
  error?: string
}

/** 一条记录的分类计数槽位 */
class SignCounts {
  other: number = 0
  photo: number = 0
  gesture: number = 0
  click: number = 0
  location: number = 0
  qrcode: number = 0
  password: number = 0

  total(): number {
    return this.other + this.photo + this.gesture + this.click + this.location + this.qrcode + this.password;
  }
}

const SCHOOL_HIDDEN_PLACEHOLDER = '已隐藏';

function dateString(ms: number): string {
  const d = new Date(ms);
  const y = d.getFullYear();
  const m = `${d.getMonth() + 1}`.padStart(2, '0');
  const day = `${d.getDate()}`.padStart(2, '0');
  return `${y}-${m}-${day}`;
}

/**
 * 排行榜数据上报：
 * 只上报主用户，且只上报每日聚合后的匿名画像（uuid + 展示名 + 学校 + 分类计数）；
 * 详细签到记录始终只留在本地 SignRecord 表，不上传活动 id / 名称 / 真实昵称 / 真实 uid。
 */
export class LeaderboardReporter {
  // 防重入：冷启动与回前台可能先后触发，同一时刻只跑一轮同步
  private static syncing: boolean = false;

  /**
   * 每天第一次打开应用时自动上传（设置「云端同步」开启时）
   * 按自然日去重：当天成功上传过则跳过；失败不写日期，下次打开重试
   */
  static async autoSyncNewRecords(context: common.UIAbilityContext): Promise<void> {
    try {
      const outcome = await LeaderboardReporter.runExclusive(context, false);
      hilog.info(DOMAIN, TAG, 'Auto sync: %{public}d/%{public}d, failed %{public}d, skipped %{public}d',
        outcome.synced, outcome.total, outcome.failed, outcome.skipped);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'Auto sync failed: %{public}s', (e as Error).message);
    }
  }

  /** 手动同步（签到统计页）：忽略当天已上传的限制，强制重算并覆盖画像 */
  static async syncHistoryToCloud(context: common.UIAbilityContext): Promise<SyncOutcome> {
    return LeaderboardReporter.runExclusive(context, true);
  }

  /** 手动与启动自动上传共用同一互斥锁，避免并发双写 */
  private static async runExclusive(context: common.UIAbilityContext, force: boolean): Promise<SyncOutcome> {
    if (LeaderboardReporter.syncing) {
      return { total: 1, synced: 0, failed: 0, skipped: 1 };
    }
    LeaderboardReporter.syncing = true;
    try {
      return await LeaderboardReporter.syncToCloud(context, force);
    } finally {
      LeaderboardReporter.syncing = false;
    }
  }

  private static async syncToCloud(context: common.UIAbilityContext, force: boolean): Promise<SyncOutcome> {
    const outcome: SyncOutcome = { total: 1, synced: 0, failed: 0, skipped: 0 };
    const pref = await preferences.getPreferences(context, SETTINGS_PREF_NAME);

    // 默认关闭：只有用户在设置页显式开启后才上报
    if (await pref.get(PREF_LB_SYNC_ENABLED, false) !== true) {
      outcome.skipped = 1;
      return outcome;
    }

    const today = dateString(Date.now());
    if (!force && await pref.get(PREF_LB_LAST_UPLOAD_DATE, '') === today) {
      outcome.skipped = 1;
      return outcome;
    }

    const db = DatabaseManager.getInstance();
    const hostUsers = await db.getAllUsers(true);
    if (hostUsers.length === 0) {
      outcome.skipped = 1;
      return outcome;
    }
    const host = hostUsers[0];

    // 稳定匿名 uuid：只生成一次并持久化，与真实 uid 无关
    let uuid = await pref.get(PREF_LB_UUID, '') as string;
    if (uuid === '') {
      uuid = ChaoxingUtils.generateUUIDv4();
      await pref.put(PREF_LB_UUID, uuid);
      await pref.flush();
    }

    // 展示名：用户自定义名优先，否则用手机号后两位生成（上游默认 ****XX 用户）
    let name = await pref.get(PREF_LB_DISPLAY_NAME, '') as string;
    if (name.trim() === '') {
      const tail = host.phone.length >= 2 ? host.phone.slice(-2) : '**';
      name = `****${tail} 用户`;
    }

    const hostInfo = await loginFunction.getUserInfo(host.cookies);
    const hostUname = hostInfo.uname;
    // 主用户信息拉取失败时中止上传：否则记录全部过滤为 0 却会写入“今日已上传”，把榜单数据清零并锁死重传
    if (hostInfo.msg !== 'successful' || hostUname.trim() === '') {
      hilog.warn(DOMAIN, TAG, 'Skip upload: host user info unavailable (%{public}s)', hostInfo.msg);
      outcome.failed = 1;
      return outcome;
    }
    const hostUid = hostInfo.puid ? hostInfo.puid : host.uid.toString();

    // 学校名：隐藏时使用固定占位文案，绝不携带真实学校名
    let schoolName = LeaderboardReporter.resolveSchoolName(hostInfo);
    if (await pref.get(PREF_LB_HIDE_SCHOOL, false) === true) {
      schoolName = SCHOOL_HIDDEN_PLACEHOLDER;
    }

    // 只统计主用户的成功签到（SQL 聚合，不再拉全量记录进内存）
    const counts = new SignCounts();
    const countRows = await db.getLeaderboardSignCounts(hostUid, hostUname);
    for (const row of countRows) {
      LeaderboardReporter.addSign(counts, row.signType, row.subtype, row.count);
    }

    const payload: LeaderboardPayload = {
      uuid: uuid,
      name: name.slice(0, 32),
      school_name: schoolName,
      latest_date: today,
      other_sign: counts.other,
      photo_sign: counts.photo,
      gesture_sign: counts.gesture,
      click_sign: counts.click,
      location_sign: counts.location,
      qrcode_sign: counts.qrcode,
      password_sign: counts.password,
      total_sign_count: counts.total()
    };

    try {
      const ok = await LeaderboardReporter.send(payload);
      if (ok) {
        outcome.synced = 1;
        await pref.put(PREF_LB_LAST_UPLOAD_DATE, today);
        await pref.put(PREF_LB_LAST_UPLOAD_MS, Date.now());
        await pref.flush();
      } else {
        outcome.failed = 1;
      }
    } catch (e) {
      outcome.failed = 1;
      hilog.error(DOMAIN, TAG, 'Upload failed: %{public}s', (e as Error).message);
    }
    return outcome;
  }

  /** 把一条成功签到按类型计入聚合槽位（0=点击/拍照，2=二维码，3=手势，4=位置，5=签到码，其余=其他） */
  private static addSign(counts: SignCounts, signType: string, subtype: string, count: number): void {
    switch (signType) {
      case '0':
        if (subtype === 'photo') {
          counts.photo += count;
        } else {
          counts.click += count;
        }
        break;
      case '2':
        counts.qrcode += count;
        break;
      case '3':
        counts.gesture += count;
        break;
      case '4':
        counts.location += count;
        break;
      case '5':
        counts.password += count;
        break;
      default:
        counts.other += count;
        break;
    }
  }

  /** 学校名候选里取最短的一个（对齐上游展示逻辑） */
  private static resolveSchoolName(info: UserInfo): string {
    let best = '';
    for (const candidate of info.schoolNames) {
      if (candidate.trim() === '') {
        continue;
      }
      if (best === '' || candidate.length < best.length) {
        best = candidate;
      }
    }
    return best === '' ? '未知学校' : best;
  }

  private static async send(payload: LeaderboardPayload): Promise<boolean> {
    const response = await Http.postJson(`${WORKER_URL}/report`, payload, { 'x-lb-token': LB_TOKEN });
    if (response.code === 200) {
      try {
        const data = JSON.parse(response.body) as LeaderboardResponse;
        if (data.ok === true) {
          hilog.info(DOMAIN, TAG, 'Aggregate uploaded: %{public}s', payload.uuid);
          return true;
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'Report response parse failed: %{public}s', (e as Error).message);
      }
      hilog.error(DOMAIN, TAG, 'Report rejected: HTTP 200 but body ok != true');
      return false;
    }
    hilog.error(DOMAIN, TAG, 'Report rejected: HTTP %{public}d', response.code);
    return false;
  }

  /** 拉取云端排行榜（公开只读，无需 token）；失败抛错，由调用方决定 UI 提示 */
  static async fetchLeaderboard(limit: number): Promise<LeaderboardEntry[]> {
    const response = await Http.get(`${WORKER_URL}/leaderboard?limit=${limit}`);
    if (response.code !== 200) {
      throw new Error(`HTTP ${response.code}`);
    }
    const data = JSON.parse(response.body) as LeaderboardResponse;
    if (!data.ok) {
      throw new Error(data.error ?? 'unknown error');
    }
    return data.list;
  }
}

import CryptoJS from '@ohos/crypto-js';
import { JSON, util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Http } from './httpClient';
import { ChaoXingApi } from './PublicAPI';
import { ActivityInfo, SignType } from '../pages/ActivityListPage';

const TAG = 'ImHelper';
const DOMAIN = 0x0018;

const URL_EASEMOB_IM_TOKEN = 'https://a1-vip6.easemob.com/cx-dev/cxstudy/token';
const URL_EASEMOB_IM_JOINED_GROUPS =
  'https://a1-vip6.easemob.com/cx-dev/cxstudy/users/%s/joined_chatgroups?detail=true&version=v3&pagenum=1&pagesize=200';
const URL_MESSAGE_ROAMING = 'https://a1-vip6.easecdn.com/cx-dev/cxstudy/users/%s/messageroaming';
const USER_AGENT_EASEMOB = 'Easemob-SDK(Android) 4.9.0.1';
const IM_ENCRYPTED_KEY = 'SL2(M/eD';

export interface ImConfig {
  accessToken: string;
  username: string;
}

export interface ImGroup {
  id: string;
  name: string;
}

export interface GroupSignActivity {
  activityInfo: ActivityInfo;
  title: string;
  courseName: string;
  startTimeTitle: string;
  activeTypeName: string;
  isUnsupportedLegacySign: boolean;
  messageTimestamp: number;
}

interface TokenRequest {
  grant_type: string;
  password: string;
  username: string;
}

interface RoamingRequest {
  end: string;
  queue: string;
  start: string;
}

interface ProtobufField {
  number: number;
  wireType: number;
  varint: number;
  bytes: Uint8Array;
}

function requireOk(code: number, body: string, label: string): object {
  if (code < 200 || code >= 300) {
    throw new Error(`${label}失败(${code}): ${body.substring(0, 200)}`);
  }
  return JSON.parse(body) as object;
}

function str(obj: object | null | undefined, key: string): string {
  if (!obj) {
    return '';
  }
  const value = (obj as Record<string, object>)?.[key];
  return typeof value === 'string' ? value : '';
}

function num(obj: object | null | undefined, key: string): number {
  if (!obj) {
    return 0;
  }
  const value = (obj as Record<string, object>)?.[key];
  return typeof value === 'number' ? value : 0;
}

function child(obj: object | null | undefined, key: string): object | null {
  if (!obj) {
    return null;
  }
  const value = (obj as Record<string, object>)?.[key];
  return value && typeof value === 'object' ? value as object : null;
}

function array(obj: object | null | undefined, key: string): object[] {
  const value = child(obj, key);
  return value instanceof Array ? value as object[] : [];
}

/** 对齐上游 resolveImPassword：长度>=16 才尝试 DES/ECB/PKCS5Padding 解密，失败回退原文 */
export function resolveImPassword(encrypted: string): string {
  if (encrypted.length < 16) {
    return encrypted;
  }
  try {
    const params = CryptoJS.lib.CipherParams.create({
      ciphertext: CryptoJS.enc.Hex.parse(encrypted)
    });
    const decrypted = CryptoJS.DES.decrypt(params, CryptoJS.enc.Utf8.parse(IM_ENCRYPTED_KEY), {
      mode: CryptoJS.mode.ECB,
      padding: CryptoJS.pad.Pkcs7
    });
    return decrypted.toString(CryptoJS.enc.Utf8);
  } catch (e) {
    hilog.warn(DOMAIN, TAG, `DES decrypt failed, use raw password: ${(e as Error).message}`);
    return encrypted;
  }
}

export async function getEasemobConfig(uid: number, imEncryptedPassword: string): Promise<ImConfig> {
  const headers: Record<string, string> = {
    'Content-Type': 'application/x-www-form-urlencoded',
    'User-Agent': USER_AGENT_EASEMOB
  };
  const body: TokenRequest = {
    grant_type: 'password',
    password: resolveImPassword(imEncryptedPassword),
    username: String(uid)
  };
  const response = await Http.postJson(URL_EASEMOB_IM_TOKEN, body, headers);
  const json = requireOk(response.code, response.body, '获取 IM 配置');
  const accessToken = str(json, 'access_token');
  const username = str(child(json, 'user'), 'username');
  if (!accessToken || !username) {
    throw new Error('IM 配置响应缺少 access_token 或 username');
  }
  return { accessToken: accessToken, username: username };
}

export async function getEasemobIMGroups(config: ImConfig): Promise<ImGroup[]> {
  const url = URL_EASEMOB_IM_JOINED_GROUPS.replace('%s', config.username);
  const headers: Record<string, string> = {
    'Authorization': `Bearer ${config.accessToken}`,
    'User-Agent': USER_AGENT_EASEMOB
  };
  const response = await Http.get(url, undefined, headers);
  const json = requireOk(response.code, response.body, '获取群聊列表');
  const groups: ImGroup[] = [];
  for (const item of array(json, 'data')) {
    const courseInfo = child(child(item, 'description'), 'courseInfo');
    const name = str(item, 'name') || str(courseInfo, 'coursename');
    const id = str(item, 'id');
    if (id && name) {
      groups.push({ id: id, name: name });
    }
  }
  return groups;
}

function readVarint(bytes: Uint8Array, start: number): [number, number] {
  let result = 0;
  let shift = 0;
  let pos = start;
  while (pos < bytes.length && shift < 64) {
    const b = bytes[pos];
    pos++;
    result += (b & 0x7f) * Math.pow(2, shift);
    if ((b & 0x80) === 0) {
      return [result, pos];
    }
    shift += 7;
  }
  throw new Error('protobuf varint 解析失败');
}

function decodeFields(bytes: Uint8Array): ProtobufField[] {
  const fields: ProtobufField[] = [];
  let pos = 0;
  while (pos < bytes.length) {
    const header = readVarint(bytes, pos);
    pos = header[1];
    const fieldNumber = Math.floor(header[0] / 8);
    const wireType = header[0] % 8;
    if (wireType === 0) {
      const value = readVarint(bytes, pos);
      pos = value[1];
      fields.push({ number: fieldNumber, wireType: wireType, varint: value[0], bytes: new Uint8Array(0) });
    } else if (wireType === 2) {
      const length = readVarint(bytes, pos);
      pos = length[1];
      const end = pos + length[0];
      if (end > bytes.length) {
        throw new Error('protobuf length 越界');
      }
      fields.push({ number: fieldNumber, wireType: wireType, varint: 0, bytes: bytes.subarray(pos, end) });
      pos = end;
    } else if (wireType === 1) {
      pos += 8;
    } else if (wireType === 5) {
      pos += 4;
    } else {
      throw new Error(`不支持的 protobuf wireType: ${wireType}`);
    }
  }
  return fields;
}

function utf8(bytes: Uint8Array): string {
  return util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeWithStream(bytes, { stream: false });
}

function parseAttachment(raw: string): GroupSignActivity | null {
  let attach: object;
  try {
    attach = JSON.parse(raw) as object;
  } catch (e) {
    return null;
  }
  if (num(attach, 'attachmentType') !== 15) {
    return null;
  }
  const signInfo = child(attach, 'att_chat_course');
  if (!signInfo) {
    return null;
  }
  const atype = num(signInfo, 'atype');
  const activeId = num(signInfo, 'aid');
  if (activeId === 0 || (atype !== 2 && atype !== 74)) {
    return null;
  }
  const courseInfo = child(signInfo, 'courseInfo');
  return {
    activityInfo: {
      ActivityId: String(activeId),
      CourseId: String(num(courseInfo, 'courseid')),
      ClassId: String(num(courseInfo, 'classid')),
      signType: SignType.NORMAL,
      ext: '',
      ActivityName: str(signInfo, 'title')
    },
    title: str(signInfo, 'title'),
    courseName: str(courseInfo, 'coursename'),
    startTimeTitle: str(signInfo, 'subTitle'),
    activeTypeName: str(signInfo, 'atypeName'),
    isUnsupportedLegacySign: courseInfo === null,
    messageTimestamp: 0
  };
}

function parseMessageBody(bodyBytes: Uint8Array, timestamp: number): GroupSignActivity | null {
  for (const field of decodeFields(bodyBytes)) {
    if (field.number !== 5 || field.wireType !== 2) {
      continue;
    }
    let key = '';
    let stringValue = '';
    for (const kv of decodeFields(field.bytes)) {
      if (kv.number === 1 && kv.wireType === 2) {
        key = utf8(kv.bytes);
      } else if (kv.number === 6 && kv.wireType === 2) {
        stringValue = utf8(kv.bytes);
      }
    }
    if (key === 'attachment' && stringValue) {
      const activity = parseAttachment(stringValue);
      if (activity) {
        activity.messageTimestamp = timestamp;
        return activity;
      }
    }
  }
  return null;
}

const START_TIME_TITLE_PATTERN = /(?:(\d{2,4})-)?(\d{1,2})-(\d{1,2}) (\d{1,2}):(\d{1,2})/;

function startTimeTitleKey(title: string): number[] | null {
  const match = title.match(START_TIME_TITLE_PATTERN);
  if (!match) {
    return null;
  }
  const year = match[1] ? Number(match[1]) : Number.MIN_SAFE_INTEGER;
  return [year, Number(match[2]), Number(match[3]), Number(match[4]), Number(match[5])];
}

function compareActivities(a: GroupSignActivity, b: GroupSignActivity): number {
  const ka = startTimeTitleKey(a.startTimeTitle);
  const kb = startTimeTitleKey(b.startTimeTitle);
  if (!ka || !kb) {
    return ka ? -1 : (kb ? 1 : a.startTimeTitle.localeCompare(b.startTimeTitle));
  }
  for (let i = 0; i < ka.length; i++) {
    if (ka[i] !== kb[i]) {
      return ka[i] - kb[i];
    }
  }
  return a.startTimeTitle.localeCompare(b.startTimeTitle);
}

function signTypeFromOtherId(otherId: number): SignType | null {
  if (otherId === 0) { return SignType.NORMAL; }
  if (otherId === 2) { return SignType.QRCODE; }
  if (otherId === 3) { return SignType.GESTURE; }
  if (otherId === 4) { return SignType.LOCATION; }
  if (otherId === 5) { return SignType.PASSWORD; }
  return null;
}

function signTypeFromName(name: string): SignType | null {
  if (name === '密码签到') { return SignType.PASSWORD; }
  if (name === '位置签到') { return SignType.LOCATION; }
  if (name === '二维码签到') { return SignType.QRCODE; }
  if (name === '拍照签到') { return SignType.NORMAL; }
  if (name === '手势签到') { return SignType.GESTURE; }
  return null;
}

async function resolveActivity(activity: GroupSignActivity, cookies: string): Promise<GroupSignActivity> {
  const named = signTypeFromName(activity.activeTypeName);
  if (named && !activity.isUnsupportedLegacySign) {
    activity.activityInfo.signType = named;
    return activity;
  }
  const url = ChaoXingApi.URL_IF_PHOTO.buildUrl({ activeId: activity.activityInfo.ActivityId }).toString();
  const response = await Http.get(url, cookies);
  const json = requireOk(response.code, response.body, '获取签到活动详情');
  const data = child(json, 'data');
  const signType = signTypeFromOtherId(num(data, 'otherId'));
  if (signType) {
    activity.activityInfo.signType = signType;
  }
  if (activity.isUnsupportedLegacySign && data) {
    activity.activityInfo.ClassId = String(num(data, 'clazzid'));
    activity.activityInfo.CourseId = String(num(data, 'courseId'));
  }
  return activity;
}

async function fetchGroupActivities(config: ImConfig, groupId: string, cookies: string): Promise<GroupSignActivity[]> {
  const url = URL_MESSAGE_ROAMING.replace('%s', config.username);
  const headers: Record<string, string> = {
    'Authorization': `Bearer ${config.accessToken}`,
    'Content-Type': 'text/plain;charset=UTF-8',
    'User-Agent': USER_AGENT_EASEMOB
  };
  const body: RoamingRequest = {
    end: '-1',
    queue: `${groupId}@conference.easemob.com`,
    start: '-1'
  };
  const response = await Http.postJson(url, body, headers);
  const json = requireOk(response.code, response.body, '获取群聊消息');
  const messages = array(child(json, 'data'), 'msgs');
  const base64 = new util.Base64Helper();
  const activities: GroupSignActivity[] = [];
  for (const msgObj of messages) {
    let metaBytes: Uint8Array;
    try {
      metaBytes = base64.decodeSync(str(msgObj, 'msg'));
    } catch (e) {
      continue;
    }
    let timestamp = 0;
    let bodyBytes: Uint8Array | null = null;
    for (const field of decodeFields(metaBytes)) {
      if (field.number === 4 && field.wireType === 0) {
        timestamp = field.varint;
      } else if (field.number === 6 && field.wireType === 2) {
        bodyBytes = field.bytes;
      }
    }
    if (!bodyBytes) {
      continue;
    }
    const activity = parseMessageBody(bodyBytes, timestamp);
    if (activity) {
      activities.push(activity);
    }
  }
  return activities;
}

/** 拉取所有群聊的签到提醒消息，按 activeId 去重并按开始时间排序 */
export async function fetchGroupSignActivities(config: ImConfig, groups: ImGroup[],
  cookies: string): Promise<GroupSignActivity[]> {
  const byId: Map<string, GroupSignActivity> = new Map();
  for (const group of groups) {
    let activities: GroupSignActivity[];
    try {
      activities = await fetchGroupActivities(config, group.id, cookies);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `获取群 ${group.id} 消息失败: ${(e as Error).message}`);
      continue;
    }
    for (const activity of activities) {
      byId.set(activity.activityInfo.ActivityId, activity);
    }
  }
  const resolved: GroupSignActivity[] = [];
  for (const activity of byId.values()) {
    try {
      resolved.push(await resolveActivity(activity, cookies));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `解析签到类型失败: ${(e as Error).message}`);
      resolved.push(activity);
    }
  }
  return resolved.sort(compareActivities);
}
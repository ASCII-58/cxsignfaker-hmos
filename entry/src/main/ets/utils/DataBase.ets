import relationalStore from '@ohos.data.relationalStore';
import common from '@ohos.app.ability.common';
import { BusinessError } from '@ohos.base';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { preferences } from '@kit.ArkData';

/** 主用户存储记录（存于 preferences，不再占用数据库表） */
interface HostUserRecord {
  phone: string;
  pwd: string;
  cookies: string;
  uid: number;
}

interface UserData {
  phone: string;
  pwd: string;
  cookies: string;
  uid: number
}

/** insertUser 结果码：用具名枚举替代散落的魔数，调用方无需记忆 -1/-2 的含义 */
enum InsertUserResult {
  Success = 1,
  PhoneExists = -1,
  HostExists = -2,
  Failed = 0
}

export interface UserDataAndId {
  id: number
  phone: string;
  pwd: string;
  cookies: string;
  uid: number
  /** 是否来自 HostUser 表；所有按用户落库的写操作都必须用它判断表，不能用 id === 0 */
  isHost: boolean
}

/**
 * 可更新的用户数据接口
 */
interface UpdateUserData {
  phone?: string;
  pwd?: string;
  cookies?: string;
  uid?: number;
}

/**
 * 收藏的位置（行记录，含自增 id）
 * latitude/longitude 为签到提交用的 BD-09 坐标字符串，选用时可直接赋给签到参数
 */
export interface SavedLocation {
  id: number
  note: string
  latitude: string
  longitude: string
  address: string
}

interface SavedLocationData {
  note: string
  latitude: string
  longitude: string
  address: string
}

interface UpdateSavedLocation {
  note?: string
  latitude?: string
  longitude?: string
  address?: string
}

interface ExportUserEntry {
  phone: string;
  uid: number;
  /** v1 全量备份才包含；v2 脱敏备份不导出凭据 */
  pwd?: string;
  cookies?: string;
}

interface ExportSignRecordEntry {
  uname: string;
  activityId: string;
  activityName: string;
  signType: string;
  action: string;
  kind: string;
  message: string;
  createTime: number;
  uid: string;
  isHost: boolean;
  subtype: string;
}

interface ExportData {
  version: number;
  exportedAt: string;
  HostUser: ExportUserEntry[];
  OtherUser: ExportUserEntry[];
  SavedLocation?: SavedLocationData[];
  SignRecord?: ExportSignRecordEntry[];
}

interface ImportResult {
  success: boolean;
  message: string;
}

/**
 * 待写入的签到统计记录（SignRecord 表）
 * action: 'sign' = 签到尝试 | 'signout' = 签退尝试
 * kind: 对齐 parseSignResult 的结果类型（success/already/error/...）
 */
export interface SignRecordData {
  uname: string
  activityId: string
  activityName: string
  signType: string
  action: string
  kind: string
  message: string
  /** 学习通 puid（主用户身份稳定标识；旧记录为空串） */
  uid?: string
  /** 是否主用户记录 */
  isHost?: boolean
  /** 签到子类型：photo = 拍照签到，其余为空 */
  subtype?: string
}

/** 签到统计记录（含自增 id 与落库时间戳，毫秒） */
export interface SignRecord {
  id: number
  uname: string
  activityId: string
  activityName: string
  signType: string
  action: string
  kind: string
  message: string
  createTime: number
  uid: string
  isHost: boolean
  subtype: string
}

/** 排行榜 SQL 聚合行：按 signType + subtype 分组 */
export interface SignCountRow {
  signType: string
  subtype: string
  count: number
}

const SIGN_RECORD_MAX_ROWS = 5000
const SIGN_RECORD_MESSAGE_MAX_LEN = 500
const HOST_PREF_NAME = 'host_user_store'
const HOST_PREF_KEY = 'host_user'

/** 签到统计汇总（sign* 字段仅统计 action='sign' 的记录） */
export interface SignStats {
  signTotal: number
  signSuccess: number
  signAlready: number
  signFailed: number
  signOutSuccess: number
  typeCounts: SignTypeCount[]
}

/** 按签到类型（SignType 字符串值）的次数分布 */
export interface SignTypeCount {
  signType: string
  count: number
}

class DatabaseManager {
  private static instance: DatabaseManager | null = null;
  private rdbStore: relationalStore.RdbStore | null = null;
  private hostPref: preferences.Preferences | null = null;

  private constructor() {
  }

  public static getInstance(): DatabaseManager {
    if (DatabaseManager.instance === null) {
      DatabaseManager.instance = new DatabaseManager();
    }
    return DatabaseManager.instance;
  }

  public isInitialized(): boolean {
    return this.rdbStore !== null;
  }

  async init(context: common.UIAbilityContext): Promise<void> {
    if (this.rdbStore !== null) {
      return;
    }
    const STORE_CONFIG: relationalStore.StoreConfig = {
      name: 'data.db',
      securityLevel: relationalStore.SecurityLevel.S1
    };

    try {
      this.rdbStore = await relationalStore.getRdbStore(context, STORE_CONFIG);
      this.hostPref = await preferences.getPreferences(context, HOST_PREF_NAME);
      await this.createTables();
      await this.migrateHostUserFromDb();
    } catch (err) {
      const error = err as BusinessError;
      console.error(`Failed to get RdbStore. Code: ${error.code}, Message: ${error.message}`);
      this.rdbStore = null;
      this.hostPref = null;
      throw new Error(`Failed to init database: ${error.message ?? String(err)}`);
    }
  }

  /** 读取主用户（preferences 存储，对外固定 id=0） */
  private async readHostUser(): Promise<UserDataAndId | null> {
    if (!this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }
    const raw = await this.hostPref.get(HOST_PREF_KEY, '') as string;
    if (!raw) {
      return null;
    }
    try {
      const host = JSON.parse(raw) as HostUserRecord;
      if (!host || !host.phone) {
        return null;
      }
      return {
        id: 0,
        phone: host.phone,
        pwd: host.pwd ?? '',
        cookies: host.cookies ?? '',
        uid: host.uid ?? 0,
        isHost: true
      };
    } catch (e) {
      hilog.error(0x0000, 'DB', `Failed to parse host user: ${(e as Error).message}`);
      return null;
    }
  }

  private async writeHostUser(user: HostUserRecord): Promise<void> {
    if (!this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }
    await this.hostPref.put(HOST_PREF_KEY, JSON.stringify(user));
    await this.hostPref.flush();
  }

  private async eraseHostUser(): Promise<boolean> {
    if (!this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }
    const exists = (await this.readHostUser()) !== null;
    await this.hostPref.delete(HOST_PREF_KEY);
    await this.hostPref.flush();
    return exists;
  }

  /** 老版本 HostUser 表迁移到 preferences，随后删除旧表，保证数据库只保留 OtherUser */
  private async migrateHostUserFromDb(): Promise<void> {
    if (!this.rdbStore || !this.hostPref) {
      return;
    }
    try {
      const tableSet = await this.rdbStore.querySql(
        "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'HostUser'");
      const hasLegacyTable = tableSet.rowCount > 0;
      tableSet.close();
      if (!hasLegacyTable) {
        return;
      }
      const existingHost = await this.readHostUser();
      if (!existingHost) {
        const legacySet = await this.rdbStore.querySql(
          'SELECT phone, pwd, cookies, uid FROM HostUser ORDER BY id ASC LIMIT 1');
        if (legacySet.goToNextRow()) {
          await this.writeHostUser({
            phone: legacySet.getString(legacySet.getColumnIndex('phone')),
            pwd: legacySet.getString(legacySet.getColumnIndex('pwd')),
            cookies: legacySet.getString(legacySet.getColumnIndex('cookies')),
            uid: legacySet.getLong(legacySet.getColumnIndex('uid'))
          });
        }
        legacySet.close();
      }
      await this.rdbStore.executeSql('DROP TABLE IF EXISTS HostUser');
      await this.rdbStore.executeSql("DELETE FROM sqlite_sequence WHERE name = 'HostUser'");
      hilog.info(0x0000, 'DB', 'Migrated legacy HostUser table to preferences and dropped table');
    } catch (e) {
      hilog.error(0x0000, 'DB', `Migrate HostUser failed: ${(e as Error).message}`);
    }
  }

  /**
   * 检查主用户是否为空（主用户现存储于 preferences，保留方法名兼容调用方）
   *
   * @returns {Promise<boolean>} 没有主用户则返回true
   */
  public async isHostUserTableEmpty(): Promise<boolean> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }
    try {
      return (await this.readHostUser()) === null;
    } catch (error) {
      const err = new Error(`Database init failed: ${(error as Error).message}`);
      hilog.error(0x0000, 'DB_INIT', err.message);
      throw err;
    }
  }

  /**
   * 插入用户数据（主用户写 preferences，其他用户写 OtherUser 表）
   * @param userData 用户数据对象
   * @param isHost 是否插入为主用户，默认false
   * @returns 具名结果码，见 InsertUserResult
   */
  public async insertUser(userData: UserData, isHost: boolean = false): Promise<InsertUserResult> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    // 输入参数验证
    if (!userData.phone || !userData.pwd || !userData.cookies || !userData.uid) {
      throw new Error('手机号、密码、cookies和uid不能为空');
    }

    if (userData.phone.trim().length === 0) {
      throw new Error('手机号不能为空字符串');
    }

    try {
      if (isHost) {
        const phoneExists = await this.checkPhoneExists(userData.phone);
        if (phoneExists) {
          return InsertUserResult.PhoneExists;
        }
        if (!(await this.isHostUserTableEmpty())) {
          return InsertUserResult.HostExists;
        }
        await this.writeHostUser({
          phone: userData.phone,
          pwd: userData.pwd,
          cookies: userData.cookies,
          uid: userData.uid
        });
        hilog.info(0x0000, 'DB', `Successfully inserted host user: ${userData.phone.substring(0, 3)}***`);
        return InsertUserResult.Success;
      }

      this.rdbStore.beginTransaction();
      try {
        const phoneExists = await this.checkPhoneExists(userData.phone);
        if (phoneExists) {
          this.rdbStore.rollBack();
          return InsertUserResult.PhoneExists;
        }

        await this.rdbStore.executeSql(
          'INSERT INTO OtherUser (phone, pwd, cookies, uid) VALUES (?, ?, ?, ?)',
          [userData.phone, userData.pwd, userData.cookies, userData.uid]);

        // 提交事务（不再在 commit 之后做计数校验：提交成功后无法回滚，校验失败会误报失败）
        this.rdbStore.commit();

        hilog.info(0x0000, 'DB', `Successfully inserted other user: ${userData.phone.substring(0, 3)}***`);
        return InsertUserResult.Success;
      } catch (error) {
        this.safeRollBack();
        throw new Error('插入失败,' + (error as Error).message);
      }
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to insert ${isHost ? 'host' : 'other'} user: ${(err as Error).message}`);
      return InsertUserResult.Failed;
    }
  }

  /**
   * 获取所有用户数据
   * @param isHost 是否查询主用户，默认false
   * @returns 包含所有用户数据的数组
   */
  public async getAllUsers(isHost: boolean = false): Promise<UserDataAndId[]> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    if (isHost) {
      const host = await this.readHostUser();
      return host ? [host] : [];
    }
    const tableName = 'OtherUser';
    const sql = `SELECT * FROM ${tableName}`;

    try {
      const resultSet = await this.rdbStore.querySql(sql);
      const users: UserDataAndId[] = [];

      while (resultSet.goToNextRow()) {
        users.push({
          id: resultSet.getLong(resultSet.getColumnIndex('id')),
          phone: resultSet.getString(resultSet.getColumnIndex('phone')),
          pwd: resultSet.getString(resultSet.getColumnIndex('pwd')),
          cookies: resultSet.getString(resultSet.getColumnIndex('cookies')),
          uid: resultSet.getLong(resultSet.getColumnIndex('uid')),
          isHost: false
        });
      }

      resultSet.close();
      return users;
    } catch (error) {
      const err = new Error(`Failed to fetch users from ${tableName}: ${error.message}`);
      hilog.error(0x0000, 'DB', err.message);
      throw err;
    }
  }

  /**
   * 更新单个用户数据
   * @param id 用户ID
   * @param userData 要更新的用户数据
   * @param isHost 是否更新主用户表，默认false
   * @returns 更新结果状态码：1-成功，-1-用户不存在，-2-手机号已存在，0-失败
   */
  public async updateUser(
    id: number,
    userData: UpdateUserData,
    isHost: boolean = false
  ): Promise<number> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    // 参数验证：主用户固定 id=0，其他用户为 OtherUser 自增 id（>0）
    if (!Number.isInteger(id) || (isHost ? id !== 0 : id <= 0)) {
      throw new Error('无效的用户ID');
    }

    // 检查是否有要更新的字段
    const hasUpdateField = userData.phone !== undefined ||
      userData.pwd !== undefined ||
      userData.cookies !== undefined ||
      userData.uid !== undefined;

    if (!hasUpdateField) {
      throw new Error('至少需要提供一个要更新的字段');
    }

    if (isHost) {
      try {
        const host = await this.readHostUser();
        if (!host || id !== 0) {
          return -1;
        }
        if (userData.phone !== undefined) {
          const phoneExists = await this.checkPhoneExists(userData.phone, true, 0);
          if (phoneExists) {
            return -2;
          }
        }
        await this.writeHostUser({
          phone: userData.phone !== undefined ? userData.phone : host.phone,
          pwd: userData.pwd !== undefined ? userData.pwd : host.pwd,
          cookies: userData.cookies !== undefined ? userData.cookies : host.cookies,
          uid: userData.uid !== undefined ? userData.uid : host.uid
        });
        return 1;
      } catch (err) {
        hilog.error(0x0000, 'DB', `Failed to update host user: ${(err as Error).message}`);
        return 0;
      }
    }

    try {
      this.rdbStore.beginTransaction();

      try {
        const tableName = 'OtherUser';

        // 检查用户是否存在
        const userExists = await this.userExists(false, id);
        if (!userExists) {
          this.rdbStore.rollBack();
          return -1; // 用户不存在
        }

        // 如果要更新手机号，检查唯一性（排除当前用户自己）
        if (userData.phone !== undefined) {
          const phoneExists = await this.checkPhoneExists(userData.phone, false, id);
          if (phoneExists) {
            this.rdbStore.rollBack();
            return -2; // 手机号已存在
          }
        }

        // 构建更新语句
        const updateParts: string[] = [];
        const params: (string | number)[] = [];

        if (userData.phone !== undefined) {
          updateParts.push('phone = ?');
          params.push(userData.phone);
        }
        if (userData.pwd !== undefined) {
          updateParts.push('pwd = ?');
          params.push(userData.pwd);
        }
        if (userData.cookies !== undefined) {
          updateParts.push('cookies = ?');
          params.push(userData.cookies);
        }
        if (userData.uid !== undefined) {
          updateParts.push('uid = ?');
          params.push(userData.uid);
        }

        params.push(id);
        const updateSql = `UPDATE ${tableName} SET ${updateParts.join(', ')} WHERE id = ?`;

        // 执行更新
        await this.rdbStore.executeSql(updateSql, params);
        this.rdbStore.commit();

        return 1; // 更新成功

      } catch (error) {
        this.rdbStore.rollBack();
        throw new Error(error);
      }
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to update user: ${err.message}`);
      return 0; // 更新失败
    }
  }

  /**
   * 根据位置获取第几条用户数据（从1开始计数）- 使用RdbPredicates
   * @param position 位置序号，从1开始
   * @param isHost 是否查询主用户表，默认false
   * @param orderBy 排序字段，默认按id排序
   * @param ascending 是否升序排列，默认true
   * @returns 用户数据或null（如果位置超出范围）
   */
  public async getUserByPosition(
    position: number,
    isHost: boolean = false,
    orderBy: string = 'id',
    ascending: boolean = true
  ): Promise<UserDataAndId | null> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    // 参数验证
    if (!Number.isInteger(position) || position <= 0) {
      throw new Error('位置序号必须是大于0的整数');
    }

    if (isHost) {
      return position === 1 ? await this.readHostUser() : null;
    }

    try {
      const tableName = 'OtherUser';

      // 使用RdbPredicates进行查询
      let predicates = new relationalStore.RdbPredicates(tableName);

      // 设置排序
      if (ascending) {
        predicates.orderByAsc(orderBy);
      } else {
        predicates.orderByDesc(orderBy);
      }

      // 设置偏移和限制：获取第position条记录
      // offsetAs的参数是从0开始的，所以第n条记录的offset是n-1
      predicates.limitAs(1).offsetAs(position - 1);

      const resultSet = await this.rdbStore.query(predicates);

      if (resultSet.rowCount > 0) {
        resultSet.goToFirstRow();

        const userData: UserDataAndId = {
          id: resultSet.getLong(resultSet.getColumnIndex('id')),
          uid: resultSet.getLong(resultSet.getColumnIndex('uid')),
          phone: resultSet.getString(resultSet.getColumnIndex('phone')),
          pwd: resultSet.getString(resultSet.getColumnIndex('pwd')),
          cookies: resultSet.getString(resultSet.getColumnIndex('cookies')),
          isHost: isHost
        };

        resultSet.close();
        return userData;
      }

      resultSet.close();
      return null; // 位置超出范围

    } catch (error) {
      hilog.error(0x0000, 'DB', `Failed to get user by position ${position}: ${error.message}`);
      throw Error(error);
    }
  }

  /**
   * 按签到用户 ID 取用户（0 = 主用户/preferences，N = OtherUser 第 N 条）
   *
   * @param userId 签到用户 ID（SignerPage 勾选列表中的 ID）
   * @returns 用户数据或null
   */
  public async getUserById(userId: number): Promise<UserDataAndId | null> {
    if (userId === 0) {
      return await this.getUserByPosition(1, true);
    }
    return await this.getUserByPosition(userId, false);
  }

  /**
   * 获取记录数量（HostUser 为主用户 preferences 记录 0/1，其余为表记录数）
   *
   * @param tableName 要查询的表名（必须是允许的表）
   * @returns {Promise<number>} 记录数量
   */
  public async getTableCount(tableName: 'HostUser' | 'OtherUser' | 'SignRecord'): Promise<number> {
    const allowedTables = ['HostUser', 'OtherUser', 'SignRecord'];
    if (!allowedTables.includes(tableName)) {
      throw new Error(`无效的表名: ${tableName}. 允许的表: ${allowedTables.join(', ')}`);
    }

    if (!this.rdbStore || !this.hostPref) {
      throw new Error('数据库未初始化。请先调用init()方法。');
    }

    if (tableName === 'HostUser') {
      return (await this.readHostUser()) !== null ? 1 : 0;
    }

    try {
      // 使用COUNT(*)获取表记录数
      const sql = `SELECT COUNT(*) AS count FROM ${tableName}`;
      const resultSet = await this.rdbStore.querySql(sql);

      try {
        if (resultSet.rowCount > 0) {
          resultSet.goToFirstRow();
          const columnIndex = resultSet.getColumnIndex('count');
          return resultSet.getLong(columnIndex);
        }
        return 0;
      } finally {
        // 确保结果集被正确关闭
        resultSet.close();
      }
    } catch (err) {
      const error = err as BusinessError;
      console.error(`获取表 ${tableName} 记录数失败. 错误码: ${error.code}, 消息: ${error.message}`);
      throw new Error(`无法获取表记录数: ${error.message}`);
    }
  }

  getRdbStore(): relationalStore.RdbStore {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }
    return this.rdbStore;
  }

  /**
   * 删除指定用户
   * @param id 用户ID
   * @param isHost 是否删除主用户表，默认false
   * @returns 删除结果状态码：1-成功，-1-用户不存在，0-失败
   */
  public async deleteUser(id: number, isHost: boolean = false): Promise<number> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    // 参数验证：主用户固定 id=0
    if (!Number.isInteger(id) || (isHost ? id !== 0 : id <= 0)) {
      throw new Error('无效的用户ID');
    }

    if (isHost) {
      try {
        const existed = await this.eraseHostUser();
        return existed ? 1 : -1;
      } catch (err) {
        hilog.error(0x0000, 'DB', `Failed to delete host user: ${(err as Error).message}`);
        return 0;
      }
    }

    try {
      this.rdbStore.beginTransaction();

      try {
        const tableName = 'OtherUser';

        // 检查用户是否存在
        const userExists = await this.userExists(false, id);
        if (!userExists) {
          this.rdbStore.rollBack();
          return -1; // 用户不存在
        }

        // 使用RdbPredicates进行删除
        let predicates = new relationalStore.RdbPredicates(tableName);
        predicates.equalTo('id', id);

        // 执行删除操作
        const deletedRows = await this.rdbStore.delete(predicates);

        if (deletedRows > 0) {
          this.rdbStore.commit();
          hilog.info(0x0000, 'DB', `Successfully deleted ${isHost ? 'host' : 'other'} user ID: ${id}`);
          return 1; // 删除成功
        } else {
          this.rdbStore.rollBack();
          return -1; // 没有删除任何记录
        }

      } catch (error) {
        this.rdbStore.rollBack();
        throw Error(error);
      }
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to delete ${isHost ? 'host' : 'other'} user ID ${id}: ${err.message}`);
      return 0; // 删除失败
    }
  }

  /**
   * 插入收藏位置
   * @param locationData 位置数据（note 备注可为空字符串）
   * @returns 插入结果状态码：1-成功，0-失败
   */
  public async insertSavedLocation(locationData: SavedLocationData): Promise<number> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    if (!locationData.latitude || !locationData.longitude) {
      throw new Error('经纬度不能为空');
    }

    try {
      this.rdbStore.beginTransaction();

      try {
        await this.rdbStore.executeSql(
          'INSERT INTO SavedLocation (note, latitude, longitude, address) VALUES (?, ?, ?, ?)',
          [locationData.note, locationData.latitude, locationData.longitude, locationData.address]
        );
        this.rdbStore.commit();
        hilog.info(0x0000, 'DB', `Successfully inserted saved location: ${locationData.note}`);
        return 1; // 插入成功
      } catch (error) {
        this.rdbStore.rollBack();
        throw Error(error);
      }
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to insert saved location: ${err.message}`);
      return 0; // 插入失败
    }
  }

  /**
   * 获取所有收藏位置（按 id 倒序，最新添加的在前）
   * @returns 收藏位置数组
   */
  public async getAllSavedLocations(): Promise<SavedLocation[]> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    const sql = 'SELECT * FROM SavedLocation ORDER BY id DESC';

    try {
      const resultSet = await this.rdbStore.querySql(sql);
      const locations: SavedLocation[] = [];

      while (resultSet.goToNextRow()) {
        locations.push({
          id: resultSet.getLong(resultSet.getColumnIndex('id')),
          note: resultSet.getString(resultSet.getColumnIndex('note')),
          latitude: resultSet.getString(resultSet.getColumnIndex('latitude')),
          longitude: resultSet.getString(resultSet.getColumnIndex('longitude')),
          address: resultSet.getString(resultSet.getColumnIndex('address'))
        });
      }

      resultSet.close();
      return locations;
    } catch (error) {
      const err = new Error(`Failed to fetch saved locations: ${error.message}`);
      hilog.error(0x0000, 'DB', err.message);
      throw err;
    }
  }

  /**
   * 更新单个收藏位置
   * @param id 位置ID
   * @param locationData 要更新的位置数据（至少提供一个字段）
   * @returns 更新结果状态码：1-成功，-1-位置不存在，0-失败
   */
  public async updateSavedLocation(id: number, locationData: UpdateSavedLocation): Promise<number> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    if (!Number.isInteger(id) || id <= 0) {
      throw new Error('无效的位置ID');
    }

    const updateParts: string[] = [];
    const params: (string | number)[] = [];

    if (locationData.note !== undefined) {
      updateParts.push('note = ?');
      params.push(locationData.note);
    }
    if (locationData.latitude !== undefined) {
      updateParts.push('latitude = ?');
      params.push(locationData.latitude);
    }
    if (locationData.longitude !== undefined) {
      updateParts.push('longitude = ?');
      params.push(locationData.longitude);
    }
    if (locationData.address !== undefined) {
      updateParts.push('address = ?');
      params.push(locationData.address);
    }

    if (updateParts.length === 0) {
      throw new Error('至少需要提供一个要更新的字段');
    }

    try {
      this.rdbStore.beginTransaction();

      try {
        const exists = await this.savedLocationExists(id);
        if (!exists) {
          this.rdbStore.rollBack();
          return -1; // 位置不存在
        }

        params.push(id);
        const updateSql = `UPDATE SavedLocation SET ${updateParts.join(', ')} WHERE id = ?`;
        await this.rdbStore.executeSql(updateSql, params);
        this.rdbStore.commit();

        return 1; // 更新成功
      } catch (error) {
        this.rdbStore.rollBack();
        throw new Error(error);
      }
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to update saved location: ${err.message}`);
      return 0; // 更新失败
    }
  }

  /**
   * 删除指定收藏位置
   * @param id 位置ID
   * @returns 删除结果状态码：1-成功，-1-位置不存在，0-失败
   */
  public async deleteSavedLocation(id: number): Promise<number> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    if (!Number.isInteger(id) || id <= 0) {
      throw new Error('无效的位置ID');
    }

    try {
      this.rdbStore.beginTransaction();

      try {
        const exists = await this.savedLocationExists(id);
        if (!exists) {
          this.rdbStore.rollBack();
          return -1; // 位置不存在
        }

        const predicates = new relationalStore.RdbPredicates('SavedLocation');
        predicates.equalTo('id', id);
        const deletedRows = await this.rdbStore.delete(predicates);

        if (deletedRows > 0) {
          this.rdbStore.commit();
          hilog.info(0x0000, 'DB', `Successfully deleted saved location ID: ${id}`);
          return 1; // 删除成功
        } else {
          this.rdbStore.rollBack();
          return -1; // 没有删除任何记录
        }
      } catch (error) {
        this.rdbStore.rollBack();
        throw Error(error);
      }
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to delete saved location ID ${id}: ${err.message}`);
      return 0; // 删除失败
    }
  }

  /**
   * 清空主用户（preferences 存储）
   * 保留方法名兼容调用方
   *
   * @returns {Promise<number>} 删除的记录数量（0 或 1）
   */
  public async clearHostUserTable(): Promise<number> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('数据库未初始化。请先调用init()方法。');
    }
    try {
      const existed = await this.eraseHostUser();
      hilog.info(0x0000, 'DB', `Cleared host user: ${existed ? 1 : 0}`);
      return existed ? 1 : 0;
    } catch (err) {
      throw this.normalizeError(err as Error, '清空主用户失败');
    }
  }

  /**
   * 导出脱敏备份为 JSON（v2）：含账号手机号/uid、收藏位置与签到记录，不含密码与 Cookie
   */
  public async exportToJSON(): Promise<string> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    const hostUsers = await this.getAllUsers(true);
    const otherUsers = await this.getAllUsers(false);
    const locations = await this.getAllSavedLocations();
    const records = await this.getAllSignRecords();

    const exportData: ExportData = {
      version: 2,
      exportedAt: new Date().toISOString(),
      HostUser: hostUsers.map((u: UserDataAndId): ExportUserEntry => ({ phone: u.phone, uid: u.uid })),
      OtherUser: otherUsers.map((u: UserDataAndId): ExportUserEntry => ({ phone: u.phone, uid: u.uid })),
      SavedLocation: locations.map((l: SavedLocation): SavedLocationData => ({
        note: l.note,
        latitude: l.latitude,
        longitude: l.longitude,
        address: l.address
      })),
      SignRecord: records.map((r: SignRecord): ExportSignRecordEntry => ({
        uname: r.uname,
        activityId: r.activityId,
        activityName: r.activityName,
        signType: r.signType,
        action: r.action,
        kind: r.kind,
        message: r.message,
        createTime: r.createTime,
        uid: r.uid,
        isHost: r.isHost,
        subtype: r.subtype
      }))
    };

    return JSON.stringify(exportData, null, 2);
  }

  /**
   * 从 JSON 导入（兼容 v1 全量备份与 v2 脱敏备份）
   * 导入前会清空现有账号、收藏位置与签到记录；不含 pwd/cookies 的脱敏账号会被跳过
   */
  public async importFromJSON(json: string): Promise<ImportResult> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    let data: ExportData;
    try {
      data = JSON.parse(json) as ExportData;
    } catch {
      return { success: false, message: '文件格式错误：无法解析JSON' };
    }

    if (typeof data.version !== 'number') {
      return { success: false, message: '文件格式错误：缺少版本号' };
    }
    if (!Array.isArray(data.HostUser) || !Array.isArray(data.OtherUser)) {
      return { success: false, message: '文件格式错误：缺少用户数据' };
    }

    const validateUserEntry = (entry: ExportUserEntry, tableName: string): ImportResult | null => {
      if (typeof entry.phone !== 'string' || entry.phone.trim().length === 0) {
        return { success: false, message: `${tableName} 中存在缺少手机号的记录` };
      }
      if (typeof entry.uid !== 'number' || entry.uid <= 0 || !Number.isInteger(entry.uid)) {
        return { success: false, message: `${tableName} 中存在无效uid的记录` };
      }
      if (entry.pwd !== undefined && typeof entry.pwd !== 'string') {
        return { success: false, message: `${tableName} 中存在无效密码字段` };
      }
      if (entry.cookies !== undefined && typeof entry.cookies !== 'string') {
        return { success: false, message: `${tableName} 中存在无效cookies字段` };
      }
      return null;
    };

    for (const entry of data.HostUser) {
      const err = validateUserEntry(entry, 'HostUser');
      if (err) {
        return err;
      }
    }
    for (const entry of data.OtherUser) {
      const err = validateUserEntry(entry, 'OtherUser');
      if (err) {
        return err;
      }
    }
    const locations = Array.isArray(data.SavedLocation) ? data.SavedLocation : [];
    const records = Array.isArray(data.SignRecord) ? data.SignRecord : [];

    const hasCredentials = (entry: ExportUserEntry): boolean =>
      typeof entry.pwd === 'string' && entry.pwd.trim().length > 0 &&
      typeof entry.cookies === 'string' && entry.cookies.trim().length > 0;

    const hostEntry = data.HostUser.length > 0 && hasCredentials(data.HostUser[0]) ? data.HostUser[0] : null;
    const restorableOthers = data.OtherUser.filter(hasCredentials);
    const restoredAccounts = (hostEntry ? 1 : 0) + restorableOthers.length;
    const skippedAccounts = data.HostUser.length + data.OtherUser.length - restoredAccounts;

    try {
      this.rdbStore.beginTransaction();
      await this.rdbStore.executeSql('DELETE FROM OtherUser');
      await this.rdbStore.executeSql('DELETE FROM SavedLocation');
      await this.rdbStore.executeSql('DELETE FROM SignRecord');
      await this.rdbStore.executeSql("DELETE FROM sqlite_sequence WHERE name IN ('OtherUser', 'SavedLocation', 'SignRecord')");

      for (const entry of restorableOthers) {
        await this.rdbStore.executeSql(
          'INSERT INTO OtherUser (phone, pwd, cookies, uid) VALUES (?, ?, ?, ?)',
          [entry.phone, entry.pwd ?? '', entry.cookies ?? '', entry.uid]
        );
      }
      for (const loc of locations) {
        await this.rdbStore.executeSql(
          'INSERT INTO SavedLocation (note, latitude, longitude, address) VALUES (?, ?, ?, ?)',
          [loc.note ?? '', loc.latitude ?? '', loc.longitude ?? '', loc.address ?? '']
        );
      }
      for (const r of records) {
        await this.rdbStore.executeSql(
          'INSERT INTO SignRecord (uname, activityId, activityName, signType, action, kind, message, createTime, ' +
          'uid, isHost, subtype) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          [r.uname ?? '', r.activityId ?? '', r.activityName ?? '', r.signType ?? '', r.action ?? 'sign',
            r.kind ?? 'error', (r.message ?? '').slice(0, SIGN_RECORD_MESSAGE_MAX_LEN),
            typeof r.createTime === 'number' ? r.createTime : Date.now(),
            r.uid ?? '', r.isHost ? 1 : 0, r.subtype ?? '']
        );
      }
      this.rdbStore.commit();

      // 主用户存 preferences，等 DB 事务提交后再写，避免 DB 失败时留下脏主用户
      if (hostEntry) {
        await this.writeHostUser({
          phone: hostEntry.phone,
          pwd: hostEntry.pwd ?? '',
          cookies: hostEntry.cookies ?? '',
          uid: hostEntry.uid
        });
      } else {
        await this.eraseHostUser();
      }

      const skippedText = skippedAccounts > 0 ? `；跳过 ${skippedAccounts} 个无凭据账号（脱敏备份不含密码/Cookie）` : '';
      return {
        success: true,
        message: `导入成功：账号 ${restoredAccounts} 个、位置 ${locations.length} 条、签到记录 ${records.length} 条${skippedText}`
      };
    } catch (err) {
      this.safeRollBack();
      return { success: false, message: `导入失败：${(err as Error).message}` };
    }
  }

  // ---------------- 签到统计（SignRecord 表） ----------------

  /**
   * 插入一条签到/签退统计记录
   * @returns 插入结果状态码：1-成功，0-失败
   */
  public async insertSignRecord(record: SignRecordData): Promise<number> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    if (!record.uname || !record.kind || !record.action) {
      throw new Error('用户名、操作类型与结果类型不能为空');
    }

    try {
      const message = (record.message ?? '').slice(0, SIGN_RECORD_MESSAGE_MAX_LEN);
      await this.rdbStore.executeSql(
        'INSERT INTO SignRecord (uname, activityId, activityName, signType, action, kind, message, createTime, ' +
        'uid, isHost, subtype) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [record.uname, record.activityId, record.activityName, record.signType,
          record.action, record.kind, message, Date.now(),
          record.uid ?? '', record.isHost ? 1 : 0, record.subtype ?? '']
      );
      // 保留上限：只保留最近 SIGN_RECORD_MAX_ROWS 条，避免统计表无限增长
      await this.rdbStore.executeSql(
        'DELETE FROM SignRecord WHERE id NOT IN (SELECT id FROM SignRecord ORDER BY id DESC LIMIT ?)',
        [SIGN_RECORD_MAX_ROWS]
      );
      return 1;
    } catch (err) {
      hilog.error(0x0000, 'DB', `Failed to insert sign record: ${err.message}`);
      return 0;
    }
  }

  /**
   * 获取最近的签到统计记录（按落库时间倒序）
   * @param limit 返回条数上限（更早的记录不返回，但仍参与汇总统计）
   */
  public async getSignRecords(limit: number): Promise<SignRecord[]> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    try {
      const resultSet = await this.rdbStore.querySql(
        'SELECT * FROM SignRecord ORDER BY id DESC LIMIT ?', [limit]);
      const records: SignRecord[] = [];
      while (resultSet.goToNextRow()) {
        records.push({
          id: resultSet.getLong(resultSet.getColumnIndex('id')),
          uname: resultSet.getString(resultSet.getColumnIndex('uname')),
          activityId: resultSet.getString(resultSet.getColumnIndex('activityId')),
          activityName: resultSet.getString(resultSet.getColumnIndex('activityName')),
          signType: resultSet.getString(resultSet.getColumnIndex('signType')),
          action: resultSet.getString(resultSet.getColumnIndex('action')),
          kind: resultSet.getString(resultSet.getColumnIndex('kind')),
          message: resultSet.getString(resultSet.getColumnIndex('message')),
          createTime: resultSet.getLong(resultSet.getColumnIndex('createTime')),
          uid: resultSet.getString(resultSet.getColumnIndex('uid')),
          isHost: resultSet.getLong(resultSet.getColumnIndex('isHost')) !== 0,
          subtype: resultSet.getString(resultSet.getColumnIndex('subtype'))
        });
      }
      resultSet.close();
      return records;
    } catch (error) {
      const err = new Error(`Failed to fetch sign records: ${error.message}`);
      hilog.error(0x0000, 'DB', err.message);
      throw err;
    }
  }

  /**
   * 获取全部签到统计记录（不限条数，按落库时间升序；云端补录同步用）
   */
  public async getAllSignRecords(): Promise<SignRecord[]> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    try {
      const resultSet = await this.rdbStore.querySql(
        'SELECT * FROM SignRecord ORDER BY createTime ASC, id ASC');
      const records: SignRecord[] = [];
      while (resultSet.goToNextRow()) {
        records.push({
          id: resultSet.getLong(resultSet.getColumnIndex('id')),
          uname: resultSet.getString(resultSet.getColumnIndex('uname')),
          activityId: resultSet.getString(resultSet.getColumnIndex('activityId')),
          activityName: resultSet.getString(resultSet.getColumnIndex('activityName')),
          signType: resultSet.getString(resultSet.getColumnIndex('signType')),
          action: resultSet.getString(resultSet.getColumnIndex('action')),
          kind: resultSet.getString(resultSet.getColumnIndex('kind')),
          message: resultSet.getString(resultSet.getColumnIndex('message')),
          createTime: resultSet.getLong(resultSet.getColumnIndex('createTime')),
          uid: resultSet.getString(resultSet.getColumnIndex('uid')),
          isHost: resultSet.getLong(resultSet.getColumnIndex('isHost')) !== 0,
          subtype: resultSet.getString(resultSet.getColumnIndex('subtype'))
        });
      }
      resultSet.close();
      return records;
    } catch (error) {
      const err = new Error(`Failed to fetch all sign records: ${error.message}`);
      hilog.error(0x0000, 'DB', err.message);
      throw err;
    }
  }

  /**
   * 排行榜 SQL 聚合：主用户的成功签到按 signType/subtype 分组计数。
   * 新记录用 uid（puid）+ isHost 识别主用户；旧记录（uid 为空、isHost 默认 0）回退到昵称匹配。
   */
  public async getLeaderboardSignCounts(hostUid: string, hostUname: string): Promise<SignCountRow[]> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    const hostKey = hostUid === '' ? '__none__' : hostUid;
    const legacyHostName = hostUname === '' ? '__none__' : hostUname;
    const legacyHostSuffix = hostUname === '' ? '__none__' : `${hostUname} (主用户)`;
    const sql = `SELECT signType, IFNULL(subtype, '') AS subtype, COUNT(*) AS count FROM SignRecord
      WHERE action = 'sign' AND kind = 'success' AND (
        (uid <> '' AND uid = ?) OR
        (uid = '' AND isHost = 1) OR
        (uid = '' AND isHost = 0 AND uname IN (?, '主用户', ?))
      )
      GROUP BY signType, subtype`;

    try {
      const resultSet = await this.rdbStore.querySql(sql, [hostKey, legacyHostName, legacyHostSuffix]);
      const rows: SignCountRow[] = [];
      while (resultSet.goToNextRow()) {
        rows.push({
          signType: resultSet.getString(resultSet.getColumnIndex('signType')),
          subtype: resultSet.getString(resultSet.getColumnIndex('subtype')),
          count: resultSet.getLong(resultSet.getColumnIndex('count'))
        });
      }
      resultSet.close();
      return rows;
    } catch (error) {
      const err = new Error(`Failed to aggregate leaderboard counts: ${error.message}`);
      hilog.error(0x0000, 'DB', err.message);
      throw err;
    }
  }

  /**
   * 签到统计汇总：签到次数/成功/已签到/失败、签退成功次数与按类型分布
   */
  public async getSignStats(): Promise<SignStats> {
    if (!this.rdbStore) {
      throw new Error('Database not initialized. Call init() first.');
    }

    const stats: SignStats = {
      signTotal: 0, signSuccess: 0, signAlready: 0, signFailed: 0,
      signOutSuccess: 0, typeCounts: []
    };

    try {
      const summarySet = await this.rdbStore.querySql(
        `SELECT
          IFNULL(SUM(CASE WHEN action = 'sign' THEN 1 ELSE 0 END), 0) AS signTotal,
          IFNULL(SUM(CASE WHEN action = 'sign' AND kind = 'success' THEN 1 ELSE 0 END), 0) AS signSuccess,
          IFNULL(SUM(CASE WHEN action = 'sign' AND kind = 'already' THEN 1 ELSE 0 END), 0) AS signAlready,
          IFNULL(SUM(CASE WHEN action = 'sign' AND kind NOT IN ('success', 'already') THEN 1 ELSE 0 END), 0) AS signFailed,
          IFNULL(SUM(CASE WHEN action = 'signout' AND kind = 'success' THEN 1 ELSE 0 END), 0) AS signOutSuccess
        FROM SignRecord`);
      try {
        if (summarySet.goToFirstRow()) {
          stats.signTotal = summarySet.getLong(summarySet.getColumnIndex('signTotal'));
          stats.signSuccess = summarySet.getLong(summarySet.getColumnIndex('signSuccess'));
          stats.signAlready = summarySet.getLong(summarySet.getColumnIndex('signAlready'));
          stats.signFailed = summarySet.getLong(summarySet.getColumnIndex('signFailed'));
          stats.signOutSuccess = summarySet.getLong(summarySet.getColumnIndex('signOutSuccess'));
        }
      } finally {
        summarySet.close();
      }

      const typeSet = await this.rdbStore.querySql(
        "SELECT signType, COUNT(*) AS count FROM SignRecord WHERE action = 'sign' " +
        'GROUP BY signType ORDER BY count DESC');
      try {
        while (typeSet.goToNextRow()) {
          stats.typeCounts.push({
            signType: typeSet.getString(typeSet.getColumnIndex('signType')),
            count: typeSet.getLong(typeSet.getColumnIndex('count'))
          });
        }
      } finally {
        typeSet.close();
      }
      return stats;
    } catch (error) {
      const err = new Error(`Failed to fetch sign stats: ${error.message}`);
      hilog.error(0x0000, 'DB', err.message);
      throw err;
    }
  }

  /**
   * 清空全部签到统计记录
   * @returns 删除的记录数量
   */
  public async clearSignRecords(): Promise<number> {
    if (!this.rdbStore) {
      throw new Error('数据库未初始化。请先调用init()方法。');
    }

    try {
      this.rdbStore.beginTransaction();
      try {
        const countBefore = await this.getTableCount('SignRecord');
        await this.rdbStore.executeSql('DELETE FROM SignRecord');
        await this.rdbStore.executeSql('DELETE FROM sqlite_sequence WHERE name = "SignRecord"');
        this.rdbStore.commit();
        hilog.info(0x0000, 'DB', `Cleared ${countBefore} sign records`);
        return countBefore;
      } catch (error) {
        this.rdbStore.rollBack();
        throw this.normalizeError(error, '清空签到统计记录失败');
      }
    } catch (err) {
      throw this.normalizeError(err, '清空签到统计记录操作异常');
    }
  }

  async close(): Promise<void> {
    if (this.rdbStore) {
      try {
        await this.rdbStore.close();
        this.rdbStore = null;
      } catch (err) {
        const error = err as BusinessError;
        console.error(`Failed to close database. Code: ${error.code}, Message: ${error.message}`);
      }
    }
    this.hostPref = null;
    DatabaseManager.instance = null;
  }

  // 创建/迁移表结构：数据库只保留 OtherUser / SavedLocation / SignRecord，主用户存 preferences
  private async createTables(): Promise<void> {
    if (!this.rdbStore) {
      return;
    }

    try {
      await this.rdbStore.executeSql(`
        CREATE TABLE IF NOT EXISTS OtherUser (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          phone TEXT NOT NULL,
          pwd TEXT NOT NULL,
          cookies TEXT NOT NULL,
          uid INTEGER NOT NULL
        );
      `);

      await this.rdbStore.executeSql(`
        CREATE TABLE IF NOT EXISTS SavedLocation (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          note TEXT NOT NULL,
          latitude TEXT NOT NULL,
          longitude TEXT NOT NULL,
          address TEXT NOT NULL DEFAULT ''
        );
      `);

      await this.rdbStore.executeSql(`
        CREATE TABLE IF NOT EXISTS SignRecord (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          uname TEXT NOT NULL,
          activityId TEXT NOT NULL DEFAULT '',
          activityName TEXT NOT NULL DEFAULT '',
          signType TEXT NOT NULL DEFAULT '',
          action TEXT NOT NULL DEFAULT 'sign',
          kind TEXT NOT NULL,
          message TEXT NOT NULL DEFAULT '',
          createTime INTEGER NOT NULL,
          uid TEXT NOT NULL DEFAULT '',
          isHost INTEGER NOT NULL DEFAULT 0,
          subtype TEXT NOT NULL DEFAULT ''
        );
      `);

      // 老库补列（schema v2：uid/isHost/subtype）
      await this.ensureColumn('SignRecord', 'uid', "TEXT NOT NULL DEFAULT ''");
      await this.ensureColumn('SignRecord', 'isHost', 'INTEGER NOT NULL DEFAULT 0');
      await this.ensureColumn('SignRecord', 'subtype', "TEXT NOT NULL DEFAULT ''");

      await this.rdbStore.executeSql(
        'CREATE INDEX IF NOT EXISTS idx_signrecord_time ON SignRecord(createTime)');
      await this.rdbStore.executeSql(
        'CREATE INDEX IF NOT EXISTS idx_signrecord_action ON SignRecord(action, kind, signType)');

      // 单表内手机号唯一约束；历史数据若已有重复则跳过建唯一索引（应用层仍做跨表查重）
      try {
        await this.rdbStore.executeSql(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_otheruser_phone ON OtherUser(phone)');
      } catch (e) {
        hilog.warn(0x0000, 'DB', `Skip unique phone index due to legacy duplicates: ${(e as Error).message}`);
      }
    } catch (err) {
      const error = err as BusinessError;
      console.error(`Failed to create tables. Code: ${error.code}, Message: ${error.message}`);
      throw new Error(`Failed to create tables: ${error.message ?? String(err)}`);
    }
  }

  private async ensureColumn(table: string, column: string, definition: string): Promise<void> {
    if (!this.rdbStore) {
      return;
    }
    let exists = false;
    const resultSet = await this.rdbStore.querySql(`PRAGMA table_info(${table})`);
    try {
      while (resultSet.goToNextRow()) {
        if (resultSet.getString(resultSet.getColumnIndex('name')) === column) {
          exists = true;
          break;
        }
      }
    } finally {
      resultSet.close();
    }
    if (!exists) {
      await this.rdbStore.executeSql(`ALTER TABLE ${table} ADD COLUMN ${column} ${definition}`);
    }
  }

  private safeRollBack(): void {
    if (!this.rdbStore) {
      return;
    }
    try {
      this.rdbStore.rollBack();
    } catch (e) {
      hilog.warn(0x0000, 'DB', `Rollback skipped: ${(e as Error).message}`);
    }
  }

  private normalizeError(err: Error, message: string): Error {
    return new Error(`${message} [原因]: ${err.message}`);
  }

  // 辅助方法：检查用户是否存在
  private async userExists(isHost: boolean, id: number): Promise<boolean> {
    if (isHost) {
      return id === 0 && (await this.readHostUser()) !== null;
    }
    if (!this.rdbStore) {
      return false;
    }
    const sql = 'SELECT 1 FROM OtherUser WHERE id = ? LIMIT 1';
    const resultSet = await this.rdbStore.querySql(sql, [id]);
    try {
      return resultSet.rowCount > 0;
    } finally {
      resultSet.close();
    }
  }

  // 辅助方法：检查收藏位置是否存在
  private async savedLocationExists(id: number): Promise<boolean> {
    if (!this.rdbStore) {
      return false;
    }
    const sql = 'SELECT 1 FROM SavedLocation WHERE id = ? LIMIT 1';
    const resultSet = await this.rdbStore.querySql(sql, [id]);
    try {
      return resultSet.rowCount > 0;
    } finally {
      resultSet.close();
    }
  }

  /**
   * 检查手机号是否已存在（主用户 preferences + OtherUser 表）
   *
   * @param phone 要检查的手机号
   * @param excludeIsHost 更新场景下排除自己所属存储
   * @param excludeId 更新场景下排除自己的 id（主用户为 0，其他用户为 OtherUser.id）
   * @returns {Promise<boolean>} 如果手机号已存在则返回true
   */
  private async checkPhoneExists(phone: string, excludeIsHost?: boolean, excludeId?: number): Promise<boolean> {
    if (!this.rdbStore || !this.hostPref) {
      throw new Error('Database not initialized. Call init() first.');
    }

    try {
      if (!(excludeIsHost === true && excludeId === 0)) {
        const host = await this.readHostUser();
        if (host !== null && host.phone === phone) {
          return true;
        }
      }

      let sql = 'SELECT 1 FROM OtherUser WHERE phone = ?';
      const params: (string | number)[] = [phone];
      if (excludeIsHost === false && excludeId !== undefined && excludeId > 0) {
        sql += ' AND id != ?';
        params.push(excludeId);
      }
      sql += ' LIMIT 1';
      const resultSet = await this.rdbStore.querySql(sql, params);
      try {
        return resultSet.rowCount > 0;
      } finally {
        resultSet.close();
      }
    } catch (err) {
      const error = err as BusinessError;
      console.error(`Failed to check phone existence. Code: ${error.code}, Message: ${error.message}`);
      throw new Error(`插入错误,${error}`)
    }
  }
}
export {
  DatabaseManager, UserData, InsertUserResult
}
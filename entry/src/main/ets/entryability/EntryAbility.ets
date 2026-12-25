import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { DatabaseManager, UserDataAndId } from '../utils/DataBase';
import { loginFunction } from '../utils/Login';
import { ChaoxingUtils } from '../utils/utils';
import { CrashReporter } from '../utils/CrashReporter';
import { LeaderboardReporter } from '../utils/LeaderboardReporter';
import { BusinessError } from '@kit.BasicServicesKit';
import { idleImportState, ImportSheetInfo, parseImportPhone } from '../utils/ImportState';

const DOMAIN = 0x0000;
const TAG = 'DB_INIT';
const IMPORT_URI_PREFIX = 'cxsignhmos://import';

export default class EntryAbility extends UIAbility {
  // 数据库初始化状态
  private isDatabaseInitialized: boolean = false;
  private databaseInitError: string | null = null;
  private isInitializingDatabase: boolean = false;
  private readonly DB_INIT_TIMEOUT = 10000;

  // 5秒超时

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');

    AppStorage.setOrCreate('importSheetInfo', idleImportState());
    // 冷启动：数据库尚未就绪，先暂存深链 URI，待 onWindowStageCreate 中初始化完成后再导入
    if (want.uri?.startsWith(IMPORT_URI_PREFIX)) {
      AppStorage.setOrCreate('pendingImportUri', want.uri);
    }

    // 启动数据库初始化（不阻塞UIAbility创建）
    this.initializeDatabase();

    // 注册崩溃事件订阅（APP_CRASH：JsError/NativeCrash，下次启动时回调并上报邮件）
    CrashReporter.init();
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    // 热启动：应用已在运行，数据库已就绪，直接执行导入
    if (want.uri?.startsWith(IMPORT_URI_PREFIX)) {
      this.handleImportUri(want.uri);
    }
    // 回到前台视为一次打开：当天还未成功上传时补传（失败过/跨天时）
    this.maybeAutoSyncLeaderboard();
  }

  /** 热启动/回前台的自动上传入口：数据库未就绪时跳过（冷启动链路会触发） */
  private maybeAutoSyncLeaderboard(): void {
    if (!this.isDatabaseInitialized) {
      return;
    }
    LeaderboardReporter.autoSyncNewRecords(this.context);
  }

  /**
   * 承接 cxsignhmos://import 深链：复用 LoginByURL 解析 phone/pwd 并导入副用户
   */
  private async handleImportUri(uri: string): Promise<void> {
    const info: ImportSheetInfo = {
      status: 'loading', message: '',
      userName: '', userPhone: parseImportPhone(uri), userUid: 0, userPic: ''
    };
    AppStorage.setOrCreate('importSheetInfo', info);
    try {
      const result = await loginFunction.LoginByURL(uri);
      const next: ImportSheetInfo = {
        status: result.success ? 'success' : 'error', message: result.message,
        userName: result.userName, userPhone: result.userPhone || info.userPhone,
        userUid: result.userUid, userPic: result.userPic
      };
      AppStorage.setOrCreate('importSheetInfo', next);
      if (result.success) {
        await this.refreshImportedUserCookies(result.userUid);
      }
    } catch (error) {
      const next: ImportSheetInfo = {
        status: 'error', message: '导入失败：' + (error as Error).message,
        userName: '', userPhone: info.userPhone, userUid: 0, userPic: ''
      };
      AppStorage.setOrCreate('importSheetInfo', next);
    }
  }

  /** 新导入用户的 cookie 可能与启动时的批量刷新交错，成功后补刷一次以拿到有效会话 */
  private async refreshImportedUserCookies(uid: number): Promise<void> {
    if (!uid) {
      return;
    }
    try {
      const dbManager = DatabaseManager.getInstance();
      const users = await dbManager.getAllUsers();
      const imported = users.find((u) => u.uid === uid);
      if (!imported) {
        return;
      }
      const loginBody = ChaoxingUtils.getLoginBody(ChaoxingUtils.encryptByAES(imported.phone), imported.pwd);
      const loginResult = await loginFunction.LoginChaoXing(loginBody);
      if (loginResult.ok && loginResult.cookies) {
        await dbManager.updateUser(imported.id, { cookies: loginResult.cookies }, false);
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'Refresh imported user cookies failed: %{public}s', (error as Error).message);
    }
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  async onWindowStageCreate(windowStage: window.WindowStage): Promise<void> {

    try {
      windowStage.on('windowStageEvent', (event: window.WindowStageEventType) => {
        const active = event === window.WindowStageEventType.SHOWN ||
          event === window.WindowStageEventType.ACTIVE ||
          event === window.WindowStageEventType.RESUMED;
        AppStorage.setOrCreate('captureWindowActive', active);
      });
      // 确保数据库初始化完成（带超时）
      await this.waitForDatabaseInit();

      const dbManager = DatabaseManager.getInstance()

      // 冷启动深链：数据库就绪后执行导入（不阻塞首页加载，结果由页面 @Watch 消费）
      const pendingImportUri = AppStorage.get<string>('pendingImportUri')
      if (pendingImportUri) {
        AppStorage.setOrCreate('pendingImportUri', '')
        this.handleImportUri(pendingImportUri)
      }

      // Load main page immediately without waiting for any network login
      windowStage.loadContent('pages/initPage', (err) => {
        // 成功时 err 也可能带 code=0（且类型可能是字符串），必须数值归一化后判断
        const loadErrCode = Number(err?.code ?? 0);
        if (loadErrCode !== 0) {
          hilog.error(DOMAIN, TAG, 'Failed to load main page: Code=%{public}d, Message=%{public}s', loadErrCode,
            (err as BusinessError)?.message ?? '');
          return;
        }
        hilog.info(DOMAIN, TAG, '%{public}s', 'Succeeded in loading the main content.');
        // 实测系统安全区：手势条高度供悬浮胶囊贴底定位，状态栏高度供标题栏内容下沉（AppStorage 由页面消费）
        try {
          const mainWindow = windowStage.getMainWindowSync();
          const ui = mainWindow.getUIContext();
          const systemArea = mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
          const indicator = mainWindow.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
          AppStorage.setOrCreate('statusBarHeight', ui.px2vp(systemArea?.topRect?.height ?? 0));
          AppStorage.setOrCreate('naviIndicatorHeight', ui.px2vp(indicator?.bottomRect?.height ?? 0));
          hilog.info(DOMAIN, TAG,
            `SafeArea measured: statusBar=${AppStorage.get<number>('statusBarHeight') ?? -1} vp, naviIndicator=${AppStorage.get<number>('naviIndicatorHeight') ?? -1} vp`);
        } catch (measureError) {
          hilog.error(DOMAIN, TAG, 'Measure navi indicator failed: %{public}s', (measureError as Error).message);
        }
      });

      // 主机 cookie 刷新放到后台（非阻塞首屏）；刷新后即触发当天首次打开的自动上传，
      // 不再等待副用户刷新。自动上传由设置「云端同步」开关控制（默认开启），
      // 每天只在成功上传一次，失败时下次打开重试
      this.refreshHostCookiesAsync(dbManager)
        .then(() => LeaderboardReporter.autoSyncNewRecords(this.context))
        .then(() => this.refreshOtherUsersCookiesAsync(dbManager));


    } catch (error) {
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Window stage creation error: Code=%{public}d, Message=%{public}s',
        err.code, err.message);

    }
  }

  onWindowStageDestroy(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');

    // 关闭数据库连接
    try {
      const dbManager = DatabaseManager.getInstance();
      if (dbManager.isInitialized()) {
        dbManager.close();
        hilog.info(DOMAIN, TAG, '%{public}s', 'Database connection closed');
      }
    } catch (error) {
      const err = error as BusinessError;
      hilog.error(DOMAIN, TAG, 'Failed to close database: Code=%{public}d, Message=%{public}s',
        err.code, err.message);
    }
  }

  onForeground(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
    AppStorage.setOrCreate('captureWindowActive', true);
    // 从后台切回前台视为一次打开，当天首次成功前允许补传
    this.maybeAutoSyncLeaderboard();
  }

  onBackground(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
    AppStorage.setOrCreate('captureWindowActive', false);
  }

  /**
   * 初始化数据库（在onCreate中调用）
   */
  private async initializeDatabase(): Promise<void> {
    if (this.isInitializingDatabase || this.isDatabaseInitialized) {
      return;
    }

    this.isInitializingDatabase = true;
    hilog.info(DOMAIN, TAG, '%{public}s', 'Starting database initialization...');

    try {
      // 初始化数据库
      await DatabaseManager.getInstance().init(this.context);

      // 检查HostUser表状态
      const isEmpty = await DatabaseManager.getInstance().isHostUserTableEmpty();
      hilog.info(DOMAIN, TAG, 'HostUser table is %{public}s', isEmpty ? 'empty' : 'not empty');

      this.isDatabaseInitialized = true;
      this.databaseInitError = null;
      hilog.info(DOMAIN, TAG, '%{public}s', 'Database initialized successfully');
    } catch (error) {
      this.databaseInitError = error instanceof Error ? error.message : 'Unknown database initialization error';
      hilog.error(DOMAIN, TAG, 'Database initialization failed: %{public}s', this.databaseInitError);
    } finally {
      this.isInitializingDatabase = false;
    }
  }

  /**
   * 等待数据库初始化完成（带超时）
   */
  private async waitForDatabaseInit(): Promise<void> {
    return new Promise((resolve, reject) => {
      const startTime = Date.now();
      const checkInterval = 100; // 检查间隔

      const checkStatus = () => {
        if (this.isDatabaseInitialized) {
          clearInterval(timer);
          resolve();
        } else if (this.databaseInitError) {
          clearInterval(timer);
          reject(new Error(this.databaseInitError));
        } else if (Date.now() - startTime >= this.DB_INIT_TIMEOUT) {
          clearInterval(timer);
          reject(new Error('Database initialization timeout'));
        }
      };

      const timer = setInterval(checkStatus, checkInterval);
      checkStatus(); // 立即检查一次
    });
  }

  /** 主机 cookie 刷新移到后台，首屏不再等待登录网络请求 */
  private async refreshHostCookiesAsync(dbManager: DatabaseManager): Promise<void> {
    try {
      const user = await dbManager.getUserByPosition(1, true);
      if (!user) {
        return;
      }
      const loginBody = ChaoxingUtils.getLoginBody(ChaoxingUtils.encryptByAES(user.phone), user.pwd);
      const loginResult = await loginFunction.LoginChaoXing(loginBody);
      if (loginResult.ok && loginResult.cookies) {
        await dbManager.updateUser(user.id, { cookies: loginResult.cookies }, true);
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, 'Refresh host cookies failed: %{public}s', (error as Error).message);
    }
  }

  /**
   * Refresh other users' cookies asynchronously in the background
   * This runs in parallel and doesn't block the app startup
   */
  private async refreshOtherUsersCookiesAsync(dbManager: DatabaseManager): Promise<void> {
    try {
      // 先取快照再逐个刷新，避免并发删除导致按位置遍历错位/漏刷
      const users = await dbManager.getAllUsers(false);
      if (users.length === 0) {
        hilog.info(DOMAIN, TAG, 'No other users to refresh');
        return;
      }

      hilog.info(DOMAIN, TAG, `Refreshing cookies for ${users.length} other users in background`);
      await Promise.allSettled(users.map((user) => this.refreshSingleUserCookies(dbManager, user)));

      hilog.info(DOMAIN, TAG, 'Background cookie refresh completed');
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Background cookie refresh failed: ${error.message}`);
    }
  }

  /**
   * Refresh a single other user's cookies
   */
  private async refreshSingleUserCookies(dbManager: DatabaseManager, userInfo: UserDataAndId): Promise<void> {
    try {
      const username = userInfo.phone
      const pwd = userInfo.pwd
      const loginBody = ChaoxingUtils.getLoginBody(ChaoxingUtils.encryptByAES(username), pwd)
      const loginResult = await loginFunction.LoginChaoXing(loginBody)
      if (loginResult.ok && loginResult.cookies) {
        await dbManager.updateUser(userInfo.id, { cookies: loginResult.cookies }, false)
        hilog.debug(DOMAIN, TAG, `Refreshed cookies for user ID ${userInfo.id}`);
      } else if (loginResult.credentialError === true) {
        // 仅明确账密错误才删除账号；网络错误/服务器异常保留原数据等待下次重试
        await dbManager.deleteUser(userInfo.id, false)
        hilog.warn(DOMAIN, TAG, `Deleted user ID ${userInfo.id} due to credential error`);
      } else {
        hilog.warn(DOMAIN, TAG, `Skip deleting user ID ${userInfo.id}: ${loginResult.message}`);
      }
    } catch (error) {
      hilog.error(DOMAIN, TAG, `Failed to refresh user ID ${userInfo.id}: ${error.message}`);
    }
  }
}

import { curves, promptAction } from '@kit.ArkUI';
import { bundleManager, common, Want, ConfigurationConstant } from '@kit.AbilityKit';
import { fileIo as fs, picker, fileUri } from '@kit.CoreFileKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { preferences, uniformTypeDescriptor as utd } from '@kit.ArkData';
import { util } from '@kit.ArkTS';
import { systemShare } from '@kit.ShareKit';
import { DatabaseManager } from '../utils/DataBase';
import { MsCaptchaDetector } from '../utils/detector/MsCaptchaDetector';
import { PREF_CUSTOM_SCAN_ENABLED, SETTINGS_PREF_NAME, PREF_LB_SYNC_ENABLED, PREF_LB_DISPLAY_NAME,
  PREF_LB_HIDE_SCHOOL } from '../utils/settingsKeys';
import { checkForUpdate, getUpdateChannel, openDownloadLink, saveOpenDownloadLink, saveUpdateChannel,
  shouldOpenDownloadLink } from '../utils/updateChecker';
import { ChaoxingUtils } from '../utils/utils';
import { LeaderboardReporter } from '../utils/LeaderboardReporter';
import { UpdateDialog } from './UpdateDialog';

const PREF_COLOR_MODE_KEY = 'app_color_mode';
const PREF_MODEL_CAPTCHA_KEY = 'model_captcha_enabled';
// 模型测试结果状态：0 未测试 / 1 通过 / 2 失败
const MODEL_TEST_IDLE = 0;
const MODEL_TEST_PASSED = 1;
const MODEL_TEST_FAILED = 2;
const COLOR_MODE_LABELS = ['自动', '浅色', '深色'];
const UPDATE_CHANNEL_LABELS = ['正式版', '预览版'];
// 沉浸光感材质档位（数值与 SDK 6.1 d.ts 的 hdsMaterial.MaterialLevel 一致）：
// ADAPTIVE=10 跟随系统 / EXQUISITE=0 强 / GENTLE=1 均衡 / SMOOTH=2 弱
const HDS_LEVEL_ADAPTIVE = 10;
const HDS_LEVEL_EXQUISITE = 0;
const HDS_LEVEL_GENTLE = 1;
const HDS_LEVEL_SMOOTH = 2;
const PREF_HDS_LEVEL_KEY = 'hds_material_level';

const HDS_LEVEL_LABELS = ['跟随系统', '强', '均衡', '弱'];
// 通用按压 Q 弹的按键标识(外观三档标签用 0/1/2，其余按钮用以下常量)
const KEY_CLEAR_CACHE = 11;
const KEY_EXPORT_DB = 12;
const KEY_IMPORT_DB = 13;
const KEY_CHANGELOG = 14;
const KEY_GITHUB = 15;
const KEY_MAP_STYLE = 16;

// 应用内更新日志数据结构（来源：rawfile/changelog.json，更新日志只需编辑该文件）
interface ChangelogSection {
  title: string;
  items: string[];
}

interface ChangelogRelease {
  version: string;
  date: string;
  sections: ChangelogSection[];
}

interface ChangelogFile {
  releases: ChangelogRelease[];
}
// 更新日志卡片弹窗：版本徽标 + 分区条目列表 + 底部主按钮，内容超长时滚动
@CustomDialog
struct ChangelogDialog {
  controller?: CustomDialogController
  latest?: ChangelogRelease

  build() {
    Column() {
      Row({ space: 8 }) {
        Text('更新日志')
          .fontSize(20)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.primary_text'))
        Text(`v${this.latest?.version ?? ''}`)
          .fontSize(12)
          .fontColor($r('app.color.selected'))
          .backgroundColor($r('app.color.accent_soft_bg'))
          .padding({ left: 8, right: 8, top: 3, bottom: 3 })
          .borderRadius(10)
      }
      .width('100%')
      Text(this.latest?.date ?? '')
        .fontSize(13)
        .fontColor($r('app.color.secondary_text'))
        .width('100%')
        .margin({ top: 4 })

      Divider()
        .color($r('sys.color.comp_divider'))
        .margin({ top: 12, bottom: 4 })

      Scroll() {
        Column() {
          ForEach(this.latest?.sections ?? [], (section: ChangelogSection) => {
            Column() {
              Text(section.title)
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('app.color.selected'))
                .width('100%')
                .margin({ top: 10, bottom: 4 })
              ForEach(section.items, (item: string) => {
                Row() {
                  Text('•')
                    .fontSize(14)
                    .fontColor($r('app.color.selected'))
                    .margin({ right: 6 })
                  Text(item)
                    .fontSize(14)
                    .fontColor($r('app.color.primary_text'))
                    .lineHeight(20)
                    .layoutWeight(1)
                }
                .alignItems(VerticalAlign.Top)
                .width('100%')
                .margin({ bottom: 4 })
              }, (item: string) => item)
            }
            .width('100%')
          }, (section: ChangelogSection) => section.title)
        }
        .width('100%')
      }
      .width('100%')
      .constraintSize({ maxHeight: '56%' })
      .scrollBar(BarState.Off)
      .margin({ top: 8 })

      Button('知道了')
        .width('100%')
        .height(46)
        .borderRadius(23)
        .fontSize(16)
        .backgroundColor($r('app.color.class_button'))
        .fontColor($r('app.color.text_on_primary'))
        .margin({ top: 16 })
        .onClick(() => { this.controller?.close() })
    }
    .width('88%')
    .padding(20)
    .backgroundColor($r('app.color.dialog'))
    .borderRadius(24)
    .alignItems(HorizontalAlign.Start)
  }
}

/** 排行榜展示名弹窗：只存用户自定义昵称，绝不上传真实姓名 */
@CustomDialog
struct LbDisplayNameDialog {
  controller?: CustomDialogController
  value: string = ''
  onSave: (name: string) => void = () => {}

  @State draft: string = ''

  aboutToAppear() {
    this.draft = this.value
  }

  build() {
    Column() {
      Text('修改展示名称')
        .fontSize(20).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.primary_text')).width('100%')
      Text('排行榜展示名称指在榜单中展示的昵称，留空则使用「****手机号后两位 用户」。修改次日生效，不影响学习通昵称。')
        .fontSize(12).fontColor($r('app.color.secondary_text'))
        .width('100%').lineHeight(18).margin({ top: 10 })
      TextInput({ text: this.draft, placeholder: '****XX 用户' })
        .fontSize(15)
        .fontColor($r('app.color.primary_text'))
        .placeholderColor($r('app.color.text_placeholder'))
        .backgroundColor($r('app.color.text_field_bg'))
        .borderRadius(10)
        .width('100%')
        .margin({ top: 16 })
        .onChange((v: string) => { this.draft = v })
      Row({ space: 12 }) {
        Button('取消')
          .layoutWeight(1).height(44).borderRadius(22)
          .backgroundColor($r('app.color.text_field_bg'))
          .fontColor($r('app.color.primary_text'))
          .onClick(() => { this.controller?.close() })
        Button('保存')
          .layoutWeight(1).height(44).borderRadius(22)
          .backgroundColor($r('app.color.class_button'))
          .fontColor($r('app.color.text_on_primary'))
          .onClick(() => {
            this.onSave(this.draft.trim().slice(0, 32))
            this.controller?.close()
          })
      }
      .width('100%').margin({ top: 20 })
    }
    .width('88%').padding(20).backgroundColor($r('app.color.dialog')).borderRadius(24)
    .alignItems(HorizontalAlign.Start)
  }
}

@Component
export struct SettingsComponent {
  @State version: string = '';
  @State colorModeIndex: number = 0;
  // 外观模式下标，与持久化的 colorModeIndex / hdsMaterialLevel 同步到下方自绘分段条
  // 自绘分段条拖动预览下标：松手前选中背板实时跟随手指，-1 表示无拖动（显示已提交下标）
  @State dragColorIndex: number = -1;
  @State dragHdsIndex: number = -1;
  @State dragChannelIndex: number = -1;
  // 三个分段条的实测宽度（vp），拖动命中计算用；未测到时为 0 直接按点击处理
  private segWidths: number[] = [0, 0, 0];
  // Pan 拖动累计：onTouch Down 记录的起点 x（vp）与最新 offsetX；End 时 fingerList 已空，只能用累计值提交
  private segTouchStartX: number[] = [0, 0, 0];
  private segPanOffset: number[] = [0, 0, 0];
  // 通用按压 Q 弹：当前按下的按钮标识，-1 表示无；按压态保持至抬手或移出按钮区域
  @State pressedKey: number = -1;
  // 各按压目标的尺寸缓存 key->[宽,高]：触控按下后 Move/Up 持续派发给该组件，
  // 移出判定需要组件自身尺寸(onAreaChange 采集)
  private pressAreas: Map<number, number[]> = new Map();
  @State hdsMaterialLevel: number = HDS_LEVEL_GENTLE;
  @State cloudSyncEnabled: boolean = true;
  @State lbDisplayName: string = '';
  @State lbHideSchool: boolean = false;
  @State updateOpenLink: boolean = false;
  @State updateChannel: string = 'stable';
  @State updateChannelIndex: number = 0;
  // 更新渠道切换：正式版取 latest_at，预览版取 uploaded_at，与服务端 channel 参数对齐
  @State isCheckingUpdate: boolean = false;
  // 沉浸光感为 6.1(23) 特性：低版本系统无该材质，设置项随之隐藏
  private readonly supportFloatingBar: boolean = deviceInfo.sdkApiVersion >= 23;
  onImportDone: () => void = () => {};
  private context = getContext(this) as common.UIAbilityContext;
  // 更新日志弹窗控制器：showChangelog 里按需重建（builder 参数在创建时捕获）
  private changelogDialog: CustomDialogController | undefined = undefined;
  // 排行榜展示名弹窗：打开时用当前值重建，保存回调写回偏好
  private lbNameDialog: CustomDialogController | undefined = undefined;
  private updateDialog: CustomDialogController | undefined = undefined;

  async aboutToAppear() {
    this.getVersion();
    await this.loadColorMode();
    await this.loadHdsMaterialLevel();
    await this.loadCloudSync();
    await this.loadLeaderboardPrefs();
    this.updateOpenLink = await shouldOpenDownloadLink(this.context);
    this.updateChannel = await getUpdateChannel(this.context);
    this.updateChannelIndex = this.updateChannel === 'preview' ? 1 : 0;
  }

  async getVersion() {
    try {
      let bundleInfo = await bundleManager.getBundleInfoForSelf(bundleManager.BundleFlag.GET_BUNDLE_INFO_WITH_APPLICATION);
      this.version = bundleInfo.versionName;
    } catch (error) {
      console.error('Failed to get bundle info', error);
      this.version = 'Unknown';
    }
  }

  /** 手动检查更新：仅发现新版本时弹窗；无更新/失败静默 */
  async checkUpdate() {
    if (this.isCheckingUpdate) {
      return;
    }
    this.isCheckingUpdate = true;
    try {
      const release = await checkForUpdate(this.updateChannel);
      if (release === null) {
        promptAction.showToast({ message: '已是最新版本' });
        return;
      }
      const openLink = this.updateOpenLink;
      this.updateDialog = new CustomDialogController({
        builder: UpdateDialog({
          release: release,
          openLink: openLink,
          onAction: () => {
            if (openLink) {
              openDownloadLink(this.context, release.download);
            } else {
              ChaoxingUtils.copyText(release.download);
            }
          }
        }),
        autoCancel: true,
        customStyle: true
      });
      this.updateDialog.open();
    } finally {
      this.isCheckingUpdate = false;
    }
  }

  async saveUpdateOpenLink(open: boolean) {
    this.updateOpenLink = open;
    await saveOpenDownloadLink(this.context, open);
  }

  async setUpdateChannel(index: number) {
    const channel = index === 1 ? 'preview' : 'stable';
    if (channel === this.updateChannel) {
      return;
    }
    animateTo({ duration: 250, curve: Curve.EaseOut }, () => {
      this.updateChannel = channel;
      this.updateChannelIndex = index;
    });
    await saveUpdateChannel(this.context, channel);
  }

  async loadColorMode() {
    try {
      let pref = await preferences.getPreferences(this.context, 'settings');
      const saved = await pref.get(PREF_COLOR_MODE_KEY, 0) as number;
      // 面板打开后用户可能已点选：仅在仍为初始值时回填，避免覆盖刚提交的档位
      if (this.colorModeIndex === 0) {
        this.colorModeIndex = saved;
      }
    } catch (e) {
      if (this.colorModeIndex === 0) {
        this.colorModeIndex = 0;
      }
    }
  }

  async loadHdsMaterialLevel() {
    try {
      let pref = await preferences.getPreferences(this.context, 'settings');
      const saved = await pref.get(PREF_HDS_LEVEL_KEY, HDS_LEVEL_GENTLE) as number;
      // 同 loadColorMode：用户已点选时不回填覆盖
      if (this.hdsMaterialLevel === HDS_LEVEL_GENTLE) {
        this.hdsMaterialLevel = saved;
      }
    } catch (e) {
      if (this.hdsMaterialLevel === HDS_LEVEL_GENTLE) {
        this.hdsMaterialLevel = HDS_LEVEL_GENTLE;
      }
    }
    // 同步到全局：首页页签/标题栏材质实时跟随（@StorageLink 消费同名 key）
    AppStorage.setOrCreate('hdsMaterialLevel', this.hdsMaterialLevel);
  }

  /** 档位值 → 分段條下标：跟随系统/强/均衡/弱 = 10/0/1/2 → 0/1/2/3 */
  private levelToIndex(level: number): number {
    if (level === HDS_LEVEL_ADAPTIVE) {
      return 0;
    }
    return level - HDS_LEVEL_EXQUISITE + 1;
  }

  /** 分段条下标 → 档位值：0/1/2/3 → 10/0/1/2 */
  private indexToLevel(index: number): number {
    if (index === 0) {
      return HDS_LEVEL_ADAPTIVE;
    }
    return index - 1 + HDS_LEVEL_EXQUISITE;
  }
  // 自绘分段条：kb 0 外观 / 1 光感 / 2 渠道。选中态直接读本组件 @State，不走 @Builder 传值参数——bindSheet 里传值参数不刷新，背板会停在旧档。拖动：Pan 以 startX+offsetX 累计定位，onTouch Down 记录起点并预览。
  private segTouchDown(kb: number, counts: number): (event: TouchEvent) => void {
    return (event: TouchEvent) => {
      if (event.type !== TouchType.Down) {
        return;
      }
      const width = this.segWidths[kb];
      const touch = event.touches.length > 0 ? event.touches[0] : event.changedTouches[0];
      if (width <= 0 || !touch) {
        return;
      }
      this.segTouchStartX[kb] = touch.x;
      this.segPanOffset[kb] = 0;
      const idx = Math.max(0, Math.min(counts - 1, Math.floor(touch.x * counts / width)));
      this.setSegPreview(kb, idx);
    };
  }
  private segWidthHandler(kb: number): (_old: Area, area: Area) => void {
    return (_old: Area, area: Area) => {
      this.segWidths[kb] = area.width as number;
    };
  }
  private segCommitted(kb: number): number {
    if (kb === 0) {
      return this.colorModeIndex;
    }
    if (kb === 1) {
      return this.levelToIndex(this.hdsMaterialLevel);
    }
    return this.updateChannelIndex;
  }
  private segPreview(kb: number): number {
    if (kb === 0) {
      return this.dragColorIndex;
    }
    if (kb === 1) {
      return this.dragHdsIndex;
    }
    return this.dragChannelIndex;
  }
  private setSegPreview(kb: number, idx: number): void {
    if (kb === 0) {
      this.dragColorIndex = idx;
    } else if (kb === 1) {
      this.dragHdsIndex = idx;
    } else {
      this.dragChannelIndex = idx;
    }
  }
  private segCommit(kb: number, idx: number): void {
    if (kb === 0) {
      this.setColorMode(idx);
    } else if (kb === 1) {
      this.setHdsMaterialLevel(this.indexToLevel(idx));
    } else {
      this.setUpdateChannel(idx);
    }
  }

  async setHdsMaterialLevel(level: number) {
    if (level === this.hdsMaterialLevel) {
      return;
    }
    animateTo({ duration: 250, curve: Curve.EaseOut }, () => {
      this.hdsMaterialLevel = level;
    });
    AppStorage.setOrCreate('hdsMaterialLevel', level);
    try {
      let pref = await preferences.getPreferences(this.context, 'settings');
      await pref.put(PREF_HDS_LEVEL_KEY, level);
      await pref.flush();
    } catch (e) {
      console.error('Failed to save hds material level', e);
    }
  }

  /** 云端排行榜同步开关：偏好持久化 + 经 AppStorage 下发给 LeaderboardReporter（默认开启） */
  async loadCloudSync() {
    try {
      let pref = await preferences.getPreferences(this.context, SETTINGS_PREF_NAME);
      this.cloudSyncEnabled = await pref.get(PREF_LB_SYNC_ENABLED, true) as boolean;
    } catch (e) {
      this.cloudSyncEnabled = true;
    }
    AppStorage.setOrCreate('lbSyncEnabled', this.cloudSyncEnabled);
  }

  async saveCloudSync(enabled: boolean) {
    this.cloudSyncEnabled = enabled;
    AppStorage.setOrCreate('lbSyncEnabled', enabled);
    try {
      let pref = await preferences.getPreferences(this.context, SETTINGS_PREF_NAME);
      await pref.put(PREF_LB_SYNC_ENABLED, enabled);
      await pref.flush();
    } catch (e) {
      console.error('Failed to save cloud sync switch', e);
    }
    // 刚打开开关时当天还没传过就立即补传；传过则由按日去重跳过
    if (enabled) {
      LeaderboardReporter.autoSyncNewRecords(this.context);
    }
  }

  /** 排行榜展示名 / 隐藏学校：与 LeaderboardReporter 共用同一份偏好键 */
  async loadLeaderboardPrefs() {
    try {
      let pref = await preferences.getPreferences(this.context, SETTINGS_PREF_NAME);
      this.lbDisplayName = await pref.get(PREF_LB_DISPLAY_NAME, '') as string;
      this.lbHideSchool = await pref.get(PREF_LB_HIDE_SCHOOL, false) as boolean;
    } catch (e) {
      console.error('Failed to load leaderboard prefs', e);
    }
  }

  async saveDisplayName(name: string) {
    const trimmed = name.trim().slice(0, 32);
    this.lbDisplayName = trimmed;
    try {
      let pref = await preferences.getPreferences(this.context, SETTINGS_PREF_NAME);
      await pref.put(PREF_LB_DISPLAY_NAME, trimmed);
      await pref.flush();
    } catch (e) {
      console.error('Failed to save display name', e);
    }
  }

  async saveHideSchool(hide: boolean) {
    this.lbHideSchool = hide;
    try {
      let pref = await preferences.getPreferences(this.context, SETTINGS_PREF_NAME);
      await pref.put(PREF_LB_HIDE_SCHOOL, hide);
      await pref.flush();
    } catch (e) {
      console.error('Failed to save hide school', e);
    }
  }

  async setColorMode(index: number) {
    animateTo({ duration: 250, curve: Curve.EaseOut }, () => {
      this.colorModeIndex = index;
    });
    try {
      let pref = await preferences.getPreferences(this.context, 'settings');
      await pref.put(PREF_COLOR_MODE_KEY, index);
      await pref.flush();
    } catch (e) {
      console.error('Failed to save color mode', e);
    }

    let mode: ConfigurationConstant.ColorMode;
    if (index === 0) {
      mode = ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
    } else if (index === 1) {
      mode = ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
    } else {
      mode = ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    }
    try {
      this.context.setColorMode(mode);
    } catch (e) {
      console.error('Failed to apply color mode', e);
    }
  }

  async clearCache() {
    try {
      let cacheDir = this.context.cacheDir;
      let filenames = await fs.listFile(cacheDir);
      for (let filename of filenames) {
        let path = cacheDir + '/' + filename;
        try {
          let stat = await fs.stat(path);
          if (stat.isDirectory()) {
            await fs.rmdir(path);
          } else {
            await fs.unlink(path);
          }
        } catch (e) {
          // Ignore individual file errors
        }
      }
      promptAction.showToast({ message: '缓存已清除' });
    } catch (error) {
      console.error('Failed to clear cache', error);
      promptAction.showToast({ message: '清除缓存失败' });
    }
  }

  confirmClearCache() {
    AlertDialog.show({
      message: '确定清除缓存吗？临时文件与图片缓存将被删除。',
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '清除',
        fontColor: $r('app.color.unsignable'),
        action: () => {
          this.clearCache()
        }
      }
    });
  }

  /**
   * 清理地图相关缓存资源：
   * - filesDir/map-style：旧版内置底图样式（约 100MB；现已改用瓦片底图，仅清理历史残留）
   * - cacheDir/maptiles：瓦片磁盘缓存（上限 4MB，LRU 自动淘汰）
   * 删除后不影响功能：下次使用地图选点时按需重新下载。
   */
  async clearMapResources() {
    const mapStyleDir = this.context.filesDir + '/map-style';
    const tileCacheDir = this.context.cacheDir + '/maptiles';
    const mapSdkCache = this.context.cacheDir + '/rdb';
    try {
      let cleaned = 0;
      if (await fs.access(mapStyleDir)) {
        await fs.rmdir(mapStyleDir);
        cleaned++;
      }
      if (await fs.access(tileCacheDir)) {
        await fs.rmdir(tileCacheDir);
        cleaned++;
      }
      if (await fs.access(mapSdkCache)) {
        // 华为 MapKit 底图瓦片缓存（SateLlite.db）；现已弃用 MapKit，仅清理历史残留
        await fs.rmdir(mapSdkCache);
        cleaned++;
      }
      if (cleaned === 0) {
        promptAction.showToast({ message: '地图缓存为空，无需清理' });
      } else {
        promptAction.showToast({ message: '已清理，下次使用地图选点时会按需重新下载' });
      }
    } catch (error) {
      console.error('Failed to clear map resources', error);
      promptAction.showToast({ message: '清理地图资源失败' });
    }
  }

  confirmClearMapResources() {
    AlertDialog.show({
      message: '确定清理地图缓存资源吗？包括旧版底图样式（约 100MB）与瓦片缓存（上限 4MB）。清理后不影响功能，使用地图选点时会按需重新下载。',
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '清理',
        fontColor: $r('app.color.unsignable'),
        action: () => {
          this.clearMapResources()
        }
      }
    });
  }

  async exportDatabase() {
    try {
      const dbManager = DatabaseManager.getInstance();
      const jsonData = await dbManager.exportToJSON();

      const tempPath = this.context.cacheDir + '/chaoxing_backup.json';
      const encoder = new util.TextEncoder();
      const uint8 = encoder.encode(jsonData);
      const ff = await fs.open(tempPath, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY);
      await fs.write(ff.fd, uint8.buffer);
      await fs.close(ff);

      const uriObj = new fileUri.FileUri(tempPath);
      let shareData = new systemShare.SharedData({
        utd: utd.UniformDataType.PLAIN_TEXT,
        uri: uriObj.toString(),
        title: '导出数据库',
        description: '超星签到助手数据库备份',
        label: '数据库备份'
      });

      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      let controller = new systemShare.ShareController(shareData);
      controller.show(ctx, {
        selectionMode: systemShare.SelectionMode.SINGLE,
        previewMode: systemShare.SharePreviewMode.DETAIL
      }).catch((error: BusinessError) => {
        console.error('Share error', JSON.stringify(error));
        promptAction.showToast({ message: '分享失败' });
      });

      promptAction.showToast({ message: '数据库已导出，请选择保存位置' });
    } catch (error) {
      const err = error as BusinessError;
      promptAction.showToast({ message: `导出失败: ${err.code} ${err.message}` });
    }
  }

  async importDatabase() {
    try {
      const selectOptions = new picker.DocumentSelectOptions();
      selectOptions.maxSelectNumber = 1;
      const documentPicker = new picker.DocumentViewPicker();
      const uris = await documentPicker.select(selectOptions);

      if (!uris || uris.length === 0) {
        return;
      }

      const uri = uris[0];
      const statInfo = await fs.stat(uri);
      const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
      const arrayBuffer = new ArrayBuffer(statInfo.size);
      await fs.read(file.fd, arrayBuffer);
      await fs.close(file);

      const decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      const jsonData = decoder.decodeWithStream(new Uint8Array(arrayBuffer), { stream: false });

      const dbManager = DatabaseManager.getInstance();
      const result = await dbManager.importFromJSON(jsonData);

      if (result.success) {
        promptAction.showToast({ message: result.message });
        this.onImportDone();
      } else {
        promptAction.showToast({ message: result.message });
      }
    } catch (error) {
      console.error('Import failed', JSON.stringify(error));
      promptAction.showToast({ message: '导入失败：文件读取错误' });
    }
  }

  openUrl(url: string) {
    let want: Want = {
      action: 'ohos.want.action.viewData',
      entities: ['entity.system.browsable'],
      uri: url
    };
    this.context.startAbility(want).catch((err: BusinessError) => {
      console.error('Failed to open URL', err);
      promptAction.showToast({ message: '无法打开链接' });
    });
  }

  /**
   * 从 rawfile/changelog.json 加载更新日志并以卡片弹窗展示最新版本
   * 新增版本时只需在 changelog.json 的 releases 数组头部追加一条，无需改代码
   */
  async showChangelog() {
    try {
      const raw = await this.context.resourceManager.getRawFileContent('changelog.json');
      const text = util.TextDecoder.create('utf-8', { ignoreBOM: true })
        .decodeWithStream(raw, { stream: false });
      const file = JSON.parse(text) as ChangelogFile;
      if (!file.releases || file.releases.length === 0) {
        throw new Error('changelog.json has no releases');
      }
      const latest = file.releases[0];
      this.changelogDialog = new CustomDialogController({
        builder: ChangelogDialog({ latest: latest }),
        autoCancel: true,
        customStyle: true
      });
      this.changelogDialog.open();
    } catch (error) {
      console.error('Failed to load changelog', JSON.stringify(error));
      AlertDialog.show({
        title: '更新日志',
        message: '更新日志加载失败',
        confirm: { value: '知道了', action: () => {} }
      });
    }
  }

  private showDisplayNameDialog() {
    this.lbNameDialog = new CustomDialogController({
      builder: LbDisplayNameDialog({
        value: this.lbDisplayName,
        onSave: (name: string) => { this.saveDisplayName(name) }
      }),
      autoCancel: true,
      customStyle: true
    });
    this.lbNameDialog.open();
  }

  @Builder
  SectionHeader(title: string) {
    Text(title)
      .fontSize(14)
      .fontColor($r('app.color.secondary_text'))
      .width('100%')
      .margin({ bottom: 8, left: 4 })
  }

  @Builder
  SettingsDivider() {
    Divider()
      .color($r('sys.color.comp_divider'))
      .margin({ left: 16, right: 16 })
  }

  /** 通用栏行文案:标题 + 可选副标题 */
  @Builder
  SettingTexts(title: string, subtitle: string) {
    Column() {
      Text(title)
        .fontSize(16)
        .fontColor($r('app.color.primary_text'))
      if (subtitle !== '') {
        Text(subtitle)
          .fontSize(12)
          .fontColor($r('app.color.secondary_text'))
          .margin({ top: 2 })
      }
    }
    .alignItems(HorizontalAlign.Start)
    .layoutWeight(1)
  }

  @Builder
  Chevron() {
    Image($r('app.media.arrow_right')) .draggable(false)
      .width(14).height(14)
      .fillColor($r('app.color.icon'))
  }

  /** 采集按压目标自身尺寸，供"移出按钮区域"命中检测 */
  private pressAreaHandler(key: number): (_old: Area, area: Area) => void {
    return (_old: Area, area: Area) => {
      this.pressAreas.set(key, [area.width as number, area.height as number]);
    };
  }

  /** 通用按压触控(与用户中心图钉按钮同机制)：按下进入按压态并保持到抬手/移出
   *  按钮边界。不能用"非 Down 即定时复位"的写法：按住时手指微抖会持续产生
   *  Move 事件被误判成抬手，按压动画刚播完就被复位，看起来"一按完就弹回" */
  private pressTouchHandler(key: number): (event: TouchEvent) => void {
    return (event: TouchEvent) => {
      if (event.type === TouchType.Down) {
        this.pressedKey = key;
      } else if (event.type === TouchType.Up || event.type === TouchType.Cancel) {
        this.pressedKey = -1;
      } else if (event.type === TouchType.Move && this.pressedKey === key) {
        const size = this.pressAreas.get(key);
        if (!size) {
          return;
        }
        const t = event.touches[0];
        if (t.x < 0 || t.y < 0 || t.x > size[0] || t.y > size[1]) {
          this.pressedKey = -1;
        }
      }
    };
  }

  build() {
    Column() {
      // 半屏弹层拖拽指示条
      Column()
        .width(36).height(4).borderRadius(2)
        .margin({ top: 10 })

      Text('设置')
        .fontSize(24).fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.primary_text'))
        .width('100%').textAlign(TextAlign.Start)
        .padding({ left: 20, top: 12, bottom: 16 })

      List({ space: 16 }) {
        // 外观：官方分段按钮切换 自动/浅色/深色
        ListItem() {
          Column() {
            this.SectionHeader('外观')
            Column() {
              Row() {
                ForEach(COLOR_MODE_LABELS, (label: string, idx: number) => {
                  Text(label)
                    .fontSize(14)
                    .fontColor((this.segPreview(0) >= 0 ? this.segPreview(0) : this.segCommitted(0)) === idx ? $r('app.color.primary_text') : $r('app.color.secondary_text'))
                    .textAlign(TextAlign.Center)
                    .layoutWeight(1)
                    .height(36)
                    .backgroundColor((this.segPreview(0) >= 0 ? this.segPreview(0) : this.segCommitted(0)) === idx ? $r('app.color.card_background') : Color.Transparent)
                    .borderRadius(18)
                    .animation({ duration: 250, curve: Curve.EaseOut })
                    .onClick(() => { this.segCommit(0, idx); })
                }, (label: string) => label)
              }
              .width('100%')
              .height(40)
              .padding({ left: 3, right: 3, top: 2, bottom: 2 })
              .backgroundColor($r('app.color.segment_track'))
              .borderRadius(20)
              .onAreaChange(this.segWidthHandler(0))
              .onTouch(this.segTouchDown(0, COLOR_MODE_LABELS.length))
              .gesture(PanGesture({ direction: PanDirection.Horizontal })
                .onActionStart((event: GestureEvent) => {
                  const width = this.segWidths[0];
                  if (width <= 0) {
                    return;
                  }
                  if (this.segTouchStartX[0] === 0 && event.fingerList.length > 0) {
                    this.segTouchStartX[0] = event.fingerList[0].localX;
                  }
                  this.segPanOffset[0] = 0;
                  const idx = Math.max(0, Math.min(COLOR_MODE_LABELS.length - 1, Math.floor(this.segTouchStartX[0] * COLOR_MODE_LABELS.length / width)));
                  this.setSegPreview(0, idx);
                })
                .onActionUpdate((event: GestureEvent) => {
                  const width = this.segWidths[0];
                  if (width <= 0) {
                    return;
                  }
                  this.segPanOffset[0] = event.offsetX;
                  const idx = Math.max(0, Math.min(COLOR_MODE_LABELS.length - 1, Math.floor((this.segTouchStartX[0] + event.offsetX) * COLOR_MODE_LABELS.length / width)));
                  this.setSegPreview(0, idx);
                })
                .onActionEnd((event: GestureEvent) => {
                  const width = this.segWidths[0];
                  const offsetX = Math.abs(event.offsetX) > 0.01 ? event.offsetX : this.segPanOffset[0];
                  this.setSegPreview(0, -1);
                  if (width <= 0) {
                    return;
                  }
                  const idx = Math.max(0, Math.min(COLOR_MODE_LABELS.length - 1, Math.floor((this.segTouchStartX[0] + offsetX) * COLOR_MODE_LABELS.length / width)));
                  if (idx !== this.segCommitted(0)) {
                    this.segCommit(0, idx);
                  }
                })
                .onActionCancel(() => { this.setSegPreview(0, -1); }))
            }
            .width('100%')
            .padding({ left: 12, right: 12, top: 10, bottom: 10 })
            .backgroundColor($r('app.color.card_background'))
            .borderRadius(16)

            if (this.supportFloatingBar) {
              // 沉浸光感：官方分段按钮，档位经 AppStorage 实时下发到首页页签与标题栏
              Column() {
                Text('沉浸光感')
                  .fontSize(16).fontColor($r('app.color.primary_text'))
                  .width('100%')
                Text('页签与标题栏的光感材质强弱')
                  .fontSize(12).fontColor($r('app.color.secondary_text'))
                  .width('100%').margin({ top: 2 })
                                Row() {
                  ForEach(HDS_LEVEL_LABELS, (label: string, idx: number) => {
                    Text(label)
                      .fontSize(14)
                      .fontColor((this.segPreview(1) >= 0 ? this.segPreview(1) : this.segCommitted(1)) === idx ? $r('app.color.primary_text') : $r('app.color.secondary_text'))
                      .textAlign(TextAlign.Center)
                      .layoutWeight(1)
                      .height(36)
                      .backgroundColor((this.segPreview(1) >= 0 ? this.segPreview(1) : this.segCommitted(1)) === idx ? $r('app.color.card_background') : Color.Transparent)
                      .borderRadius(18)
                      .animation({ duration: 250, curve: Curve.EaseOut })
                      .onClick(() => { this.segCommit(1, idx); })
                  }, (label: string) => label)
                }
                .width('100%')
                .height(40)
                .padding({ left: 3, right: 3, top: 2, bottom: 2 })
                .backgroundColor($r('app.color.segment_track'))
                .borderRadius(20)
                .onAreaChange(this.segWidthHandler(1))
                .onTouch(this.segTouchDown(1, HDS_LEVEL_LABELS.length))
                .gesture(PanGesture({ direction: PanDirection.Horizontal })
                  .onActionStart((event: GestureEvent) => {
                    const width = this.segWidths[1];
                    if (width <= 0) {
                      return;
                    }
                    if (this.segTouchStartX[1] === 0 && event.fingerList.length > 0) {
                      this.segTouchStartX[1] = event.fingerList[0].localX;
                    }
                    this.segPanOffset[1] = 0;
                    const idx = Math.max(0, Math.min(HDS_LEVEL_LABELS.length - 1, Math.floor(this.segTouchStartX[1] * HDS_LEVEL_LABELS.length / width)));
                    this.setSegPreview(1, idx);
                  })
                  .onActionUpdate((event: GestureEvent) => {
                    const width = this.segWidths[1];
                    if (width <= 0) {
                      return;
                    }
                    this.segPanOffset[1] = event.offsetX;
                    const idx = Math.max(0, Math.min(HDS_LEVEL_LABELS.length - 1, Math.floor((this.segTouchStartX[1] + event.offsetX) * HDS_LEVEL_LABELS.length / width)));
                    this.setSegPreview(1, idx);
                  })
                  .onActionEnd((event: GestureEvent) => {
                    const width = this.segWidths[1];
                    const offsetX = Math.abs(event.offsetX) > 0.01 ? event.offsetX : this.segPanOffset[1];
                    this.setSegPreview(1, -1);
                    if (width <= 0) {
                      return;
                    }
                    const idx = Math.max(0, Math.min(HDS_LEVEL_LABELS.length - 1, Math.floor((this.segTouchStartX[1] + offsetX) * HDS_LEVEL_LABELS.length / width)));
                    if (idx !== this.segCommitted(1)) {
                      this.segCommit(1, idx);
                    }
                  })
                  .onActionCancel(() => { this.setSegPreview(1, -1); }))
                .margin({ top: 12 })
              }
              .width('100%')
              .padding({ left: 12, right: 12, top: 13, bottom: 13 })
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(16)
              .margin({ top: 12 })
            }
          }
        }

        // 实验性功能已迁入调试面板：设置页只保留说明与入口
        ListItem() {
          Column() {
            this.SectionHeader('高级 / 实验性')
            Column() {
              Row() {
                this.SettingTexts('实验性功能', '新版扫码器、模型自动验证等已移至调试面板')
                Image($r('app.media.arrow_right'))
                  .draggable(false)
                  .width(16).height(16)
                  .fillColor($r('app.color.unselected'))
                  .margin({ right: 16 })
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .onClick(() => {
                promptAction.showToast({ message: '长按首页头像进入调试面板' })
              })
            }
            .backgroundColor($r('app.color.card_background'))
            .borderRadius(16)
          }
        }

        // 排行榜：每日匿名聚合上报（仅主用户）+ 展示名 / 隐藏学校
        ListItem() {
          Column() {
            this.SectionHeader('排行榜')
            Column() {
              Row() {
                this.SettingTexts('云端同步', '每日聚合上传主用户签到次数，不上传姓名与课程信息')
                Toggle({ type: ToggleType.Switch, isOn: this.cloudSyncEnabled })
                  .selectedColor($r('app.color.selected'))
                  .onChange((value: boolean) => {
                    // sheet 每次打开都会重建本组件，程序化回填同样触发 onChange；
                    // 回填值必然与当前状态一致，用户真实拨动才会相异
                    if (value === this.cloudSyncEnabled) {
                      return;
                    }
                    this.saveCloudSync(value)
                  })
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              this.SettingsDivider()
              Row() {
                this.SettingTexts('展示名称', this.lbDisplayName || '****手机号后两位 用户')
                Text('修改')
                  .fontSize(14).fontColor($r('app.color.selected'))
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .onClick(() => { this.showDisplayNameDialog() })
              this.SettingsDivider()
              Row() {
                this.SettingTexts('隐藏学校信息', '榜单只显示「已隐藏学校信息」')
                Toggle({ type: ToggleType.Switch, isOn: this.lbHideSchool })
                  .selectedColor($r('app.color.selected'))
                  .onChange((value: boolean) => {
                    if (value === this.lbHideSchool) {
                      return;
                    }
                    this.saveHideSchool(value)
                  })
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
            }
            .backgroundColor($r('app.color.card_background'))
            .borderRadius(16)
          }
        }

        // 通用：两行式设置行(标题 + 说明)
        ListItem() {
          Column() {
            this.SectionHeader('通用')
            Column() {
              Row() {
                this.SettingTexts('版本', '当前应用版本')
                Text(this.version)
                  .fontSize(14)
                  .fontColor($r('app.color.secondary_text'))
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('检查更新', '检查是否有新版本')
                Text(this.isCheckingUpdate ? '检查中…' : '检查')
                  .fontSize(14).fontColor($r('app.color.selected'))
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .onClick(() => { this.checkUpdate() })

              this.SettingsDivider()

              Column() {
                Row() {
                  this.SettingTexts('更新渠道', '正式版为默认；预览版为测试包，可能不稳定')
                }
                .width('100%')
                                Row() {
                  ForEach(UPDATE_CHANNEL_LABELS, (label: string, idx: number) => {
                    Text(label)
                      .fontSize(14)
                      .fontColor((this.segPreview(2) >= 0 ? this.segPreview(2) : this.segCommitted(2)) === idx ? $r('app.color.primary_text') : $r('app.color.secondary_text'))
                      .textAlign(TextAlign.Center)
                      .layoutWeight(1)
                      .height(36)
                      .backgroundColor((this.segPreview(2) >= 0 ? this.segPreview(2) : this.segCommitted(2)) === idx ? $r('app.color.card_background') : Color.Transparent)
                      .borderRadius(18)
                      .animation({ duration: 250, curve: Curve.EaseOut })
                      .onClick(() => { this.segCommit(2, idx); })
                  }, (label: string) => label)
                }
                .width('100%')
                .height(40)
                .padding({ left: 3, right: 3, top: 2, bottom: 2 })
                .backgroundColor($r('app.color.segment_track'))
                .borderRadius(20)
                .onAreaChange(this.segWidthHandler(2))
                .onTouch(this.segTouchDown(2, UPDATE_CHANNEL_LABELS.length))
                .gesture(PanGesture({ direction: PanDirection.Horizontal })
                  .onActionStart((event: GestureEvent) => {
                    const width = this.segWidths[2];
                    if (width <= 0) {
                      return;
                    }
                    if (this.segTouchStartX[2] === 0 && event.fingerList.length > 0) {
                      this.segTouchStartX[2] = event.fingerList[0].localX;
                    }
                    this.segPanOffset[2] = 0;
                    const idx = Math.max(0, Math.min(UPDATE_CHANNEL_LABELS.length - 1, Math.floor(this.segTouchStartX[2] * UPDATE_CHANNEL_LABELS.length / width)));
                    this.setSegPreview(2, idx);
                  })
                  .onActionUpdate((event: GestureEvent) => {
                    const width = this.segWidths[2];
                    if (width <= 0) {
                      return;
                    }
                    this.segPanOffset[2] = event.offsetX;
                    const idx = Math.max(0, Math.min(UPDATE_CHANNEL_LABELS.length - 1, Math.floor((this.segTouchStartX[2] + event.offsetX) * UPDATE_CHANNEL_LABELS.length / width)));
                    this.setSegPreview(2, idx);
                  })
                  .onActionEnd((event: GestureEvent) => {
                    const width = this.segWidths[2];
                    const offsetX = Math.abs(event.offsetX) > 0.01 ? event.offsetX : this.segPanOffset[2];
                    this.setSegPreview(2, -1);
                    if (width <= 0) {
                      return;
                    }
                    const idx = Math.max(0, Math.min(UPDATE_CHANNEL_LABELS.length - 1, Math.floor((this.segTouchStartX[2] + offsetX) * UPDATE_CHANNEL_LABELS.length / width)));
                    if (idx !== this.segCommitted(2)) {
                      this.segCommit(2, idx);
                    }
                  })
                  .onActionCancel(() => { this.setSegPreview(2, -1); }))
                .margin({ top: 10 })
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('直接打开下载链接', '关闭时更新弹窗提供复制下载链接按钮')
                Toggle({ type: ToggleType.Switch, isOn: this.updateOpenLink })
                  .selectedColor($r('app.color.selected'))
                  .onChange((value: boolean) => {
                    if (value === this.updateOpenLink) {
                      return;
                    }
                    this.saveUpdateOpenLink(value)
                  })
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('清除缓存', '清理临时文件与图片缓存')
                this.Chevron()
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .scale({
                x: this.pressedKey === KEY_CLEAR_CACHE ? 0.97 : 1,
                y: this.pressedKey === KEY_CLEAR_CACHE ? 0.97 : 1
              })
              .animation({ duration: 300, curve: curves.interpolatingSpring(0, 1, 328, 28) })
              .onAreaChange(this.pressAreaHandler(KEY_CLEAR_CACHE))
              .onTouch(this.pressTouchHandler(KEY_CLEAR_CACHE))
              .onClick(() => {
                this.confirmClearCache()
              })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('清理地图资源', '清理旧版底图样式与瓦片缓存（地图选点按需重新下载）')
                this.Chevron()
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .scale({
                x: this.pressedKey === KEY_MAP_STYLE ? 0.97 : 1,
                y: this.pressedKey === KEY_MAP_STYLE ? 0.97 : 1
              })
              .animation({ duration: 300, curve: curves.interpolatingSpring(0, 1, 328, 28) })
              .onAreaChange(this.pressAreaHandler(KEY_MAP_STYLE))
              .onTouch(this.pressTouchHandler(KEY_MAP_STYLE))
              .onClick(() => {
                this.confirmClearMapResources()
              })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('导出数据库', '备份用户数据为 JSON 文件')
                this.Chevron()
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .scale({
                x: this.pressedKey === KEY_EXPORT_DB ? 0.97 : 1,
                y: this.pressedKey === KEY_EXPORT_DB ? 0.97 : 1
              })
              .animation({ duration: 300, curve: curves.interpolatingSpring(0, 1, 328, 28) })
              .onAreaChange(this.pressAreaHandler(KEY_EXPORT_DB))
              .onTouch(this.pressTouchHandler(KEY_EXPORT_DB))
              .onClick(() => {
                this.exportDatabase()
              })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('导入数据库', '从 JSON 备份文件恢复数据')
                this.Chevron()
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .scale({
                x: this.pressedKey === KEY_IMPORT_DB ? 0.97 : 1,
                y: this.pressedKey === KEY_IMPORT_DB ? 0.97 : 1
              })
              .animation({ duration: 300, curve: curves.interpolatingSpring(0, 1, 328, 28) })
              .onAreaChange(this.pressAreaHandler(KEY_IMPORT_DB))
              .onTouch(this.pressTouchHandler(KEY_IMPORT_DB))
              .onClick(() => {
                this.importDatabase()
              })

              this.SettingsDivider()

              Row() {
                this.SettingTexts('更新日志', '查看最近的更新内容')
                this.Chevron()
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .scale({
                x: this.pressedKey === KEY_CHANGELOG ? 0.97 : 1,
                y: this.pressedKey === KEY_CHANGELOG ? 0.97 : 1
              })
              .animation({ duration: 300, curve: curves.interpolatingSpring(0, 1, 328, 28) })
              .onAreaChange(this.pressAreaHandler(KEY_CHANGELOG))
              .onTouch(this.pressTouchHandler(KEY_CHANGELOG))
              .onClick(() => {
                this.showChangelog()
              })

              this.SettingsDivider()

              Row() {
                Image($r('app.media.github')) .draggable(false)
                  .width(20).height(20).margin({ right: 10 })
                  .fillColor($r('app.color.primary_text'))
                this.SettingTexts('项目地址', '在 GitHub 上查看源码')
                this.Chevron()
              }
              .width('100%').padding({ left: 16, right: 16, top: 13, bottom: 13 })
              .scale({
                x: this.pressedKey === KEY_GITHUB ? 0.97 : 1,
                y: this.pressedKey === KEY_GITHUB ? 0.97 : 1
              })
              .animation({ duration: 300, curve: curves.interpolatingSpring(0, 1, 328, 28) })
              .onAreaChange(this.pressAreaHandler(KEY_GITHUB))
              .onTouch(this.pressTouchHandler(KEY_GITHUB))
              .onClick(() => {
                this.openUrl('https://github.com/ASCII-58/chaoxingsignfacker')
              })
            }
            .backgroundColor($r('app.color.card_background'))
            .borderRadius(16)
          }
        }
      }
      .width('100%').layoutWeight(1)
      .padding({ left: 16, right: 16})
      .scrollBar(BarState.Off)
      .edgeEffect(EdgeEffect.Spring)
    }
    .width('100%').height('100%')
    .backgroundColor(Color.Transparent)
  }
}

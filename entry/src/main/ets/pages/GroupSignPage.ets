import { hilog } from '@kit.PerformanceAnalysisKit';
import { promptAction } from '@kit.ArkUI';
import { DatabaseManager, UserDataAndId } from '../utils/DataBase';
import { GroupSignActivity, ImConfig, ImGroup, fetchGroupSignActivities,
  getEasemobConfig, getEasemobIMGroups } from '../utils/imHelper';
import { loginFunction } from '../utils/Login';

const TAG = 'GroupSignPage';
const DOMAIN = 0x0019;

@Builder
export function initGroupSign(name: string, cookies: string) {
  GroupSignPage({ cookies: cookies })
}

interface GroupEntry {
  key: string;
  name: string;
  groups: ImGroup[];
}

@Component
struct GroupSignPage {
  @State cookies: string = '';
  @State groups: ImGroup[] = [];
  @State searchQuery: string = '';
  @State selectedGroups: ImGroup[] = [];
  @State activities: GroupSignActivity[] = [];
  @State loading: boolean = true;
  @State errorText: string = '';
  @State detailLoading: boolean = false;
  @State detailError: string = '';
  private config: ImConfig | null = null;
  private pathInfos: NavPathStack = new NavPathStack();

  async aboutToAppear(): Promise<void> {
    await this.loadGroups();
  }

  private async resolveCookies(): Promise<string> {
    if (this.cookies !== '') {
      return this.cookies;
    }
    const host = await DatabaseManager.getInstance().getUserByPosition(1, true) as UserDataAndId;
    return host.cookies;
  }

  private async ensureConfig(): Promise<ImConfig> {
    if (this.config !== null) {
      return this.config;
    }
    const user = await loginFunction.getUserInfo(await this.resolveCookies());
    if (user.uid === 0 || !user.imEncryptedPassword) {
      throw new Error('未能获取 IM 凭据，请重新登录学习通');
    }
    this.config = await getEasemobConfig(user.uid, user.imEncryptedPassword);
    return this.config;
  }

  private async loadGroups(): Promise<void> {
    this.loading = true;
    this.errorText = '';
    try {
      const config = await this.ensureConfig();
      this.groups = await getEasemobIMGroups(config);
    } catch (e) {
      this.errorText = (e as Error).message || '获取群聊列表失败';
      hilog.error(DOMAIN, TAG, `load groups failed: ${this.errorText}`);
    } finally {
      this.loading = false;
    }
  }

  private groupedEntries(): GroupEntry[] {
    const byName: Map<string, ImGroup[]> = new Map();
    for (const group of this.groups) {
      const list = byName.get(group.name);
      if (list !== undefined) {
        list.push(group);
      } else {
        byName.set(group.name, [group]);
      }
    }
    const entries: GroupEntry[] = [];
    for (const name of byName.keys()) {
      const list = byName.get(name) as ImGroup[];
      const entry: GroupEntry = { key: name, name: name, groups: list };
      entries.push(entry);
    }
    return entries;
  }

  private async openGroup(groups: ImGroup[]): Promise<void> {
    this.selectedGroups = groups;
    this.activities = [];
    this.detailError = '';
    this.detailLoading = true;
    try {
      const config = await this.ensureConfig();
      this.activities = await fetchGroupSignActivities(config, groups, await this.resolveCookies());
    } catch (e) {
      this.detailError = (e as Error).message || '获取群聊签到记录失败';
      hilog.error(DOMAIN, TAG, `load group activities failed: ${this.detailError}`);
    } finally {
      this.detailLoading = false;
    }
  }

  private openActivity(activity: GroupSignActivity): void {
    if (activity.isUnsupportedLegacySign) {
      promptAction.showToast({ message: '暂不支持旧版群聊签到' });
      return;
    }
    this.pathInfos.pushPath({ name: 'SignerPage', param: activity.activityInfo });
  }

  @Builder
  GroupListContent() {
    Column() {
      if (this.loading) {
        Column() {
          LoadingProgress().width(40).height(40)
          Text('正在加载群聊，请耐心等待...')
            .fontSize(13).fontColor($r('app.color.secondary_text')).margin({ top: 12 })
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.errorText !== '') {
        Column() {
          Text(this.errorText).fontSize(14).fontColor($r('app.color.secondary_text'))
            .textAlign(TextAlign.Center).padding({ left: 24, right: 24 })
          Button('重试').margin({ top: 16 }).onClick(() => this.loadGroups())
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.groups.length === 0) {
        Text('暂无群聊，请检查登录的学习通账号是否正确')
          .fontSize(14).fontColor($r('app.color.secondary_text'))
          .width('100%').layoutWeight(1).textAlign(TextAlign.Center)
      } else {
        TextInput({ placeholder: '搜索群聊名称', text: this.searchQuery })
          .width('100%').height(40).margin({ bottom: 8 })
          .onChange((value: string) => { this.searchQuery = value; })
        List() {
          ForEach(this.groupedEntries().filter((entry: GroupEntry) =>
            entry.name.toLowerCase().includes(this.searchQuery.toLowerCase())),
            (entry: GroupEntry) => {
              ListItem() {
                Row() {
                  Column() {
                    Text(entry.name).fontSize(15).fontWeight(FontWeight.Medium)
                      .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (entry.groups.length > 1) {
                      Text(`共 ${entry.groups.length} 个同名群`)
                        .fontSize(11).fontColor($r('app.color.secondary_text')).margin({ top: 2 })
                    }
                  }.layoutWeight(1).alignItems(HorizontalAlign.Start)
                  Text('›').fontSize(20).fontColor($r('app.color.secondary_text'))
                }
                .width('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
                .onClick(() => this.openGroup(entry.groups))
              }
            }, (entry: GroupEntry) => entry.key)
        }
        .divider({ strokeWidth: 0.5, color: $r('app.color.input_padding'), startMargin: 16 })
        .width('100%').layoutWeight(1).scrollBar(BarState.Off)
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 12, bottom: 12 })
  }

  @Builder
  GroupDetailContent() {
    Column() {
      Row() {
        Text('‹ 群聊列表').fontSize(15).fontColor($r('app.color.primary_button'))
          .onClick(() => { this.selectedGroups = []; this.activities = []; })
        Text(this.selectedGroups[0].name)
          .fontSize(15).fontWeight(FontWeight.Bold).layoutWeight(1)
          .textAlign(TextAlign.Center).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(`(${this.selectedGroups.length})`).fontSize(12)
          .fontColor($r('app.color.secondary_text')).visibility(this.selectedGroups.length > 1 ?
            Visibility.Visible : Visibility.None)
      }.width('100%').height(44).alignItems(VerticalAlign.Center)
      if (this.detailLoading) {
        Column() {
          LoadingProgress().width(40).height(40)
          Text('正在获取群聊签到记录...')
            .fontSize(13).fontColor($r('app.color.secondary_text')).margin({ top: 12 })
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.detailError !== '') {
        Column() {
          Text(this.detailError).fontSize(14).fontColor($r('app.color.secondary_text'))
            .textAlign(TextAlign.Center).padding({ left: 24, right: 24 })
          Button('重试').margin({ top: 16 })
            .onClick(() => this.openGroup(this.selectedGroups))
        }.width('100%').layoutWeight(1).justifyContent(FlexAlign.Center)
      } else if (this.activities.length === 0) {
        Text('该群聊暂无可用签到活动')
          .fontSize(14).fontColor($r('app.color.secondary_text'))
          .width('100%').layoutWeight(1).textAlign(TextAlign.Center)
      } else {
        List() {
          ForEach(this.activities, (item: GroupSignActivity) => {
            ListItem() {
              Column() {
                Text(item.title).fontSize(15).fontWeight(FontWeight.Medium)
                  .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(`开始时间：${item.startTimeTitle}`)
                  .fontSize(12).fontColor($r('app.color.secondary_text')).margin({ top: 4 })
                if (item.activeTypeName !== '') {
                  Text(item.activeTypeName).fontSize(12)
                    .fontColor($r('app.color.secondary_text')).margin({ top: 2 })
                }
              }
              .width('100%').alignItems(HorizontalAlign.Start)
              .padding({ left: 16, right: 16, top: 12, bottom: 12 })
              .onClick(() => this.openActivity(item))
            }
          }, (item: GroupSignActivity) => item.activityInfo.ActivityId)
        }
        .divider({ strokeWidth: 0.5, color: $r('app.color.input_padding'), startMargin: 16 })
        .width('100%').layoutWeight(1).scrollBar(BarState.Off)
      }
    }.width('100%').height('100%').padding({ left: 16, right: 16, top: 8, bottom: 12 })
  }

  build() {
    NavDestination() {
      if (this.selectedGroups.length > 0) {
        this.GroupDetailContent()
      } else {
        this.GroupListContent()
      }
    }
    .title('从群聊获取签到')
    .backgroundColor($r('app.color.page_background'))
    .onReady((ctx: NavDestinationContext) => {
      this.pathInfos = ctx.pathStack;
    })
  }
}
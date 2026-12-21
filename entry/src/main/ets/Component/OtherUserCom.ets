import { DatabaseManager, UserDataAndId } from '../utils/DataBase';
import { image } from '@kit.ImageKit';
import { loginFunction } from '../utils/Login';
import { hilog } from '@kit.PerformanceAnalysisKit';
import ShareUtils from '../utils/shareUtils';
import { systemShare } from '@kit.ShareKit';
import { uniformTypeDescriptor as utd } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { UIContext } from '@kit.ArkUI';
import { promptAction } from '@kit.ArkUI';
import ShareUrl, { SharePlatform } from '../utils/ShareUrl';

const TAG = 'OtherUserItem';
const DOMAIN = 0x0009;

@Reusable
@Component
export struct OtherUserItem {
  @Prop userData: UserDataAndId;
  @Prop index: number;
  @Link otherUserList: UserDataAndId[]
  onCloneLogin?: () => void
  @State userImage: image.PixelMap | null = null;
  @State userName: string = ''
  @State isLoaded: boolean = false;
  @State shareDialogVisible: boolean = false;
  @State shareStep: number = 0;
  @State selectedPlatform: SharePlatform = 'harmony';
  @State iconPressed: string = '';
  @State shareLoading: boolean = false;
  private dbManger: DatabaseManager = DatabaseManager.getInstance()
  private uiContext: UIContext = this.getUIContext();
  private context: Context = this.uiContext.getHostContext() as Context;

  @Builder QRShareSheetContent() {
    Column() {
      if (this.shareStep === 2) {
        this.PlatformPickerContent()
      } else {
        this.QRCodeStepContent()
      }
    }
    .width('100%').height('100%')
    .backgroundColor($r('app.color.list_item_bg'))
    .borderRadius({ topLeft: 20, topRight: 20 })
  }

  @Builder
  QRCodeStepContent() {
    Column() {
      Text('分享用户').fontSize(24).fontWeight(FontWeight.Bold)
        .width('100%').textAlign(TextAlign.Start).padding({ left: 20, bottom: 20 })
      Column() {
        Column() {
          QRCode(this.getShareUrl()).width(200).height(200)
        }
        .padding(20).backgroundColor($r('app.color.card_background'))
        .borderRadius(16).shadow({ radius: 12, color: '#00000010', offsetY: 4 })
        Text(this.userName).fontSize(20).fontWeight(FontWeight.Medium)
          .margin({ top: 20 }).fontColor($r('app.color.primary_text'))
      }
      .width('100%').alignItems(HorizontalAlign.Center).margin({ bottom: 40 })
      Button(this.shareLoading ? '准备中...' : '分享名片').width('90%').height(50)
        .fontColor($r('app.color.text_on_primary'))
        .backgroundColor($r('app.color.class_button')).borderRadius(25)
        .enabled(!this.shareLoading)
        .onClick(async () => {
          this.shareLoading = true
          const shareStr = this.getShareUrl()
          const shareUtils = new ShareUtils(this.context, shareStr)
          const ok = await shareUtils.prepare()
          if (ok) {
            this.doShare(shareUtils.FileUri, shareStr)
          } else {
            promptAction.showToast({ message: '生成分享图片失败' })
          }
          this.shareLoading = false
        })
    }
    .width('100%').height('100%')
  }

  @Builder
  PlatformPickerContent() {
    Column() {
      Column().width(36).height(4).borderRadius(2).margin({ top: 10 })
        .backgroundColor($r('app.color.secondary_text'))
      Text('分享给谁').fontSize(24).fontWeight(FontWeight.Bold)
        .width('100%').textAlign(TextAlign.Start).padding({ left: 20, bottom: 20 })
      Column() {
        Row() {
          Column() {
            Text('鸿蒙用户').fontSize(18).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.primary_text'))
            Text('扫码后直接在本应用打开，一键导入').fontSize(13)
              .fontColor($r('app.color.secondary_text')).margin({ top: 4 })
          }
          .alignItems(HorizontalAlign.Start).layoutWeight(1)
          if (this.selectedPlatform === 'harmony') {
            Image($r('app.media.ic_public_ok')).width(20).height(20).fillColor($r('app.color.selected'))
          }
        }
        .width('100%').padding(16).backgroundColor($r('app.color.card_background'))
        .borderRadius(12).margin({ bottom: 12 })
        .onClick(() => { this.selectedPlatform = 'harmony'; this.shareStep = 1 })

        Row() {
          Column() {
            Text('安卓用户').fontSize(18).fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.primary_text'))
            Text('扫码后由安卓版 ChaoxingSignFaker 导入').fontSize(13)
              .fontColor($r('app.color.secondary_text')).margin({ top: 4 })
          }
          .alignItems(HorizontalAlign.Start).layoutWeight(1)
          if (this.selectedPlatform === 'android') {
            Image($r('app.media.ic_public_ok')).width(20).height(20).fillColor($r('app.color.selected'))
          }
        }
        .width('100%').padding(16).backgroundColor($r('app.color.card_background'))
        .borderRadius(12)
        .onClick(() => { this.selectedPlatform = 'android'; this.shareStep = 1 })
      }
      .width('100%').padding({ left: 20, right: 20 })
      Text('链接包含账号凭据，请仅分享给可信的人').fontSize(12)
        .fontColor($r('app.color.secondary_text')).margin({ top: 20, bottom: 24 }).padding({ left: 20, right: 20 })
    }
    .width('100%').height('100%')
    .backgroundColor($r('app.color.list_item_bg'))
    .borderRadius({ topLeft: 20, topRight: 20 })
  }

  private getShareUrl(): string {
    return ShareUrl.build(this.selectedPlatform, this.userData.phone, this.userData.pwd, this.userName)
  }

  private async doShare(ShareUri: string, ShareStr: string) {
    const ctx = this.uiContext.getHostContext() as common.UIAbilityContext;
    let shareData: systemShare.SharedData = new systemShare.SharedData({
      utd: utd.UniformDataType.IMAGE, uri: ShareUri,
      title: '分享二维码', description: '分享二维码', label: '二维码'
    });
    try {
      shareData.addRecord({
        utd: utd.UniformDataType.PLAIN_TEXT, content: ShareStr,
        title: '分享url', description: '可通过分享的url添加账号', label: 'url'
      });
    } catch (e) { console.error(`addRecord: ${e?.message}`); }
    let controller: systemShare.ShareController = new systemShare.ShareController(shareData);
    controller.show(ctx, {
      selectionMode: systemShare.SelectionMode.SINGLE,
      previewMode: systemShare.SharePreviewMode.DETAIL
    }).catch((error: BusinessError) => { console.error(`Share error: ${error?.message}`); });
  }

  private showCloneDialog() {
    AlertDialog.show({
      title: '克隆登录',
      message: `将以「${this.userName || this.userData.phone}」的身份克隆登录，浏览其课程并代签。\n克隆会话仅本次运行有效，可随时退出。`,
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '克隆登录',
        action: () => {
          AppStorage.setOrCreate('cloneSessionCookies', this.userData.cookies)
          AppStorage.setOrCreate('cloneSessionName', this.userName || this.userData.phone)
          AppStorage.setOrCreate('cloneSessionPhone', this.userData.phone)
          if (this.onCloneLogin) {
            this.onCloneLogin()
          }
        }
      }
    })
  }

  private showDeleteDialog() {
    AlertDialog.show({
      title: '确认删除',
      message: `确认删除用户${this.userName}吗？\n`,
      primaryButton: {
        value: '取消',
        action: () => {}
      },
      secondaryButton: {
        value: '删除',
        action: () => {
          this.dbManger.deleteUser(this.userData.id).then(result => {
            if (result === 1) {
              this.otherUserList.splice(this.index, 1)
            }
          })
        }
      }
    })
  }

  build() {
    Row() {
      // 头像：加载中/失败时显示姓名首字，避免空白占位
      Stack() {
        if (this.userImage !== null) {
          Image(this.userImage).draggable(false)
            .width(44).height(44)
            .objectFit(ImageFit.Cover)
        } else {
          Text(this.userName ? this.userName.charAt(0).toUpperCase() : '?')
            .fontSize(18).fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.selected'))
        }
      }
      .width(44).height(44).borderRadius(22)
      .backgroundColor($r('app.color.accent_soft_bg'))
      .clip(true)

      Column() {
        Text(this.userName || this.userData.phone)
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.primary_text'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.userData.phone)
          .fontSize(13)
          .fontColor($r('app.color.secondary_text'))
          .maxLines(1)
          .margin({ top: 2 })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)
      .margin({ left: 12, right: 8 })

      Row({ space: 8 }) {
        // 克隆登录
        Column() {
          Image($r('app.media.person_2')).draggable(false)
            .width(18).height(18)
            .fillColor($r('app.color.selected'))
        }
        .width(36).height(36).borderRadius(18)
        .backgroundColor($r('app.color.accent_soft_bg'))
        .justifyContent(FlexAlign.Center)
        .scale({
          x: this.iconPressed === 'clone' ? 0.88 : 1,
          y: this.iconPressed === 'clone' ? 0.88 : 1
        })
        .animation({ duration: 150, curve: Curve.EaseInOut })
        .responseRegion({ x: -3, y: -4, width: 42, height: 44 })
        .accessibilityText(`克隆登录 ${this.userName || this.userData.phone}`)
        .onTouch((event: TouchEvent) => {
          this.iconPressed = event.type === TouchType.Down ? 'clone' : ''
        })
        .onClick(() => { this.showCloneDialog() })

        // 分享名片
        Column() {
          Image($r('app.media.share')).draggable(false)
            .width(18).height(18)
            .fillColor($r('app.color.secondary_text'))
        }
        .width(36).height(36).borderRadius(18)
        .backgroundColor($r('app.color.list_item_bg'))
        .justifyContent(FlexAlign.Center)
        .scale({
          x: this.iconPressed === 'share' ? 0.88 : 1,
          y: this.iconPressed === 'share' ? 0.88 : 1
        })
        .animation({ duration: 150, curve: Curve.EaseInOut })
        .responseRegion({ x: -3, y: -4, width: 42, height: 44 })
        .accessibilityText(`分享 ${this.userName || this.userData.phone} 的名片`)
        .onTouch((event: TouchEvent) => {
          this.iconPressed = event.type === TouchType.Down ? 'share' : ''
        })
        .onClick(() => { this.shareStep = 2; this.shareDialogVisible = true })

        // 删除用户
        Column() {
          Image($r('app.media.ic_public_delete')).draggable(false)
            .width(18).height(18)
            .fillColor($r('app.color.unsignable'))
        }
        .width(36).height(36).borderRadius(18)
        .backgroundColor($r('app.color.danger_soft_bg'))
        .justifyContent(FlexAlign.Center)
        .scale({
          x: this.iconPressed === 'delete' ? 0.88 : 1,
          y: this.iconPressed === 'delete' ? 0.88 : 1
        })
        .animation({ duration: 150, curve: Curve.EaseInOut })
        .responseRegion({ x: -3, y: -4, width: 42, height: 44 })
        .accessibilityText(`删除 ${this.userName || this.userData.phone}`)
        .onTouch((event: TouchEvent) => {
          this.iconPressed = event.type === TouchType.Down ? 'delete' : ''
        })
        .onClick(() => { this.showDeleteDialog() })
      }
    }
    .width('100%').height(76)
    .backgroundColor($r('app.color.card_background'))
    .padding({ left: 16, right: 16 })
    .onAppear(async () => {
      if (!this.isLoaded) {
        let userInfo = await loginFunction.getUserInfo(this.userData.cookies)
        this.userName = userInfo.uname
        this.userImage = await loginFunction.GetPic(userInfo.pic)
        this.isLoaded = true
      }
    })
    .bindSheet($$this.shareDialogVisible, this.QRShareSheetContent, {
      height: 'auto', detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      backgroundColor: $r('app.color.list_item_bg'),
      onDisappear: () => { this.shareStep = 0 }
    })
  }
}

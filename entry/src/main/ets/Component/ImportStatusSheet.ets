import { image } from '@kit.ImageKit'
import { loginFunction } from '../utils/Login'
import { idleImportState, ImportSheetInfo } from '../utils/ImportState'

@Component
export struct ImportStatusSheet {
  @StorageLink('importSheetInfo') info: ImportSheetInfo = idleImportState()

  build() {
    Column() {
      Column().width(36).height(4).borderRadius(2).margin({ top: 10 })
        .backgroundColor($r('app.color.secondary_text'))

      if (this.info.status === 'idle' || this.info.status === 'loading') {
        LoadingProgress().width(64).height(64).margin({ top: 48 })
        Text('正在导入用户...').fontSize(18).margin({ top: 20 })
          .fontColor($r('app.color.primary_text'))
      } else if (this.info.status === 'success') {
        Text('导入成功').fontSize(22).fontWeight(FontWeight.Bold).margin({ top: 32 })
          .fontColor($r('app.color.primary_text'))
        if (this.info.userPic) {
          ImportedAvatar({ url: this.info.userPic }).margin({ top: 24 })
        }
        Text(this.info.userName).fontSize(20).fontWeight(FontWeight.Medium).margin({ top: 16 })
          .fontColor($r('app.color.primary_text'))
        Text(this.info.userPhone).fontSize(15).margin({ top: 6 })
          .fontColor($r('app.color.secondary_text'))
        Text(`UID：${this.info.userUid}`).fontSize(15).margin({ top: 6 })
          .fontColor($r('app.color.secondary_text'))
      } else {
        Text('导入失败').fontSize(22).fontWeight(FontWeight.Bold).margin({ top: 32 })
          .fontColor($r('app.color.unsignable'))
        Text(this.info.message).fontSize(16).margin({ top: 16 }).padding({ left: 24, right: 24 })
          .textAlign(TextAlign.Center).fontColor($r('app.color.secondary_text'))
      }
    }
    .width('100%')
    .padding({ bottom: 40 })
    .backgroundColor($r('app.color.page_background'))
    .borderRadius({ topLeft: 20, topRight: 20 })
    .alignItems(HorizontalAlign.Center)
  }
}

@Component
struct ImportedAvatar {
  @Prop url: string
  @State avatar: image.PixelMap | Resource = $r('app.media.foreground')

  build() {
    Image(this.avatar).width(72).height(72).borderRadius(36).objectFit(ImageFit.Cover)
      .alt($r('app.media.foreground'))
      .onAppear(async () => {
        try {
          this.avatar = await loginFunction.GetPic(this.url) as image.PixelMap
        } catch (e) {
          this.avatar = $r('app.media.foreground')
        }
      })
  }
}

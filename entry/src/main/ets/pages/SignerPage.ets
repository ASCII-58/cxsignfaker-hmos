import { ActivityInfo, SignType } from './ActivityListPage';
import { CommonSignParams, parseSignResult, Sign, SignDetailResult, SignOutcome, UserQueryObject } from '../utils/sign';
import { FaceApi } from '../utils/faceApi';
import { ChaoXingApi } from '../utils/PublicAPI';
import { ChaoxingCookieJar, cookieSessionKey } from '../utils/cookieJar';
import { randomizeStylizeImage } from '../utils/faceStylize';
import { uploadImageForObject } from '../utils/upload';
import { Context } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { DatabaseManager, SavedLocation, SignRecordData, UserDataAndId } from '../utils/DataBase';
import { loginFunction } from '../utils/Login';
import { ChaoxingUtils } from '../utils/utils';
import { FunctionalButton, functionalButtonComponentManager } from '@kit.ScenarioFusionKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { promptAction } from '@kit.ArkUI';
import { GestureSignComponent } from '../Component/GestureSignComponent';
import { PasswordSignComponent } from '../Component/PasswordSignComponent';
import { userItem, userMenu } from '../Component/SignerUsers';
import { QRCodeLocation, QRCodePosition } from '../Component/QRCodeLocationCard';
import { photoPicker } from '../Component/PhotoPicker';
import { facePicker } from '../Component/FacePicker';
import { LightButton } from '../Component/LightButton';
import { scanBarcode, scanCore } from '@kit.ScanKit';
import UrlTools from '../utils/urlTools';
import { geoLocationManager } from '@kit.LocationKit';
import { abilityAccessCtrl, common, Permissions } from '@kit.AbilityKit';
import { CaptchaComponent, CaptchaUserParam } from '../Component/Captcha';
import { preferences } from '@kit.ArkData';
import { cleanupCaptureFiles, CustomCapturePanel } from '../Component/CustomCapturePanel';
import { PREF_CUSTOM_SCAN_ENABLED, SETTINGS_PREF_NAME } from '../utils/settingsKeys';

const TAG = 'SignerPage';
const DOMAIN = 0x0008;

/**
 * 打开扫码面板前等待的时长
 * 「确认签到」AlertDialog 关闭动画期间挂载扫码面板会被遮罩收尾连带拆掉，
 * 必须等对话框彻底关闭（实测动画约 100~300ms）后再打开
 */
const CUSTOM_SCAN_AFTER_DIALOG_MS = 400;

/** 导航入口 Builder */
@Builder
export function initSignInfo(name: string, activityInfo: ActivityInfo) {
  SignPage({ activityInfo: activityInfo })
}

/** 单次扫码结果：ok = 取得 enc；format = 扫码内容缺少 enc；cancel = 用户取消或扫码器错误 */
interface QrScanOutcome {
  status: string;
  enc: string;
}

/**
 * 签到详情页：统一编排所有签到类型的执行流程
 * （组件只负责输入与准备，真正的签到/签退全部走 executeSignFlow / executeSignOutFlow）
 */
@Component
export struct SignPage {
  @State canSign: boolean = true;
  @State activityInfo: null | ActivityInfo = null
  @State commonQueryParams: CommonSignParams = {
    activeId: '',
    latitude: '',
    longitude: '',
    address: '',
    enc: ''
  }
  @State otherUser: Array<userMenu> = []
  @State signIdArray: Array<number> = []
  @State ifPhoto: boolean = false
  @State otherUserDialogIsShow: boolean = false
  @State objectidArr: string[] = []
  @State DestinationLocationName: string = '获取中...' // 初始状态
  @State hostCookies: string = ''
  @StorageProp('cloneSessionCookies') cloneSessionCookies: string = ''
  @State signDetail: SignDetailResult | null = null
  @State faceRequired: boolean = false
  @State faceObjectIdArr: string[] = []
  @State qrPosition: QRCodePosition | null = null
  @State captchaSheetShow: boolean = false
  @State captchaUser: CaptchaUserParam | null = null
  /** 验证码弹层会话号：每次 requestCaptcha 自增；弹层已开时原地换内容，不关闭重开 */
  @State captchaSession: number = 0
  @State locationPickerShow: boolean = false
  @State savedLocations: SavedLocation[] = []
  @State gpsLocating: boolean = false
  private captchaResolver: ((validate: string | null) => void) | null = null
  // 手势/签到码组件校验通过后回传的码
  @State pendingSignCode: string = ''
  /** 新版扫码器开关：true = 自定义界面连续扫码，false（默认）= 系统扫码页逐人扫码 */
  @State useCustomScanner: boolean = false
  /** 新版扫码面板（页面内 Stack 覆盖层）显示状态 */
  @State customScanShow: boolean = false
  /** 本轮需要收集的码值数量 */
  @State scanExpected: number = 0
  private collectedEncs: string[] = []
  private scanEncResolver: ((encs: string[]) => void) | null = null
  /** 自定义连续拍照面板状态 */
  @State photoCaptureShow: boolean = false
  @State photoCaptureUris: string[] = []
  private photoCaptureUrisBuf: string[] = []

  @Builder
  otherUserMenu() {
    List() {
      ForEach(this.otherUser, (user: userMenu) => {
        ListItem() {
          userItem({ user: user, signIdArray: this.signIdArray })
        }
        .onClick(() => {
          if (user.SignPermission === -1) {
            // 无权限用户支持强制重签：已选中则直接取消，未选中需确认后跳过预检加入
            if (this.signIdArray.includes(user.id)) {
              this.signIdArray = this.signIdArray.filter(num => num !== user.id)
              return
            }
            AlertDialog.show({
              title: '强制重签',
              message: `${user.uname} 无签到权限（可能不在该班级），将跳过预检直接尝试签到，可能失败，是否继续？`,
              primaryButton: {
                value: '取消',
                action: () => {
                }
              },
              secondaryButton: {
                value: '强制重签',
                action: () => {
                  this.signIdArray.push(user.id)
                }
              }
            })
            return
          }
          if (user.SignPermission === 2) {
            promptAction.showToast({ message: '该签到对此用户已截止', duration: 1500 })
            return
          }
          if (this.signIdArray.includes(user.id)) {
            this.signIdArray = this.signIdArray.filter(num => num !== user.id)
          } else {
            this.signIdArray.push(user.id)
          }
        })
      })
    }
    .width('100%')
    .height('100%')
    .padding(16)
  }

  @Builder
  SavedLocationPickerBuilder() {
    Column() {
      if (this.savedLocations.length === 0) {
        Column() {
          Text('暂无收藏位置')
            .fontSize(16).fontColor($r('app.color.secondary_text'))
          Text('可在「用户中心 → 管理收藏的位置」中添加')
            .fontSize(13).fontColor($r('app.color.text_placeholder'))
            .margin({ top: 8 })
        }
        .width('100%')
        .margin({ top: 60, bottom: 60 })
      } else {
        List({ space: 8 }) {
          ForEach(this.savedLocations, (loc: SavedLocation) => {
            ListItem() {
              Column() {
                Text(loc.note !== '' ? loc.note : loc.address)
                  .fontSize(16).fontWeight(FontWeight.Medium)
                  .fontColor($r('app.color.primary_text'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                Text(loc.address)
                  .fontSize(12).fontColor($r('app.color.secondary_text'))
                  .maxLines(2)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .margin({ top: 3 })
                Text(`经度 ${ChaoxingUtils.parseStoredCoord(loc.longitude).toFixed(6)}  纬度 ${ChaoxingUtils.parseStoredCoord(loc.latitude).toFixed(6)}`)
                  .fontSize(11).fontColor($r('app.color.text_placeholder'))
                  .margin({ top: 3 })
              }
              .alignItems(HorizontalAlign.Start)
              .width('100%')
              .padding(12)
              .backgroundColor($r('app.color.card_background'))
              .borderRadius(12)
            }
            .onClick(() => {
              this.applySavedLocation(loc)
            })
          }, (loc: SavedLocation) => loc.id.toString())
        }
        .width('100%')
        .height('100%')
        .scrollBar(BarState.Off)
      }
    }
    .width('100%')
    .padding(16)
  }

  /** 打开收藏位置选择 sheet（每次打开前重新加载，保证数据最新） */
  private async openSavedLocationPicker() {
    try {
      this.savedLocations = await DatabaseManager.getInstance().getAllSavedLocations()
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Failed to load saved locations: ${e.message}`);
    }
    this.locationPickerShow = true
  }

  /** 应用收藏位置：库里按 ×1e6 整数存 BD-09 坐标，转回小数赋给签到参数 */
  private applySavedLocation(loc: SavedLocation) {
    this.commonQueryParams.address = loc.address
    this.commonQueryParams.longitude = ChaoxingUtils.parseStoredCoord(loc.longitude).toString()
    this.commonQueryParams.latitude = ChaoxingUtils.parseStoredCoord(loc.latitude).toString()
    this.locationPickerShow = false
    promptAction.showToast({ message: `已选择：${loc.note !== '' ? loc.note : loc.address}`, duration: 1500 })
  }

  private getLocationContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext
  }

  /** 请求前台定位权限（APPROXIMATELY_LOCATION 为 API 9+ 前台定位的必要权限） */
  private async ensureLocationPermission(): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager()
      const permissions: Array<Permissions> =
        ['ohos.permission.APPROXIMATELY_LOCATION', 'ohos.permission.LOCATION']
      const result = await atManager.requestPermissionsFromUser(this.getLocationContext(), permissions)
      return result.authResults.every((r: number) => r === 0)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Request location permission failed: ${e.message}`);
      return false
    }
  }

  /** 使用当前位置：WGS-84 → GCJ-02 → BD-09，与地图选点保持同一坐标系链路 */
  private async useCurrentLocation() {
    const granted = await this.ensureLocationPermission()
    if (!granted) {
      promptAction.showToast({ message: '未获得定位权限，请在系统设置中开启', duration: 1500 })
      return
    }
    this.gpsLocating = true
    try {
      const location = await geoLocationManager.getCurrentLocation()
      hilog.info(DOMAIN, TAG, `GPS raw(wgs84): lat=${location.latitude} lon=${location.longitude}`);
      const gcj = ChaoxingUtils.wgs84_to_gcj02(location.latitude, location.longitude)
      const bd = ChaoxingUtils.gcj02_to_bd09(gcj.lat, gcj.lon)
      let address = '我的位置'
      try {
        const addresses = await geoLocationManager.getAddressesFromLocation({
          latitude: location.latitude,
          longitude: location.longitude,
          maxItems: 1
        })
        if (addresses.length > 0) {
          const geo = addresses[0]
          if (geo.placeName) {
            address = geo.placeName
          } else if (geo.descriptions && geo.descriptions.length > 0) {
            address = geo.descriptions[0]
          }
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `Reverse geocode failed: ${e.message}`);
      }
      this.commonQueryParams.address = address
      this.commonQueryParams.longitude = bd.lon.toString()
      this.commonQueryParams.latitude = bd.lat.toString()
      promptAction.showToast({ message: '已使用当前位置', duration: 1500 })
    } catch (e) {
      hilog.error(DOMAIN, TAG, `GetCurrentLocation failed: ${e.message}`);
      promptAction.showToast({ message: '定位失败，请重试或使用地图选点', duration: 1500 })
    } finally {
      this.gpsLocating = false
    }
  }

  @Builder
  UserSelectionCard() {
    Column() {
      Row() {
        Text('签到用户')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.primary_text'))
          .layoutWeight(1)

        Button('选择用户')
          .fontSize(13)
          .height(32)
          .borderRadius(16)
          .backgroundColor($r('app.color.primary_button'))
          .fontColor($r('app.color.primary_text'))
          .onClick(() => {
            this.otherUserDialogIsShow = true
          })
          .bindSheet($$this.otherUserDialogIsShow, this.otherUserMenu, {
            title: { title: $r('app.string.other_user') },
            backgroundColor: $r('app.color.dialog'),
            detents: [SheetSize.MEDIUM, SheetSize.LARGE]
          })
      }
      .width('100%')
      .margin({ bottom: 10 })

      if (this.signIdArray.length === 0) {
        Text('请选择至少一个用户进行签到')
          .fontSize(14)
          .fontColor($r('app.color.secondary_text'))
          .padding({ top: 8, bottom: 4 })
      } else {
        Flex({ direction: FlexDirection.Row, wrap: FlexWrap.Wrap }) {
          ForEach(this.otherUser.filter(u => this.signIdArray.includes(u.id)), (user: userMenu) => {
            Row() {
              Text(user.uname)
                .fontSize(13)
                .fontColor($r('app.color.primary_text'))
              Image($r('sys.media.ohos_ic_public_close')) .draggable(false)
                .width(14).height(14)
                .fillColor($r('app.color.text_placeholder'))
                .margin({ left: 4 })
            }
            .padding({
              left: 10,
              right: 10,
              top: 5,
              bottom: 5
            })
            .backgroundColor($r('app.color.accent_soft_bg'))
            .borderRadius(14)
            .margin({ right: 8, bottom: 6 })
            .onClick(() => {
              this.signIdArray = this.signIdArray.filter(num => num !== user.id)
            })
          })
        }
      }
    }
    .padding(14)
    .width('100%')
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(14)
    .margin({ left: 16, right: 16, bottom: 12 })
  }

  @Builder
  LocationCard() {
    Column() {
      Row() {
        Text('要求位置')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.secondary_text'))
          .width('100%')
      }
      .width('100%')
      .margin({ bottom: 10 })

      Row() {
        Text(this.DestinationLocationName)
          .layoutWeight(1)
          .fontSize(16)
          .fontColor($r('app.color.primary_text'))
          .maxLines(3)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        // 不设置 copyOption：一旦可选中，Text 会吞掉点击手势导致复制失效/误触文字选择
      }
      .width('100%')
      .padding(12)
      .backgroundColor($r('app.color.card_background'))
      .borderRadius(10)
      .border({ width: 1, color: $r('app.color.input_padding') })
      .onClick(() => {
        if (this.DestinationLocationName !== '获取中...' && this.DestinationLocationName !== '该签到无要求位置') {
          ChaoxingUtils.copyText(this.DestinationLocationName)
        }
      })

      if (this.commonQueryParams.address) {
        Column() {
          Text(`已选: ${this.commonQueryParams.address}`)
            .fontSize(13).fontColor($r('app.color.primary_text')).margin({ top: 10 })
          Row({ space: 12 }) {
            Text(`经度 ${this.commonQueryParams.longitude.substring(0, 10)}`)
              .fontSize(11).fontColor($r('app.color.text_placeholder'))
            Text(`纬度 ${this.commonQueryParams.latitude.substring(0, 10)}`)
              .fontSize(11).fontColor($r('app.color.text_placeholder'))
          }.margin({ top: 4 })
        }.alignItems(HorizontalAlign.Start).width('100%')
      } else {
        Text('请点击下方按钮选择位置')
          .fontSize(13)
          .fontColor($r('app.color.warning_text'))
          .margin({ top: 12, bottom: 6 })
          .width('100%')
      }

      Column() {
        FunctionalButton({
          params: {
            openType: functionalButtonComponentManager.OpenType.CHOOSE_LOCATION,
            label: '打开地图选点',
            styleOption: {
              bgColor: functionalButtonComponentManager.ColorType.DEFAULT,
              size: functionalButtonComponentManager.SizeType.DEFAULT,
              plain: false,
              disabled: false,
              loading: false,
              hoverClass: functionalButtonComponentManager.HoverClassType.HOVER_CLASS,
              hoverStartTime: 0,
              hoverStayTime: 0,
              styleConfig: new functionalButtonComponentManager.ButtonConfig().fontSize(15)
            },
          },
          controller: new functionalButtonComponentManager.FunctionalButtonController()
            .onChooseLocation((err, data) => {
              if (err) {
                hilog.error(0x0000, "Sign", "Location Error: %{public}s", err.message);
                return;
              }
              const LoginLocation = ChaoxingUtils.gcj02_to_bd09(data.latitude, data.longitude)
              hilog.info(DOMAIN, TAG,
                `PickedLocation raw(gcj02): lat=${data.latitude} lon=${data.longitude} name=${data.name}`);
              hilog.info(DOMAIN, TAG,
                `PickedLocation bd09: lat=${LoginLocation.lat} lon=${LoginLocation.lon}`);
              this.commonQueryParams.address = data.name as string;
              this.commonQueryParams.longitude = LoginLocation.lon.toString();
              this.commonQueryParams.latitude = LoginLocation.lat.toString();
            })
        })
      }
      .width('100%')
      .margin({ top: 12 })

      Row({ space: 12 }) {
        // 签到未指定要求位置时，提供一键 GPS 定位
        if (this.DestinationLocationName === '该签到无要求位置') {
          Button(this.gpsLocating ? '定位中...' : '使用当前位置')
            .layoutWeight(1)
            .fontSize(13)
            .height(36)
            .borderRadius(18)
            .backgroundColor($r('app.color.primary_button'))
            .fontColor($r('app.color.class_button'))
            .enabled(!this.gpsLocating)
            .onClick(() => {
              this.useCurrentLocation()
            })
        }
        Button('使用收藏位置')
          .layoutWeight(1)
          .fontSize(13)
          .height(36)
          .borderRadius(18)
          .backgroundColor($r('app.color.primary_button'))
          .fontColor($r('app.color.primary_text'))
          .onClick(() => {
            this.openSavedLocationPicker()
          })
          .bindSheet($$this.locationPickerShow, this.SavedLocationPickerBuilder, {
            title: { title: '选择收藏位置' },
            backgroundColor: $r('app.color.dialog'),
            detents: [SheetSize.MEDIUM, SheetSize.LARGE]
          })
      }
      .width('100%')
      .margin({ top: 8 })
    }
    .padding(14)
    .width('100%')
    .backgroundColor($r('app.color.card_background'))
    .borderRadius(14)
  }

  @Builder
  QRCodeCard() {
    QRCodeLocation({
      ActivityId: this.activityInfo?.ActivityId.toString() || '',
      positionRequired: this.signDetail?.ifopenAddress === 1,
      onPositionChange: (position: QRCodePosition) => {
        this.qrPosition = position
      }
    })
  }

  @Builder
  GestureSignCard() {
    Column() {
      if (this.hostCookies) {
        GestureSignComponent({
          activityId: this.activityInfo?.ActivityId || '',
          hostCookies: this.hostCookies,
          onSignCode: (code: string) => {
            this.pendingSignCode = code
          }
        })
      } else {
        Text('加载用户信息中...')
          .fontSize(14)
          .fontColor($r('app.color.secondary_text'))
          .margin(20)
      }
    }
    .width('100%')
  }

  @Builder
  PasswordSignCard() {
    Column() {
      if (this.hostCookies) {
        PasswordSignComponent({
          activityId: this.activityInfo?.ActivityId || '',
          hostCookies: this.hostCookies,
          onSignCode: (code: string) => {
            this.pendingSignCode = code
          }
        })
      } else {
        Text('加载用户信息中...')
          .fontSize(14)
          .fontColor($r('app.color.secondary_text'))
          .margin(20)
      }
    }
    .width('100%')
  }

  /**
   * 新版扫码面板：页面内 Stack 覆盖层（不走 bindContentCover）
   * 必须避开模态栈：扫码面板若与「确认签到」AlertDialog 的关闭动画同时挂载，
   * 会被对话框收尾时连同遮罩一起拆掉（实测挂载到销毁仅 7ms，相机来不及 init），
   * 表现为「未收集到该用户的签到码」。改为普通覆盖层后只受页面生命周期影响。
   */
  @Builder
  CustomScanBuilder() {
    CustomCapturePanel({
      mode: 'scan',
      expectedCount: this.scanExpected,
      onEnc: (enc: string) => {
        this.collectedEncs.push(enc)
      },
      onComplete: () => {
        this.finishCustomScan()
      },
      onCancel: () => {
        this.finishCustomScan()
      }
    })
  }

  @Builder
  PhotoCaptureBuilder() {
    CustomCapturePanel({
      mode: 'photo',
      expectedCount: this.signIdArray.length,
      onUri: (uri: string) => {
        this.photoCaptureUrisBuf.push(uri)
      },
      onComplete: () => {
        this.finishPhotoCapture()
      },
      onCancel: () => {
        this.finishPhotoCapture(false)
      }
    })
  }

  @Builder
  CaptchaSheetBuilder() {
    if (this.captchaUser) {
      CaptchaComponent({
        captchaUser: this.captchaUser,
        captchaSession: this.captchaSession,
        onValidated: (validate: string) => {
          // 弹层跨用户复用：不关闭，原地等待下一位需要验证码的用户刷新内容
          this.captchaResolver?.(validate)
          this.captchaResolver = null
        },
        onSkip: () => {
          this.captchaResolver?.(null)
          this.captchaResolver = null
        }
      })
    }
  }

  build() {
    NavDestination() {
      if (this.activityInfo) {
        // 外层 Stack：新版扫码面板作为页面内覆盖层叠在内容之上，
        // 不占用模态栈（模态栈会与「确认签到」AlertDialog 的关闭动画打架）
        Stack() {
        Column() {
          Column() {
            Row() {
              Text('签到详情')
                .fontSize(24)
                .fontWeight(FontWeight.Bold)
                .fontColor($r('app.color.primary_text'))
                .padding({ left: 16, top: 20, bottom: 16 })
              Blank()
            }.width('100%')

            this.UserSelectionCard()

            // 人脸校验由服务端 openCheckFaceFlag 决定，与签到类型正交：
            // 手势/签到码 + 人脸组合也必须在此准备，否则会被 prepareHint 的人脸检查永久阻断
            if (this.faceRequired) {
              Column() {
                facePicker({
                  signIdArray: this.signIdArray,
                  faceObjectIdArr: this.faceObjectIdArr,
                  otherUserDialogIsShow: this.otherUserDialogIsShow,
                  otherUser: this.otherUser
                })
              }
              .margin({ left: 16, right: 16, bottom: 12 })
            }

            if (this.activityInfo?.signType === SignType.NORMAL) {
              if (this.ifPhoto) {
                photoPicker({
                  signIdArray: this.signIdArray,
                  objectidArray: this.objectidArr,
                  otherUserDialogIsShow: this.otherUserDialogIsShow,
                  photoCaptureShow: this.photoCaptureShow,
                  photoCaptureUris: this.photoCaptureUris,
                  otherUser: this.otherUser
                })
                  .margin({ left: 16, right: 16 })
              } else {
                Column() {
                  Text('点击下方按钮直接签到')
                    .fontSize(16)
                    .fontColor($r('app.color.secondary_text'))
                }
                .alignItems(HorizontalAlign.Start)
                .padding({ top: 12, left: 16 })
              }
            } else if (this.activityInfo?.signType === SignType.LOCATION) {
              Column() {
                this.LocationCard()
              }
              .margin({ left: 16, right: 16 })
            } else if (this.activityInfo?.signType === SignType.GESTURE) {
              Column() {
                this.GestureSignCard()
              }
              .margin({ left: 16, right: 16 })
            } else if (this.activityInfo.signType === SignType.QRCODE) {
              Column() {
                this.QRCodeCard()
              }
              .margin({ left: 16, right: 16 })
            } else if (this.activityInfo.signType === SignType.PASSWORD) {
              Column() {
                this.PasswordSignCard()
              }
              .margin({ left: 16, right: 16 })
            } else {
              Text('未支持的签到类型')
                .fontColor($r('app.color.text_placeholder'))
                .padding(32)
            }
          }
          .width('100%')
          .layoutWeight(1)

          Column() {
            if (this.prepareHint() !== '') {
              Text(this.prepareHint())
                .fontSize(13)
                .fontColor($r('app.color.unsignable'))
                .margin({ bottom: 8 })
            }
            Row({ space: 12 }) {
              if (this.signOutAvailable()) {
                LightButton({
                  label: '签退',
                  btnEnabled: this.canSign,
                  bgColor: $r('app.color.unsignable'),
                  btnFontSize: 18,
                  btnHeight: 48,
                  onButton: () => {
                    this.executeSignOutFlow()
                  }
                })
                  .layoutWeight(1)
              }
              LightButton({
                label: '立即签到',
                btnEnabled: this.canSign && this.prepareHint() === '',
                bgColor: $r('app.color.class_button'),
                btnFontSize: 18,
                btnHeight: 48,
                onButton: () => {
                  this.showSignConfirmDialog()
                }
              })
                .layoutWeight(1)
            }
            .width('90%')
          }
          .width('100%')
          .padding({ top: 8, bottom: 16 })
          .backgroundColor($r('app.color.page_background'))
        }
        .height('100%')
        .backgroundColor($r('app.color.list_item_bg'))
        .bindSheet($$this.captchaSheetShow, this.CaptchaSheetBuilder, {
          title: { title: '签到验证码' },
          backgroundColor: $r('app.color.dialog'),
          detents: [SheetSize.MEDIUM, SheetSize.LARGE],
          onWillDismiss: (dismissAction: DismissSheetAction) => {
            // 用户点 ✕/蒙层/下拉关闭弹层时视为跳过该用户,否则 captchaResolver 永不回调,签到流程会挂起
            this.captchaResolver?.(null)
            this.captchaResolver = null
            dismissAction.dismiss()
          }
        })

        if (this.customScanShow) {
          this.CustomScanBuilder()
        }
        if (this.photoCaptureShow) {
          this.PhotoCaptureBuilder()
        }
        }
        .width('100%')
        .height('100%')
      } else {
        Column() {
          Text('参数加载失败').fontColor($r('app.color.text_placeholder'))
        }.justifyContent(FlexAlign.Center).height('100%')
      }
    }
    .hideTitleBar(false)
    .title('签到', {
      backgroundColor: $r('app.color.page_background')
    })
    .onAppear(() => {
      this.initPageData(); // 统一数据初始化入口
    })
  }

  // ---------------- 初始化 ----------------

  private async initPageData() {
    // 扫码器版本偏好先就绪，点击签到时才能走对分支
    await this.loadScanModePref()
    const dbManager = DatabaseManager.getInstance()
    // 获取当前用户信息
    const currentUser = await dbManager.getUserByPosition(1, true) as UserDataAndId;

    if (!this.activityInfo || !currentUser) {
      return;
    }

    // 克隆登录时活动属于克隆用户的课程：活动级请求（详情/位置/手势密码校验/enc）
    // 全部走克隆会话；逐用户签到仍用各自 cookies（hostCookies 由此承载会话 cookies）
    this.hostCookies = this.cloneSessionCookies !== ''
      ? this.cloneSessionCookies
      : currentUser.cookies;
    this.commonQueryParams.activeId = this.activityInfo.ActivityId

    // 获取活动完整详情（验证码/人脸/拍照要求）
    try {
      this.signDetail = await Sign.GetActiveDetail(this.hostCookies, this.activityInfo.ActivityId)
      this.faceRequired = this.signDetail.openCheckFaceFlag === 1
      this.ifPhoto = this.signDetail.ifphoto
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Failed to load active detail: ${e.message}`);
      this.ifPhoto = false
    }

    // 如果是位置签到，获取位置信息
    if (this.activityInfo.signType === SignType.LOCATION) {
      try {
        const locName =
          (await Sign.GetLocationSignInfo(this.hostCookies, this.activityInfo.ActivityId))['locationText'] as string
        this.DestinationLocationName = locName ? locName : '该签到无要求位置'
      } catch (e) {
        this.DestinationLocationName = '位置信息获取失败'
      }
    }

    // 加载其他可签到用户
    this.loadOtherUsers(dbManager, this.activityInfo);
  }

  private async loadOtherUsers(dbManager: DatabaseManager, actInfo: ActivityInfo) {
    const newUserList: userMenu[] = []
    const autoSelectIds: number[] = [] // 自动选择未签到的用户

    // Get user count first
    const userCount = await dbManager.getTableCount('OtherUser')

    // Load main user and other users in parallel
    const loadMainUserPromise = this.loadSingleUser(dbManager, actInfo, 0, true);

    // Create promises for all other users
    const otherUserPromises: Promise<userMenu | null>[] = [];
    for (let i = 1; i <= userCount; i++) {
      otherUserPromises.push(this.loadSingleUser(dbManager, actInfo, i, false));
    }

    // Execute all promises in parallel using allSettled for better error handling
    const results = await Promise.allSettled([
      loadMainUserPromise,
      ...otherUserPromises
    ]);

    // Process main user result
    const mainUserSettled = results[0];
    if (mainUserSettled.status === 'fulfilled' && mainUserSettled.value) {
      const mainUserResult = mainUserSettled.value;
      newUserList.push(mainUserResult);
      if (mainUserResult.SignPermission === 1) {
        autoSelectIds.push(mainUserResult.id);
      }
    }

    // Process other user results
    for (let i = 1; i < results.length; i++) {
      const userSettled = results[i];
      if (userSettled.status === 'fulfilled' && userSettled.value) {
        const userResult = userSettled.value;
        newUserList.push(userResult);
        if (userResult.SignPermission === 1) {
          autoSelectIds.push(userResult.id);
        }
      }
    }

    this.otherUser = newUserList;
    // 默认选中所有未签到的用户
    this.signIdArray = autoSelectIds;
  }

  /**
   * 加载单个用户的可签到状态（0=主用户，N=OtherUser 第 N 条）
   */
  private async loadSingleUser(
    dbManager: DatabaseManager,
    actInfo: ActivityInfo,
    position: number,
    isHost: boolean
  ): Promise<userMenu | null> {
    try {
      const userInfo = await dbManager.getUserById(position);
      if (!userInfo) {
        return null;
      }

      const loginInfo = await loginFunction.getUserInfo(userInfo.cookies);
      const permission = await Sign.PreSignIn(
        actInfo.ActivityId,
        actInfo.ClassId,
        actInfo.CourseId,
        loginInfo.puid ? parseInt(loginInfo.puid) : loginInfo.uid,
        userInfo.cookies,
        actInfo.ext
      );

      return {
        uname: isHost ? loginInfo.uname + ' (主用户)' : loginInfo.uname,
        id: isHost ? 0 : position,
        SignPermission: permission
      };
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Failed to load user at position ${position}`, e);
      return null;
    }
  }

  // ---------------- 签到/签退编排 ----------------

  /**
   * 就绪检查：返回就绪提示文案，空串表示可以签到
   */
  private prepareHint(): string {
    if (this.signIdArray.length === 0) {
      return '请先选择签到用户'
    }
    const selected = this.signIdArray.length
    // ifphoto 仅属于拍照/普通签到(otherId=0)，其它类型忽略该标记（对齐上游）
    if (this.ifPhoto && this.activityInfo?.signType === SignType.NORMAL) {
      const uploaded = this.objectidArr.filter(id => id).length
      if (uploaded < selected) {
        return `等待签到图片上传 (${uploaded}/${selected})`
      }
    }
    if (this.faceRequired) {
      const faces = this.faceObjectIdArr.filter(id => id).length
      if (faces < selected) {
        return `该签到需要人脸识别，请先为所选用户准备人脸照片 (${faces}/${selected})`
      }
    }
    if (this.activityInfo?.signType === SignType.LOCATION && !this.commonQueryParams.latitude) {
      return '请先选择签到位置'
    }
    // 对齐上游：二维码签到 ifopenAddress==1 时必须选点后才能扫码
    if (this.activityInfo?.signType === SignType.QRCODE && this.signDetail?.ifopenAddress === 1 &&
      !this.qrPosition) {
      return '该签到要求位置，请先选点'
    }
    if (this.activityInfo?.signType === SignType.GESTURE && !this.pendingSignCode) {
      return '请先绘制并校验手势'
    }
    if (this.activityInfo?.signType === SignType.PASSWORD && !this.pendingSignCode) {
      return '请先输入并校验签到码'
    }
    return ''
  }

  private signOutAvailable(): boolean {
    return this.signDetail !== null && this.signDetail.signOutId > 0 &&
      this.signDetail.signOutPublishTimeStamp > 0
  }

  /**
   * 构造本轮签到的基础公共参数（签到过程中不可变）
   */
  private buildBaseParams(signCode: string, enc: string): CommonSignParams {
    return {
      activeId: this.activityInfo?.ActivityId || '',
      latitude: this.commonQueryParams.latitude,
      longitude: this.commonQueryParams.longitude,
      address: this.commonQueryParams.address,
      enc: enc,
      signCode: signCode
    }
  }

  // 3. 逻辑方法：显示签到确认对话框
  private showSignConfirmDialog() {
    if (this.signIdArray.length === 0) {
      AlertDialog.show({
        title: '提示',
        message: '请先选择至少一个用户',
        confirm: {
          value: '知道了',
          action: () => {
            this.otherUserDialogIsShow = true
          }
        }
      })
      return
    }

    const selectedUsers = this.otherUser.filter(u => this.signIdArray.includes(u.id));
    const userNames = selectedUsers.map(u => u.uname).join('、');

    AlertDialog.show({
      title: '确认签到',
      message: `即将为以下用户签到：\n${userNames}\n\n是否继续？`,
      primaryButton: {
        value: '修改用户',
        action: () => {
          this.otherUserDialogIsShow = true
        }
      },
      secondaryButton: {
        value: '确认签到',
        action: () => {
          this.handleSignAction()
        }
      }
    })
  }

  private async handleSignAction() {
    const hint = this.prepareHint()
    if (hint) {
      promptAction.showToast({ message: hint })
      return
    }

    this.canSign = false
    if (this.activityInfo?.signType === SignType.QRCODE) {
      // 二维码签到：对齐上游 lat/lng 固定 -1，自选位置以 location JSON 提交
      this.commonQueryParams.latitude = '-1'
      this.commonQueryParams.longitude = '-1'
      this.commonQueryParams.address = ''
      if (this.qrPosition) {
        const position = this.qrPosition
        this.commonQueryParams.location =
          `{"result":1,"latitude":"${position.latitude.toFixed(6)}","longitude":"${position.longitude.toFixed(6)}","address":"${position.address}","mockData":"{\\"strategy\\":0,\\"probability\\":-1}"}`
      } else {
        this.commonQueryParams.location = ''
      }

      // enc 由 executeSignFlow 逐用户拉起扫码器现取现用：每位用户独立扫码，
      // 避免串行复用同一 enc 时尾部用户撞上二维码过期
      await this.executeSignFlow('', '')
      return;
    }

    // 非扫码签到：统一签到流程
    let encForSign = this.commonQueryParams.enc ?? ''
    if (this.activityInfo?.signType === SignType.LOCATION && !encForSign && this.hostCookies) {
      encForSign = await Sign.GetSignEnc(this.hostCookies, this.activityInfo?.ActivityId || '')
      hilog.info(DOMAIN, TAG, `Location sign enc: ${encForSign || '(empty)'}`)
    }
    await this.executeSignFlow(this.pendingSignCode, encForSign)
  }

  /**
   * 统一签到流程：所有签到类型共用同一条执行路径
   * 逐个用户签到（间隔 200ms，对齐上游），支持验证码与人脸，二维码过期中断剩余用户
   * 二维码签到：每位用户签到前独立拉起扫码器现取 enc（串行 await 确保上一次扫码页
   * 已关闭后再拉起下一次，startScanForResult 无并发限制，文档要求在页面生命周期内调用）
   */
  private async executeSignFlow(signCode: string, enc: string): Promise<void> {
    const hashTable = new Map<string, string[]>()
    // 快照勾选列表，避免签到过程中修改勾选导致错位
    const targetIds = this.signIdArray.slice()
    const isQrScan = this.activityInfo?.signType === SignType.QRCODE
    // 新版扫码器：先连续收满全部 enc（面板内 rescan），再逐人签到；
    // 旧版：在循环内为每位用户单独拉起系统扫码页
    let collectedEncs: string[] = []
    if (isQrScan && this.useCustomScanner) {
      collectedEncs = await this.openCustomScan(targetIds.length)
      hilog.info(DOMAIN, TAG, `Custom scan collected ${collectedEncs.length}/${targetIds.length} enc`)
    }

    for (let i = 0; i < targetIds.length; i++) {
      let encForUser = enc
      if (isQrScan) {
        const label = targetIds[i] === 0 ? '主用户' : `用户${targetIds[i]}`
        if (this.useCustomScanner) {
          // 新版扫码器：按收集顺序与勾选顺序一一绑定，缺码的用户记为未处理
          encForUser = collectedEncs[i] || ''
          if (!encForUser) {
            await this.recordOutcome(hashTable,
              { kind: 'skipped', message: '未收集到该用户的签到码', needCaptcha: false }, label, 'sign',
              '', targetIds[i] === 0)
            continue
          }
        } else {
          const menu = this.otherUser.find(u => u.id === targetIds[i])
          const scan = await this.scanQrEnc(menu ? menu.uname : label)
          if (scan.status === 'cancel') {
            // 用户取消或扫码器不可用：为当前及剩余用户补记结果后中断，避免结果对话框静默缺人
            for (let j = i; j < targetIds.length; j++) {
              const restLabel = targetIds[j] === 0 ? '主用户' : `用户${targetIds[j]}`
              await this.recordOutcome(hashTable,
                { kind: 'skipped', message: '已取消扫码，未签到', needCaptcha: false }, restLabel, 'sign',
                '', targetIds[j] === 0)
            }
            break
          }
          if (scan.status === 'format') {
            promptAction.showToast({ message: '二维码内容缺少 enc，已跳过该用户', duration: 2000 })
            await this.recordOutcome(hashTable,
              { kind: 'error', message: '二维码内容缺少 enc', needCaptcha: false }, label, 'sign',
              '', targetIds[i] === 0)
            continue
          }
          encForUser = scan.enc
        }
      }
      try {
        const userInfo = await this.requireUser(targetIds[i])
        const baseParams = this.buildBaseParams(signCode, encForUser)
        const outcome =
          await this.signSingleUser(userInfo, this.objectidArr[i] || '', this.faceObjectIdArr[i] || '',
            baseParams, hashTable)
        if (outcome.kind === 'qrcodeExpired') {
          promptAction.showToast({ message: '签到二维码已过期，请重新扫码', duration: 2000 })
          break
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `User ${targetIds[i]} sign error`, e)
      }
      // 对齐上游代签用户间隔
      if (i < targetIds.length - 1) {
        await new Promise<void>((resolve) => setTimeout(resolve, Sign.NEXT_SIGN_INTERVAL_MS))
      }
    }

    // 验证码弹层整轮复用：流程结束统一关闭（先关弹层再弹结果对话框）
    this.captchaSheetShow = false
    this.captchaResolver = null

    this.showSignResult(hashTable);
    await this.refreshUserPermissions()
    this.canSign = true
  }

  /**
   * 拉起系统扫码器获取二维码签到 enc（每位用户一次，现取现用）
   * startScanForResult 仅三种错误：401 参数错误、1000500001 内部错误、1000500002 用户取消；
   * 取消与内部错误统一按 cancel 处理（中断本轮），Promise 永不 reject 以简化调用方
   */
  private scanQrEnc(uname: string): Promise<QrScanOutcome> {
    return new Promise<QrScanOutcome>((resolve) => {
      const fail: QrScanOutcome = { status: 'cancel', enc: '' };
      promptAction.showToast({ message: `即将为 ${uname} 扫码`, duration: 2000 })
      try {
        if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
          promptAction.showToast({ message: '设备不支持扫码功能' });
          resolve(fail)
          return;
        }
        const options: scanBarcode.ScanOptions = {
          scanTypes: [scanCore.ScanType.ALL],
          enableMultiMode: true,
          enableAlbum: true
        };
        scanBarcode.startScanForResult(this.getUIContext().getHostContext(), options)
          .then((result: scanBarcode.ScanResult) => {
            const parse = UrlTools.parseUrlParams(result.originalValue)
            if (!parse || !parse['enc']) {
              resolve({ status: 'format', enc: '' })
              return;
            }
            hilog.info(DOMAIN, TAG, `Scan successful, enc: ${parse['enc']}`);
            resolve({ status: 'ok', enc: parse['enc'] })
          })
          .catch((error: BusinessError) => {
            hilog.info(DOMAIN, TAG,
              `Scan cancelled or failed. Code:${error.code}, message: ${error.message}`);
            if (error.code !== 1000500002) {
              promptAction.showToast({ message: '扫码失败，请重试' });
            }
            resolve(fail)
          });
      } catch (error) {
        hilog.error(DOMAIN, TAG, `Failed to start the scanning service: ${(error as Error).message}`);
        resolve(fail)
      }
    })
  }

  /** 读取扫码器版本偏好：读取失败或未设置时回落到旧版（系统扫码页） */
  private async loadScanModePref() {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext
      const pref = await preferences.getPreferences(context, SETTINGS_PREF_NAME)
      this.useCustomScanner = await pref.get(PREF_CUSTOM_SCAN_ENABLED, false) as boolean
    } catch (e) {
      this.useCustomScanner = false
      hilog.error(DOMAIN, TAG, `Load scan mode pref failed: ${(e as Error).message}`)
    }
  }

  /**
   * 新版扫码器：打开全屏连续扫码面板，收集 expectedCount 个 enc
   * 用户提前退出时返回已收集到的部分结果（长度可能小于 expectedCount）
   */
  private collectEncs(expected: number): Promise<string[]> {
    this.collectedEncs = []
    this.scanExpected = expected
    this.scanEncResolver = null
    return new Promise<string[]>((resolve) => {
      this.scanEncResolver = resolve
    })
  }

  /**
   * 打开扫码覆盖层
   * 调用方在「确认签到」对话框回调里触发，此时对话框正在关闭：
   * 必须等它彻底关闭后再挂载扫码面板，否则面板会被对话框的遮罩收尾连带拆掉。
   */
  private async openCustomScan(expected: number): Promise<string[]> {
    // 等两帧 + 一段余量，确保 AlertDialog 关闭动画（约 100~300ms）完全结束
    await new Promise<void>((resolve) => setTimeout(resolve, CUSTOM_SCAN_AFTER_DIALOG_MS))
    const pending = this.collectEncs(expected)
    this.customScanShow = true
    return pending
  }

  /** 面板收满或用户退出：关闭覆盖层并回传已收集的码值 */
  private finishCustomScan() {
    this.customScanShow = false
    const encs = this.collectedEncs.slice()
    this.scanEncResolver?.(encs)
    this.scanEncResolver = null
  }

  /** 拍照面板收满或取消：把结果交给 photoPicker 上传 */
  private finishPhotoCapture(collected: boolean = true) {
    this.photoCaptureShow = false
    if (!collected) {
      const context = this.getUIContext().getHostContext() as Context;
      cleanupCaptureFiles(context, this.photoCaptureUrisBuf);
    }
    const uris = collected ? this.photoCaptureUrisBuf.slice() : []
    this.photoCaptureUrisBuf = []
    this.photoCaptureUris = uris
  }

  /**
   * 为单个用户执行签到（每个用户使用独立的参数对象，避免共享可变状态）
   */
  private async signSingleUser(userInfo: UserDataAndId, photoObjId: string, faceObjId: string,
    baseParams: CommonSignParams, map: Map<string, string[]>): Promise<SignOutcome> {
    const loginInfo = await loginFunction.getUserInfo(userInfo.cookies)
    const uidForSign = loginInfo.puid ? loginInfo.puid : userInfo.uid.toString()
    const activityId = this.activityInfo?.ActivityId || ''
    const referer = ChaoXingApi.URL_PRE_SIGN.buildUrl({
      courseId: this.activityInfo?.CourseId || '',
      classId: this.activityInfo?.ClassId || '',
      activePrimaryId: activityId,
      uid: uidForSign
    }).toString()

    const persistCookies = async (): Promise<void> => {
      try {
        const snapshot = ChaoxingCookieJar.snapshot(cookieSessionKey(userInfo.cookies))
        if (snapshot) {
          await DatabaseManager.getInstance().updateUser(userInfo.id, { cookies: snapshot }, userInfo.isHost)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `Persist merged cookies failed: ${(e as Error).message}`)
      }
    }
    const finish = async (outcome: SignOutcome): Promise<SignOutcome> => {
      await persistCookies()
      if (outcome.kind === 'faceFail') {
        outcome = { kind: 'face', message: outcome.message, needCaptcha: false }
      }
      await this.recordOutcome(map, outcome, loginInfo.uname, 'sign', uidForSign, userInfo.isHost,
        this.ifPhoto ? 'photo' : '')
      return outcome
    }

    const params: CommonSignParams = {
      activeId: baseParams.activeId,
      latitude: baseParams.latitude,
      longitude: baseParams.longitude,
      address: baseParams.address,
      enc: baseParams.enc,
      signCode: baseParams.signCode
    }
    if (this.ifPhoto && photoObjId) {
      params.objectId = photoObjId
    }
    // 人脸参数（对齐上游 addFaceRecognitionParameter 终局）：clientId/referer 任一失败硬失败，不无脸续签
    let currentFaceId = faceObjId
    if (faceObjId) {
      params.courseId = this.activityInfo?.CourseId || ''
      params.currentFaceId = faceObjId
      try {
        const faceResult = await FaceApi.CheckFaceResultAndGetEnc(userInfo.cookies,
          activityId, faceObjId, loginInfo.clientId, referer)
        params.faceEnc = faceResult.enc
        if (faceResult.code) {
          params.faceCode = faceResult.code
        }
        params.faceFailConfirmed = '0'
      } catch (e) {
        return finish({ kind: 'face', message: (e as Error).message, needCaptcha: false })
      }
    }

    const userQueryParams: UserQueryObject = {
      uid: uidForSign,
      name: loginInfo.uname,
      fid: loginInfo.fid.toString()
    }

    let raw = await Sign.DoSignInV2(userInfo.cookies, params, userQueryParams)
    let outcome = parseSignResult(raw)

    // faceFail_<code> 首次重签一次（对齐上游 retrySignWithFaceFailConfirmed）：带 faceFailCode + faceFailConfirmed=1
    if (outcome.kind === 'faceFail' && outcome.faceFailCode !== null && outcome.faceFailCode !== undefined) {
      const retryParams: CommonSignParams = {
        activeId: params.activeId,
        latitude: params.latitude,
        longitude: params.longitude,
        address: params.address,
        enc: params.enc,
        objectId: params.objectId,
        signCode: params.signCode,
        courseId: params.courseId,
        currentFaceId: params.currentFaceId,
        faceEnc: params.faceEnc,
        faceCode: params.faceCode,
        faceFailCode: outcome.faceFailCode.toString(),
        faceFailConfirmed: '1'
      }
      raw = await Sign.DoSignInV2(userInfo.cookies, retryParams, userQueryParams)
      outcome = parseSignResult(raw)
    }

    // AntiCheat：先 validate 恢复（对齐上游 tryResendWhenSignFailed 顺序）
    let captchaValidate: string | null = null
    if (outcome.kind === 'antiCheat') {
      try {
        const validate = await this.requestCaptcha(userInfo.cookies, loginInfo.uname, uidForSign)
        if (validate) {
          if (validate.trim() === '') {
            return finish({ kind: 'error', message: '验证码凭据为空，请重新验证', needCaptcha: false })
          }
          const retryParams: CommonSignParams = {
            activeId: params.activeId,
            latitude: params.latitude,
            longitude: params.longitude,
            address: params.address,
            enc: params.enc,
            objectId: params.objectId,
            signCode: params.signCode,
            courseId: params.courseId,
            currentFaceId: params.currentFaceId,
            faceEnc: params.faceEnc,
            faceCode: params.faceCode,
            faceFailConfirmed: params.faceFailConfirmed,
            enc2: outcome.signEnc2 ? outcome.signEnc2 : undefined
          }
          raw = await Sign.DoSignInV2(userInfo.cookies, retryParams, userQueryParams, validate)
          captchaValidate = validate
          outcome = parseSignResult(raw)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `AntiCheat validate resend failed: ${(e as Error).message}`)
      }
    }

    // AntiCheat 且 validate 未恢复：restylize 换图重签（对齐上游 tryResendWithRestylizeFaceImage；源图回下载当前图）
    if (outcome.kind === 'antiCheat' && currentFaceId) {
      try {
        const context = this.getUIContext().getHostContext() as Context
        const srcPath = context.cacheDir + '/' + ChaoxingUtils.generatePhotoName() + '_restyle_src.jpg'
        const dstPath = context.cacheDir + '/' + ChaoxingUtils.generatePhotoName() + '_restyle.jpg'
        await FaceApi.DownloadFaceImage(currentFaceId, srcPath)
        await randomizeStylizeImage(srcPath, dstPath)
        const puid = loginInfo.puid ? loginInfo.puid : userInfo.uid.toString()
        const newObjectId = await uploadImageForObject(context, userInfo.cookies, puid, dstPath, undefined, false)
        const faceResult = await FaceApi.CheckFaceResultAndGetEnc(userInfo.cookies,
          activityId, newObjectId, loginInfo.clientId, referer)
        const retryParams: CommonSignParams = {
          activeId: params.activeId,
          latitude: params.latitude,
          longitude: params.longitude,
          address: params.address,
          enc: params.enc,
          objectId: params.objectId,
          signCode: params.signCode,
          courseId: params.courseId,
          currentFaceId: newObjectId,
          faceEnc: faceResult.enc,
          faceCode: faceResult.code ? faceResult.code : params.faceCode,
          faceFailConfirmed: '0',
          enc2: params.enc2
        }
        raw = await Sign.DoSignInV2(userInfo.cookies, retryParams, userQueryParams,
          captchaValidate ? captchaValidate : undefined)
        outcome = parseSignResult(raw)
        currentFaceId = newObjectId
        params.currentFaceId = newObjectId
        params.faceEnc = faceResult.enc
        if (faceResult.code) {
          params.faceCode = faceResult.code
        }
        params.faceFailConfirmed = '0'
      } catch (e) {
        hilog.error(DOMAIN, TAG, `AntiCheat restylize resend failed: ${(e as Error).message}`)
      }
    }

    // 需要验证码：弹窗完成后带 validate 重新签到；已带 validate 再回 validate 按上游守卫失败
    if (outcome.needCaptcha) {
      if (captchaValidate) {
        return finish({ kind: 'error', message: '验证码凭据未被接受，请重新验证', needCaptcha: false })
      }
      const validate = await this.requestCaptcha(userInfo.cookies, loginInfo.uname, uidForSign)
      if (validate) {
        const retryParams: CommonSignParams = {
          activeId: params.activeId,
          latitude: params.latitude,
          longitude: params.longitude,
          address: params.address,
          enc: params.enc,
          objectId: params.objectId,
          signCode: params.signCode,
          courseId: params.courseId ? params.courseId : undefined,
          currentFaceId: params.currentFaceId,
          faceEnc: params.faceEnc,
          faceCode: params.faceCode,
          faceFailConfirmed: params.faceFailConfirmed,
          enc2: outcome.signEnc2 ? outcome.signEnc2 : undefined
        }
        raw = await Sign.DoSignInV2(userInfo.cookies, retryParams, userQueryParams, validate)
        outcome = parseSignResult(raw)
        if (outcome.needCaptcha) {
          return finish({ kind: 'error', message: '验证码凭据未被接受，请重新验证', needCaptcha: false })
        }
      } else {
        outcome = { kind: 'error', message: '验证码校验被跳过', needCaptcha: false }
      }
    }

    return finish(outcome)
  }

  /**
   * 页面级签退：为所有勾选用户逐个签退
   */
  private async executeSignOutFlow() {
    if (this.signIdArray.length === 0) {
      promptAction.showToast({ message: '请选择至少一个用户' })
      return
    }

    this.canSign = false
    const hashTable = new Map<string, string[]>()
    const targetIds = this.signIdArray.slice()
    for (let i = 0; i < targetIds.length; i++) {
      let label = targetIds[i] === 0 ? '主用户' : `用户${targetIds[i]}`
      let signUid = ''
      let isHost = targetIds[i] === 0
      try {
        const userInfo = await this.requireUser(targetIds[i])
        isHost = userInfo.isHost
        const loginInfo = await loginFunction.getUserInfo(userInfo.cookies)
        if (loginInfo.uname) {
          label = loginInfo.uname
        }
        signUid = loginInfo.puid ? loginInfo.puid : userInfo.uid.toString()
        const info = await Sign.GetSignInfo(userInfo.cookies, this.activityInfo?.ActivityId || '')
        if (info.signOutId <= 0) {
          await this.recordOutcome(hashTable, { kind: 'none', message: '该用户无可用签退', needCaptcha: false },
            label, 'signout', signUid, isHost)
        } else {
          await Sign.DoSignOut(userInfo.cookies, info.signInId, info.signOutId)
          await this.recordOutcome(hashTable, { kind: 'success', message: '签退成功', needCaptcha: false },
            label, 'signout', signUid, isHost)
        }
      } catch (e) {
        hilog.error(DOMAIN, TAG, `User ${targetIds[i]} sign out error`, e)
        await this.recordOutcome(hashTable,
          { kind: 'error', message: `签退失败: ${(e as Error).message}`, needCaptcha: false },
          label, 'signout', signUid, isHost)
      }
      if (i < targetIds.length - 1) {
        await new Promise<void>((resolve) => setTimeout(resolve, Sign.NEXT_SIGN_INTERVAL_MS))
      }
    }

    this.showSignResult(hashTable)
    await this.refreshUserPermissions()
    this.canSign = true
  }

  private async requireUser(userId: number): Promise<UserDataAndId> {
    const userInfo = await DatabaseManager.getInstance().getUserById(userId)
    if (!userInfo) {
      throw new Error(`用户 ${userId} 不存在`)
    }
    return userInfo
  }

  /**
   * 弹出滑块验证码并等待用户完成校验
   * @returns validate 值；用户跳过返回 null
   */
  private requestCaptcha(userCookies: string, uname: string, uid: string): Promise<string | null> {
    this.captchaUser = {
      cookies: userCookies,
      uname: uname,
      refererParams: {
        courseId: this.activityInfo?.CourseId || '',
        classId: this.activityInfo?.ClassId || '',
        activePrimaryId: this.activityInfo?.ActivityId || '',
        uid: uid
      }
    }
    // 弹层已打开时自增会话号即原地换内容；仅首次才真正拉起弹层
    this.captchaSession++
    this.captchaSheetShow = true
    return new Promise<string | null>((resolve) => {
      this.captchaResolver = resolve
    })
  }

  /**
   * 按用户名聚合同类签到结果（key = kind|message），并写入本地签到统计
   * @param action 'sign' = 签到 | 'signout' = 签退（统计记录的操作类型）
   */
  private async recordOutcome(map: Map<string, string[]>, outcome: SignOutcome, uname: string,
    action: string = 'sign', uid: string = '', isHost: boolean = false, subtype: string = '') {
    const key = `${outcome.kind}|${outcome.message}`
    if (map.has(key)) {
      map.get(key)!.push(uname)
    } else {
      map.set(key, [uname])
    }
    await this.logSignRecord(outcome, uname, action, uid, isHost, subtype)
  }

  /**
   * 签到统计只落本地库（详细记录不上传；排行榜由启动时/手动的每日聚合上报负责）
   */
  private async logSignRecord(outcome: SignOutcome, uname: string, action: string, uid: string = '',
    isHost: boolean = false, subtype: string = '') {
    const record: SignRecordData = {
      uname: uname,
      activityId: this.activityInfo?.ActivityId || '',
      activityName: this.activityInfo?.ActivityName || '',
      signType: this.activityInfo?.signType || '',
      action: action,
      kind: outcome.kind,
      message: outcome.message,
      uid: uid,
      isHost: isHost,
      subtype: subtype
    }
    try {
      const result = await DatabaseManager.getInstance().insertSignRecord(record)
      if (result !== 1) {
        hilog.error(DOMAIN, TAG, 'Failed to log sign record: insert returned 0')
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Failed to log sign record: ${(e as Error).message}`)
    }
  }

  /**
   * 签到/签退结束后刷新用户权限状态（已签到/可签到/无权限）
   */
  private async refreshUserPermissions() {
    if (!this.activityInfo) {
      return
    }
    try {
      await this.loadOtherUsers(DatabaseManager.getInstance(), this.activityInfo)
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Refresh user permissions failed: ${(e as Error).message}`)
    }
  }

  private showSignResult(hashTable: Map<string, string[]>) {
    let message = '';
    hashTable.forEach((names, key) => {
      const separator = key.indexOf('|')
      const kind = separator >= 0 ? key.substring(0, separator) : 'error'
      const result = separator >= 0 ? key.substring(separator + 1) : key
      const displayNames = names.filter(name => name).join(', ')
      if (kind === 'success') {
        message += displayNames ? `✅ ${result}: ${displayNames}\n` : `✅ ${result}\n`
      } else if (kind === 'already') {
        message += displayNames ? `⚠️ ${result}: ${displayNames}\n` : `⚠️ ${result}\n`
      } else {
        message += displayNames ? `❌ ${result}: ${displayNames}\n` : `❌ ${result}\n`
      }
    });

    if (message === '') {
      message = '未进行任何签到操作';
    }

    AlertDialog.show({
      title: '签到结果',
      message: message,
      confirm: {
        value: '确定',
        action: () => {
        }
      }
    })
  }
}

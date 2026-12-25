import { customScan, detectBarcode, scanBarcode, scanCore } from '@kit.ScanKit';
import { abilityAccessCtrl, common, Context, Permissions } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { camera } from '@kit.CameraKit';
import { image } from '@kit.ImageKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { curves, display } from '@kit.ArkUI';
import UrlTools from '../utils/urlTools';
import { ChaoxingUtils } from '../utils/utils';
import { GridLine } from './GridLine';

const TAG = 'CustomCapturePanel';
const DOMAIN = 0x0016;

/** 成功记录一次后延时恢复识别：留出移开手机/换码的时间，避免同一帧被重复计入 */
const AUTO_RESUME_MS = 1800;
/** 识别到无效码后的重试间隔，避免对同一无效码高频自旋 */
const INVALID_RESUME_MS = 1200;
/** 拍照回调未到达时的兜底解锁时间 */
const CAPTURE_TIMEOUT_MS = 5000;
const CAMERA_PERMISSION: Permissions = 'ohos.permission.CAMERA';
const CAPTURE_CACHE_SUBDIR = 'capture';

export type CaptureMode = 'scan' | 'photo';

/** 删除本组件写入 cacheDir/capture 的临时照片；图库 URI 与其他缓存文件不受影响 */
export function cleanupCaptureFiles(context: Context, uris: string[]): void {
  const prefix = `${context.cacheDir}/${CAPTURE_CACHE_SUBDIR}/`;
  for (const uri of uris) {
    if (!uri.startsWith(prefix) || uri.includes('..')) {
      continue;
    }
    try {
      fs.unlinkSync(uri);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Cleanup capture file failed: ${(e as Error).message}`);
    }
  }
}

/**
 * 官方扫码样式的全屏取景面板，一个组件支持两种连续采集模式：
 * - scan：customScan + rescan 连续识别 enc，支持图库选图识别；
 * - photo：CameraKit 预览 + 拍照输出，同一组件连续拍满 expectedCount 张，支持图库选图。
 * 生命周期：init/start → (rescan 或 capture 循环) → stop → release，缺 release 会泄漏相机流。
 */
@Component
export struct CustomCapturePanel {
  @Prop mode: CaptureMode = 'scan';
  /** 本轮需要收集的数量（= 勾选用户数） */
  @Prop expectedCount: number = 1;
  /** scan 模式每识别到一个新的有效 enc 回调一次 */
  onEnc?: (enc: string) => void
  /** photo 模式每张照片（或图库选图）的本地路径回调一次 */
  onUri?: (uri: string) => void
  /** 收满 expectedCount 个 */
  onComplete?: () => void
  /** 用户主动关闭 */
  onCancel?: () => void

  @State capturedCount: number = 0;
  @State statusText: string = '';
  @State flashlightOn: boolean = false;
  @State fatalError: boolean = false;
  @State capturing: boolean = false;
  @State scanLinePos: number = 0;
  @State isFocusBoxVisible: boolean = false;
  @State focusBoxPosition: Edges = { top: 0, left: 0 };
  @State isShowBlack: boolean = false;
  @State flashBlackOpacity: number = 1;
  @StorageLink('captureWindowActive') @Watch('onWindowActiveChanged') windowActive: boolean = true;

  private xComponentController: XComponentController = new XComponentController();
  private surfaceId: string = '';
  private areaWidth: number = 0;
  private areaHeight: number = 0;
  private surfaceWidth: number = 0;
  private surfaceHeight: number = 0;
  private capturedUris: string[] = [];
  @State private previewWidth: number = 0;
  @State private previewHeight: number = 0;
  private previewProfile?: camera.Profile;
  private previewRatio: number = 1;
  private started: boolean = false;
  private released: boolean = false;
  private lifecycleSeq: number = 0;
  private scanInitialized: boolean = false;
  private scanRunning: boolean = false;
  private resumeTimer: number = -1;
  private captureTimer: number = -1;
  private cameraManager?: camera.CameraManager;
  private cameraInput?: camera.CameraInput;
  private previewOutput?: camera.PreviewOutput;
  private photoOutput?: camera.PhotoOutput;
  private photoSession?: camera.PhotoSession;
  private torchSupported: boolean = false;
  private focusBoxTimer: number = -1;
  private readonly focusBoxSize: Size = { width: 80, height: 80 };

  private actionVerb(): string {
    return this.mode === 'scan' ? '扫' : '拍';
  }

  aboutToDisappear() {
    if (this.focusBoxTimer !== -1) {
      clearTimeout(this.focusBoxTimer);
    }
    this.teardown();
  }

  private onWindowActiveChanged() {
    if (this.windowActive) {
      this.tryStart();
    } else {
      this.suspend();
    }
  }

  /** 底部圆形工具按钮：图标 + 文字标签 */
  @Builder
  ToolButton(label: string, icon: Resource, enabled: boolean, active: boolean, action: () => void) {
    Column({ space: 4 }) {
      Stack({ alignContent: Alignment.Center }) {
        Column()
          .width(44)
          .height(44)
          .borderRadius(22)
          .backgroundColor(active ? $r('app.color.capture_flash_active') : $r('app.color.capture_button_bg'))
        Image(icon)
          .width(22)
          .height(22)
      }
      .width(44)
      .height(44)
      Text(label)
        .fontSize(11)
        .fontColor($r('app.color.text_on_primary'))
    }
    .width(64)
    .enabled(enabled)
    .opacity(enabled ? 1 : 0.35)
    .onClick(() => action())
  }

  /** 扫码模式：方形取景框 + 四角白边 + 扫描线；拍照模式：三分构图网格 */
  @Builder
  ViewfinderOverlay() {
    if (this.mode === 'scan') {
      Stack({ alignContent: Alignment.Center }) {
        // 四角描边
        Column().width(32).height(32)
          .border({ width: { top: 3, left: 3 }, color: $r('app.color.text_on_primary') })
          .borderRadius({ topLeft: 10 })
          .position({ x: 0, y: 0 })
        Column().width(32).height(32)
          .border({ width: { top: 3, right: 3 }, color: $r('app.color.text_on_primary') })
          .borderRadius({ topRight: 10 })
          .position({ x: '100%', y: 0 }).translate({ x: '-100%' })
        Column().width(32).height(32)
          .border({ width: { bottom: 3, left: 3 }, color: $r('app.color.text_on_primary') })
          .borderRadius({ bottomLeft: 10 })
          .position({ x: 0, y: '100%' }).translate({ y: '-100%' })
        Column().width(32).height(32)
          .border({ width: { bottom: 3, right: 3 }, color: $r('app.color.text_on_primary') })
          .borderRadius({ bottomRight: 10 })
          .position({ x: '100%', y: '100%' }).translate({ x: '-100%', y: '-100%' })
        if (!this.fatalError) {
          Column()
            .width('90%')
            .height(2)
            .backgroundColor($r('app.color.signed'))
            .position({ x: '5%', y: `${this.scanLinePos * 100}%` })
            .onAppear(() => {
              this.getUIContext().animateTo(
                { duration: 1800, iterations: -1, playMode: PlayMode.Alternate, curve: Curve.Linear },
                () => { this.scanLinePos = 1; });
            })
        }
      }
      .width('72%')
      .aspectRatio(1)
      .opacity(this.fatalError ? 0.3 : 1)
    } else {
      Stack() {
        GridLine()
        if (this.isFocusBoxVisible) {
          Image($r('app.media.focus_box'))
            .width(this.focusBoxSize.width)
            .height(this.focusBoxSize.height)
            .position(this.focusBoxPosition)
        }
      }
      .width('100%')
      .height('100%')
      .opacity(this.fatalError ? 0.3 : 1)
    }
  }

  /** 点击预览对焦：坐标映射与对焦框取自 CustomCamera 的 PreviewScreenView */
  private showFocusBox(event: ClickEvent) {
    this.isFocusBoxVisible = true;
    if (this.mode === 'photo' && this.photoSession) {
      const displayRotation = (display.getDefaultDisplaySync()?.rotation ?? 0) * 90;
      let point: camera.Point;
      if (displayRotation === 0) {
        point = { x: event.y / this.areaHeight, y: 1 - event.x / this.areaWidth };
      } else if (displayRotation === 90) {
        point = { x: 1 - event.x / this.areaWidth, y: 1 - event.y / this.areaHeight };
      } else if (displayRotation === 180) {
        point = { x: 1 - event.y / this.areaHeight, y: event.x / this.areaWidth };
      } else {
        point = { x: event.x / this.areaWidth, y: event.y / this.areaHeight };
      }
      try {
        if (this.photoSession.isFocusModeSupported(camera.FocusMode.FOCUS_MODE_AUTO)) {
          this.photoSession.setFocusMode(camera.FocusMode.FOCUS_MODE_AUTO);
        }
        if (this.photoSession.isExposureModeSupported(camera.ExposureMode.EXPOSURE_MODE_AUTO)) {
          this.photoSession.setExposureMode(camera.ExposureMode.EXPOSURE_MODE_AUTO);
        }
        this.photoSession.setFocusPoint(point);
        this.photoSession.setMeteringPoint(point);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `Set focus point failed: ${(e as Error).message}`);
      }
    }
    let left = event.x - this.focusBoxSize.width / 2;
    let top = event.y - this.focusBoxSize.height / 2;
    left = Math.min(Math.max(left, 0), Math.max(this.areaWidth - this.focusBoxSize.width, 0));
    top = Math.min(Math.max(top, 0), Math.max(this.areaHeight - this.focusBoxSize.height, 0));
    this.focusBoxPosition = { left, top };
    if (this.focusBoxTimer !== -1) {
      clearTimeout(this.focusBoxTimer);
    }
    this.focusBoxTimer = setTimeout(() => {
      this.focusBoxTimer = -1;
      this.isFocusBoxVisible = false;
      try {
        if (this.photoSession?.isFocusModeSupported(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO)) {
          this.photoSession.setFocusMode(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO);
        }
        if (this.photoSession?.isExposureModeSupported(camera.ExposureMode.EXPOSURE_MODE_CONTINUOUS_AUTO)) {
          this.photoSession.setExposureMode(camera.ExposureMode.EXPOSURE_MODE_CONTINUOUS_AUTO);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `Restore focus mode failed: ${(e as Error).message}`);
      }
    }, 3000);
  }

  /** 拍照瞬间黑屏闪烁，取自 CustomCamera 的 PreviewScreenView */
  private flashBlackAnim() {
    this.flashBlackOpacity = 1;
    this.isShowBlack = true;
    animateToImmediately({
      curve: curves.interpolatingSpring(1, 1, 410, 38),
      delay: 50,
      onFinish: () => {
        this.isShowBlack = false;
        this.flashBlackOpacity = 1;
      }
    }, () => {
      this.flashBlackOpacity = 0;
    });
  }

  private async ensureCameraPermission(): Promise<boolean> {
    try {
      const atManager = abilityAccessCtrl.createAtManager();
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const result = await atManager.requestPermissionsFromUser(context, [CAMERA_PERMISSION]);
      return result.authResults.every((r: number) => r === 0);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Request camera permission failed: ${(e as Error).message}`);
      return false;
    }
  }

  /** surface 与尺寸都就绪后只启动一次 */
  private async tryStart() {
    if (this.started || this.released || !this.windowActive ||
      !this.surfaceId || this.areaWidth <= 0 || this.areaHeight <= 0) {
      return;
    }
    if (this.mode === 'photo' && (!this.previewProfile || this.surfaceWidth <= 0 ||
      Math.abs(this.surfaceWidth - this.previewWidth) > 1 ||
      Math.abs(this.surfaceHeight - this.previewHeight) > 1)) {
      return;
    }
    this.started = true;
    const token = ++this.lifecycleSeq;
    const granted = await this.ensureCameraPermission();
    if (!granted) {
      this.started = false;
      this.fatalError = true;
      this.statusText = '未获得相机权限，请到系统设置开启后重试';
      return;
    }
    if (this.released || !this.windowActive || token !== this.lifecycleSeq) {
      this.started = false;
      return;
    }
    if (this.mode === 'scan') {
      this.startScan();
    } else {
      await this.startPhotoCamera();
    }
  }

  private startScan() {
    try {
      const options: scanBarcode.ScanOptions = {
        scanTypes: [scanCore.ScanType.ALL],
        // 连续单人扫码：关闭多码识别，避免一屏多码时返回值不确定
        enableMultiMode: false,
        // 图库选码由 detectBarcode.decode 单独处理
        enableAlbum: false
      };
      if (!this.scanInitialized) {
        customScan.init(options);
        this.scanInitialized = true;
      }
      const viewControl: customScan.ViewControl = {
        width: this.areaWidth,
        height: this.areaHeight,
        surfaceId: this.surfaceId
      };
      customScan.start(viewControl, (err: BusinessError, data: Array<scanBarcode.ScanResult>) => {
        if (err) {
          hilog.error(DOMAIN, TAG, `Custom scan callback error. Code:${err.code}, message: ${err.message}`);
          this.statusText = '扫码异常，请关闭后重试';
          this.fatalError = true;
          return;
        }
        this.handleScanResult(data);
      });
      this.scanRunning = true;
    } catch (e) {
      this.scanRunning = false;
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, `Start custom scan failed. Code:${err.code}, message: ${err.message}`);
      this.fatalError = true;
      this.statusText = err.code === 201 ? '相机权限被拒绝，无法启动扫码' : '启动扫码失败，请关闭后重试';
    }
  }

  private async startPhotoCamera() {
    let stage = 'setup';
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.cameraManager = camera.getCameraManager(context);
      const cameras = this.cameraManager.getSupportedCameras();
      const backCamera = cameras.find((c: camera.CameraDevice) =>
        c.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK) ?? cameras[0];
      if (!backCamera) {
        throw new Error('No available camera');
      }
      const capability = this.cameraManager.getSupportedOutputCapability(
        backCamera, camera.SceneMode.NORMAL_PHOTO);
      const previewProfile = this.previewProfile ?? capability.previewProfiles[0];
      const ratio = previewProfile.size.width / previewProfile.size.height;
      const photoProfile = capability.photoProfiles.filter((p: camera.Profile) =>
        p.format === camera.CameraFormat.CAMERA_FORMAT_JPEG &&
        Math.abs(p.size.width / p.size.height - ratio) < 0.01)
        .sort((a: camera.Profile, b: camera.Profile) =>
          b.size.width * b.size.height - a.size.width * a.size.height)[0] ?? capability.photoProfiles[0];
      if (!previewProfile || !photoProfile) {
        throw new Error('No available camera profile');
      }
      this.cameraInput = this.cameraManager.createCameraInput(backCamera);
      stage = 'openCameraInput';
      await this.cameraInput.open();
      this.previewOutput = this.cameraManager.createPreviewOutput(previewProfile, this.surfaceId);
      this.photoOutput = this.cameraManager.createPhotoOutput(photoProfile);
      this.photoOutput.on('photoAvailable', this.onPhotoAvailable);
      this.photoSession = this.cameraManager.createSession(
        camera.SceneMode.NORMAL_PHOTO) as camera.PhotoSession;
      stage = 'commitConfig';
      this.photoSession.beginConfig();
      this.photoSession.addInput(this.cameraInput);
      this.photoSession.addOutput(this.previewOutput);
      this.photoSession.addOutput(this.photoOutput);
      await this.photoSession.commitConfig();
      stage = 'startSession';
      await this.photoSession.start();
      try {
        if (this.photoSession.isFocusModeSupported(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO)) {
          this.photoSession.setFocusMode(camera.FocusMode.FOCUS_MODE_CONTINUOUS_AUTO);
        }
        if (this.photoSession.isExposureModeSupported(camera.ExposureMode.EXPOSURE_MODE_CONTINUOUS_AUTO)) {
          this.photoSession.setExposureMode(camera.ExposureMode.EXPOSURE_MODE_CONTINUOUS_AUTO);
        }
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `Enable continuous auto focus failed: ${(e as Error).message}`);
      }
      // isFlashModeSupported 要求在 commitConfig 之后调用，否则会话未配置会导致 start 报 7400103
      try {
        this.torchSupported = this.photoSession.hasFlash() &&
          (this.photoSession.isFlashModeSupported(camera.FlashMode.FLASH_MODE_ALWAYS_OPEN) ||
            this.photoSession.isFlashModeSupported(camera.FlashMode.FLASH_MODE_OPEN));
      } catch (e) {
        hilog.warn(DOMAIN, TAG, `Query flash support failed: ${(e as Error).message}`);
      }
      hilog.info(DOMAIN, TAG, 'Photo camera started');
    } catch (e) {
      const err = e as BusinessError;
      hilog.error(DOMAIN, TAG, `Start photo camera failed at ${stage}. Code:${err.code}, message: ${err.message}`);
      this.fatalError = true;
      this.statusText = '启动相机失败，请关闭后重试';
    }
  }

  private onPhotoAvailable = (err: BusinessError, photo: camera.Photo): void => {
    this.cancelCaptureTimer();
    if (err) {
      hilog.error(DOMAIN, TAG, `Photo available error. Code:${err.code}, message: ${err.message}`);
      this.capturing = false;
      this.statusText = '拍照失败，请重试';
      return;
    }
    this.savePhoto(photo).finally(() => {
      this.capturing = false;
    });
  };

  private async savePhoto(photo: camera.Photo): Promise<void> {
    try {
      const component = await photo.main.getComponent(image.ComponentType.JPEG);
      const buffer = component.byteBuffer as ArrayBuffer;
      if (!buffer || buffer.byteLength === 0) {
        throw new Error('Empty JPEG data');
      }
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const dir = `${context.cacheDir}/${CAPTURE_CACHE_SUBDIR}`;
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      const filePath = `${dir}/${ChaoxingUtils.generatePhotoName()}.jpg`;
      const file = fs.openSync(filePath, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, buffer);
      } finally {
        fs.closeSync(file);
      }
      this.recordCapture(filePath);
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Save photo failed: ${(e as Error).message}`);
      this.statusText = '保存照片失败，请重试';
    } finally {
      await photo.release();
    }
  }

  private async takePhoto() {
    if (this.released || this.capturing || this.fatalError || !this.photoOutput) {
      return;
    }
    if (this.capturedCount >= this.expectedCount) {
      return;
    }
    this.capturing = true;
    this.cancelCaptureTimer();
    this.captureTimer = setTimeout(() => {
      this.captureTimer = -1;
      if (this.capturing) {
        this.capturing = false;
        this.statusText = '拍照超时，请重试';
      }
    }, CAPTURE_TIMEOUT_MS);
    try {
      await this.photoOutput.capture();
      this.flashBlackAnim();
    } catch (e) {
      this.cancelCaptureTimer();
      this.capturing = false;
      this.statusText = '拍照失败，请重试';
      hilog.error(DOMAIN, TAG, `Capture failed: ${(e as Error).message}`);
    }
  }

  /** 图库选择：扫码模式逐张识别 enc，拍照模式直接作为照片收集 */
  private async pickFromGallery() {
    const remaining = this.expectedCount - this.capturedCount;
    if (this.released || remaining <= 0) {
      return;
    }
    try {
      const options = new picker.PhotoSelectOptions();
      options.MIMEType = picker.PhotoViewMIMETypes.IMAGE_TYPE;
      options.maxSelectNumber = remaining;
      const res = await new picker.PhotoViewPicker().select(options);
      const uris = res.photoUris || [];
      for (const uri of uris) {
        if (this.released || this.capturedCount >= this.expectedCount) {
          break;
        }
        if (this.mode === 'scan') {
          await this.decodeGalleryBarcode(uri);
        } else {
          this.recordCapture(uri);
        }
      }
      if (this.mode === 'scan' && !this.fatalError && this.capturedCount < this.expectedCount) {
        this.scheduleRescan(AUTO_RESUME_MS);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, `Gallery select failed: ${(e as Error).message}`);
      this.statusText = '图库选择失败，请重试';
    }
  }

  private async decodeGalleryBarcode(uri: string) {
    try {
      const results = await detectBarcode.decode({ uri }, {
        scanTypes: [scanCore.ScanType.ALL],
        enableMultiMode: false
      });
      const enc = this.extractEnc(results);
      if (!enc) {
        this.statusText = '所选图片不含签到凭据 enc';
        return;
      }
      this.recordCapture(enc);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Decode gallery image failed: ${(e as Error).message}`);
      this.statusText = '图片识码失败，请换一张';
    }
  }

  private extractEnc(data: Array<scanBarcode.ScanResult>): string {
    if (!data || data.length === 0) {
      return '';
    }
    const parse = UrlTools.parseUrlParams(data[0].originalValue);
    return parse && parse['enc'] ? parse['enc'] : '';
  }

  private handleScanResult(data: Array<scanBarcode.ScanResult>) {
    if (this.released) {
      return;
    }
    const enc = this.extractEnc(data);
    if (!enc) {
      this.statusText = '该二维码不含签到凭据 enc，请换一个码';
      this.scheduleRescan(INVALID_RESUME_MS);
      return;
    }
    this.recordCapture(enc);
    // 关键：成功后不立即 rescan，相机会对同一张码连续回调，
    // 延时恢复并给用户换码/移开的时间；收满时 recordCapture 已取消定时器。
    if (!this.released) {
      this.scheduleRescan(AUTO_RESUME_MS);
    }
  }

  private recordCapture(value: string) {
    if (this.released) {
      return;
    }
    this.capturedCount++;
    this.statusText = '';
    if (this.mode === 'scan') {
      this.onEnc?.(value);
    } else {
      this.capturedUris.push(value);
      this.onUri?.(value);
    }
    hilog.info(DOMAIN, TAG, `Collected ${this.actionVerb()} ${this.capturedCount}/${this.expectedCount}`);
    if (this.capturedCount >= this.expectedCount) {
      this.cancelScheduledRescan();
      this.onComplete?.();
      this.teardown();
      return;
    }
  }

  private scheduleRescan(delayMs: number) {
    if (this.released || this.mode !== 'scan') {
      return;
    }
    this.cancelScheduledRescan();
    this.resumeTimer = setTimeout(() => {
      this.resumeTimer = -1;
      this.rescan();
    }, delayMs);
  }

  private cancelScheduledRescan() {
    if (this.resumeTimer !== -1) {
      clearTimeout(this.resumeTimer);
      this.resumeTimer = -1;
    }
  }

  private cancelCaptureTimer() {
    if (this.captureTimer !== -1) {
      clearTimeout(this.captureTimer);
      this.captureTimer = -1;
    }
  }

  /** rescan 返回 void，识别结果继续走 start 的 callback */
  private rescan() {
    if (this.released || this.mode !== 'scan') {
      return;
    }
    try {
      customScan.rescan();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Rescan failed: ${(e as Error).message}`);
    }
  }

  private toggleFlashlight() {
    if (this.released || !this.started || this.fatalError) {
      return;
    }
    try {
      if (this.mode === 'scan') {
        if (this.flashlightOn) {
          customScan.closeFlashLight();
        } else {
          customScan.openFlashLight();
        }
      } else if (this.photoSession) {
        this.photoSession.setFlashMode(this.flashlightOn ?
          camera.FlashMode.FLASH_MODE_CLOSE :
          (this.photoSession.isFlashModeSupported(camera.FlashMode.FLASH_MODE_ALWAYS_OPEN) ?
            camera.FlashMode.FLASH_MODE_ALWAYS_OPEN : camera.FlashMode.FLASH_MODE_OPEN));
      }
      this.flashlightOn = !this.flashlightOn;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Toggle flashlight failed: ${(e as Error).message}`);
    }
  }

  private reuseCapturedPhotos() {
    if (this.released || this.mode !== 'photo' || this.capturedUris.length === 0 ||
      this.capturedCount >= this.expectedCount) {
      return;
    }
    const remaining = this.expectedCount - this.capturedCount;
    for (let i = 0; i < remaining; i++) {
      const uri = this.capturedUris[Math.floor(Math.random() * this.capturedUris.length)];
      this.capturedCount++;
      this.onUri?.(uri);
    }
    hilog.info(DOMAIN, TAG, `Reused ${remaining} photos from ${this.capturedUris.length} captured`);
    this.onComplete?.();
    this.teardown();
  }

  /** 锁屏或退后台时系统强制断流，暂停相机流并在回前台后重建 */
  private async suspend() {
    if (this.released || !this.started) {
      return;
    }
    this.lifecycleSeq++;
    this.started = false;
    this.cancelScheduledRescan();
    this.cancelCaptureTimer();
    this.capturing = false;
    if (this.mode === 'scan') {
      if (this.scanRunning) {
        try { await customScan.stop(); } catch (e) {
          hilog.warn(DOMAIN, TAG, `Suspend custom scan failed: ${(e as Error).message}`);
        }
        this.scanRunning = false;
      }
      return;
    }
    try { this.photoOutput?.off('photoAvailable', this.onPhotoAvailable); } catch (e) {
      hilog.warn(DOMAIN, TAG, `Off photoAvailable failed: ${(e as Error).message}`);
    }
    try { await this.photoSession?.stop(); } catch (e) {
      hilog.warn(DOMAIN, TAG, `Suspend photo session failed: ${(e as Error).message}`);
    }
    try { await this.photoSession?.release(); } catch (e) {
      hilog.warn(DOMAIN, TAG, `Release photo session failed: ${(e as Error).message}`);
    }
    try { await this.previewOutput?.release(); } catch (e) {
      hilog.warn(DOMAIN, TAG, `Release preview output failed: ${(e as Error).message}`);
    }
    try { await this.photoOutput?.release(); } catch (e) {
      hilog.warn(DOMAIN, TAG, `Release photo output failed: ${(e as Error).message}`);
    }
    try { await this.cameraInput?.close(); } catch (e) {
      hilog.warn(DOMAIN, TAG, `Close camera input failed: ${(e as Error).message}`);
    }
    this.photoSession = undefined;
    this.previewOutput = undefined;
    this.photoOutput = undefined;
    this.cameraInput = undefined;
    this.fatalError = false;
  }

  /** 幂等释放：停掉相机流并回收资源 */
  private async teardown() {
    if (this.released) {
      return;
    }
    await this.suspend();
    this.released = true;
    if (this.mode === 'scan') {
      if (this.scanInitialized) {
        try { await customScan.release(); } catch (e) {
          hilog.warn(DOMAIN, TAG, `Release custom scan failed: ${(e as Error).message}`);
        }
        this.scanInitialized = false;
      }
      return;
    }
  }

  build() {
    Stack({ alignContent: Alignment.Center }) {
      XComponent({
        id: 'cxCustomCaptureSurface',
        type: XComponentType.SURFACE,
        controller: this.xComponentController
      })
        .width(this.mode === 'photo' && this.previewWidth > 0 ? this.previewWidth : '100%')
        .height(this.mode === 'photo' && this.previewHeight > 0 ? this.previewHeight : '100%')
        .onLoad(() => {
          this.surfaceId = this.xComponentController.getXComponentSurfaceId();
          this.ensurePreviewAspect();
          this.tryStart();
        })
        .onAreaChange((_oldArea: Area, newArea: Area) => {
          const w = newArea.width;
          const h = newArea.height;
          this.surfaceWidth = typeof w === 'number' ? w : 0;
          this.surfaceHeight = typeof h === 'number' ? h : 0;
          this.tryStart();
        })
        .onDestroy(() => {
          this.teardown();
        })
        .onClick((event: ClickEvent) => {
          if (this.mode === 'photo' && !this.fatalError) {
            this.showFocusBox(event);
          }
        })

      this.ViewfinderOverlay()

      if (this.isShowBlack) {
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Black)
          .opacity(this.flashBlackOpacity)
          .hitTestBehavior(HitTestMode.Transparent)
      }

      Column() {
        Column({ space: 10 }) {
          Row() {
            Stack({ alignContent: Alignment.Center }) {
              Column()
                .width(40)
                .height(40)
                .borderRadius(20)
                .backgroundColor($r('app.color.capture_overlay'))
              Image($r('app.media.capture_close'))
                .width(20)
                .height(20)
            }
            .width(40)
            .height(40)
            .onClick(() => {
              this.teardown();
              this.onCancel?.();
            })
            Blank()
            Text(this.mode === 'scan' ? '扫码签到' : '拍照签到')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_on_primary'))
            Blank()
            Text(`${this.capturedCount} / ${this.expectedCount}`)
              .fontSize(14)
              .fontWeight(FontWeight.Bold)
              .fontColor($r('app.color.text_on_primary'))
              .padding({ left: 12, right: 12, top: 6, bottom: 6 })
              .borderRadius(16)
              .backgroundColor($r('app.color.capture_overlay'))
          }
          .width('100%')
          .padding({ left: 20, right: 20 })
        }
        .width('100%')
        .padding({ top: 52 })

        Blank()

        Column({ space: 18 }) {
          if (this.statusText.length > 0) {
            Text(this.statusText)
              .fontSize(13)
              .fontColor($r('app.color.text_on_primary'))
              .textAlign(TextAlign.Center)
              .maxLines(2)
              .padding({ left: 14, right: 14, top: 8, bottom: 8 })
              .borderRadius(18)
              .backgroundColor($r('app.color.capture_overlay'))
          }

          if (this.mode === 'photo' && this.capturedCount > 0 && this.capturedCount < this.expectedCount) {
            Text('复用这些照片')
              .fontSize(14)
              .fontColor($r('app.color.text_on_primary'))
              .padding({ left: 18, right: 18, top: 8, bottom: 8 })
              .borderRadius(18)
              .backgroundColor($r('app.color.capture_overlay'))
              .onClick(() => this.reuseCapturedPhotos())
          }

          Row() {
            this.ToolButton('图库', $r('app.media.capture_gallery'),
              !this.fatalError && this.capturedCount < this.expectedCount,
              false,
              (): void => { this.pickFromGallery(); })

            Blank()

            if (this.mode === 'photo') {
              Stack({ alignContent: Alignment.Center }) {
                Column()
                  .width(64)
                  .height(64)
                  .borderRadius(32)
                  .border({ width: 1, color: $r('app.color.text_on_primary') })
                Column()
                  .width(48)
                  .height(48)
                  .borderRadius(24)
                  .border({ width: 24, color: $r('app.color.text_on_primary') })
                  .scale({ x: this.capturing ? 0.86 : 1, y: this.capturing ? 0.86 : 1 })
                  .animation({ duration: 150, curve: Curve.EaseOut })
              }
              .width(64)
              .height(64)
              .enabled(!this.fatalError && !this.capturing && this.capturedCount < this.expectedCount)
              .opacity(this.fatalError || this.capturing || this.capturedCount >= this.expectedCount ? 0.4 : 1)
              .onClick(() => this.takePhoto())
            }

            Blank()

            this.ToolButton('照明', $r('app.media.capture_flash'),
              !this.fatalError && (this.mode === 'scan' || this.torchSupported),
              this.flashlightOn,
              (): void => { this.toggleFlashlight(); })
          }
          .width('100%')
          .padding({ left: 36, right: 36 })
          .alignItems(VerticalAlign.Center)
        }
        .width('100%')
        .padding({ bottom: 44 })
      }
      .width('100%')
      .height('100%')
      .justifyContent(FlexAlign.SpaceBetween)
    }
    .width('100%')
    .height('100%')
    .clip(true)
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const w = newArea.width;
      const h = newArea.height;
      this.areaWidth = typeof w === 'number' ? w : 0;
      this.areaHeight = typeof h === 'number' ? h : 0;
      this.updatePreviewLayout();
      if (this.mode === 'photo') {
        this.ensurePreviewAspect();
      }
      this.tryStart();
    })
    .backgroundColor(Color.Black)
  }

  /** 按所选预览流比例铺满组件：超出裁剪、不变形，避免相机流被拉伸 */
  private updatePreviewLayout() {
    if (this.areaWidth <= 0 || this.areaHeight <= 0) {
      return;
    }
    if (this.mode !== 'photo' || !this.previewProfile) {
      this.previewWidth = this.areaWidth;
      this.previewHeight = this.areaHeight;
      return;
    }
    if (this.previewRatio > this.areaWidth / this.areaHeight) {
      this.previewHeight = this.areaHeight;
      this.previewWidth = this.areaHeight * this.previewRatio;
    } else {
      this.previewWidth = this.areaWidth;
      this.previewHeight = this.areaWidth / this.previewRatio;
    }
  }

  /** 按屏幕旋转折算预览流显示比例，优先同比例最高分辨率，避免放大导致的模糊 */
  private async ensurePreviewAspect() {
    if (this.mode !== 'photo' || this.previewProfile || this.areaWidth <= 0 || this.areaHeight <= 0) {
      return;
    }
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const manager = camera.getCameraManager(context);
      const cameras = manager.getSupportedCameras();
      const backCamera = cameras.find((c: camera.CameraDevice) =>
        c.cameraPosition === camera.CameraPosition.CAMERA_POSITION_BACK) ?? cameras[0];
      if (!backCamera) {
        return;
      }
      const capability = manager.getSupportedOutputCapability(backCamera, camera.SceneMode.NORMAL_PHOTO);
      const screenRatio = this.areaWidth / this.areaHeight;
      const displayRotation = (display.getDefaultDisplaySync()?.rotation ?? 0) * 90;
      const isRevert = (backCamera.cameraOrientation + displayRotation) % 180 !== 0;
      const displayedRatio = (p: camera.Profile): number => isRevert
        ? p.size.height / p.size.width
        : p.size.width / p.size.height;
      const best = capability.previewProfiles.reduce((prev: camera.Profile, p: camera.Profile) => {
        const diff = Math.abs(displayedRatio(p) - screenRatio) - Math.abs(displayedRatio(prev) - screenRatio);
        if (Math.abs(diff) > 0.01) {
          return diff < 0 ? p : prev;
        }
        return p.size.width * p.size.height > prev.size.width * prev.size.height ? p : prev;
      }, capability.previewProfiles[0]);
      this.previewRatio = displayedRatio(best);
      this.previewProfile = best;
      this.updatePreviewLayout();
    } catch (e) {
      hilog.warn(DOMAIN, TAG, `Choose preview profile failed: ${(e as Error).message}`);
    }
  }
}

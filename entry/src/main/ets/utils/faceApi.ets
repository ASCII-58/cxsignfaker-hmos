import { ChaoXingApi } from './PublicAPI';
import { Http, writeBufferToFile } from './httpClient';
import { JSON, util } from '@kit.ArkTS';
import CryptoJS from '@ohos/crypto-js';
import { systemDateTime } from '@kit.BasicServicesKit';
import { image } from '@kit.ImageKit';
import fs from '@ohos.file.fs';

/** clientId 解密结果，用于计算人脸 signToken */
export interface ClientIdInfo {
  cid: string;
  sc: string;
}

/** checkFaceResultAndGetEnc 返回值（对齐上游 Pair<String, String?>） */
export interface FaceEncResult {
  enc: string;
  code?: string;
}

export interface FaceResultParam {
  currentFaceId: string;
  LiveDetectionStatus: number;
  collectStatus: number;
  cxtime: string;
  cxcid?: string;
  signToken?: string;
}

/**
 * 人脸识别签到相关接口与 clientId 解密（对齐上游 ChaoxingFaceHelper/ChaoxingDeviceInfoHelper）
 */
export class FaceApi {
  // 上游设备信息 RSA 公钥（X509）解析出的模数与指数，用于 clientId 解密
  static readonly CLIENT_ID_RSA_MODULUS_HEX =
    'BBF5DF0EB748426F1C522120BAC7C482C1306CA454B394B28725462AA0536ED534916B0E2111890E9EF11A2F5572A3157A1D7703AF3C18BDA15969968F40F1677C21D9CB9750C3172689F8121EA4BEA0A5F0E3462CE1C548AA753977DD12EC459245D060957E3CF6396A55A35C412903C764D8982F836C0ABD155FC1534F4849';
  static readonly CLIENT_ID_RSA_EXPONENT = 65537;
  static readonly CLIENT_ID_BLOCK_SIZE = 128;

  /**
   * 获取账号默认人脸照片的 objectId
   */
  static async GetProfileFaceObjectId(cookies: string): Promise<string> {
    const jsonResult = await Http.getJson(ChaoXingApi.URL_GET_PROFILE_FACE_IMAGE.toString(), cookies);
    const oldObjectId = (jsonResult?.['data'] as object)?.['oldObjectId'] as string;
    if (!oldObjectId) {
      throw new Error('获取人脸照片ID失败');
    }
    return oldObjectId;
  }

  /**
   * 校验人脸结果并获取 (faceEnc, code)（对齐上游 checkFaceResultAndGetEnc 终局）：
   * clientId 必填；GET 附 Referer=preSign 原始 URL；code==CFR002 先抛；enc 须非空且 status==1。
   * @param referer 对齐上游 getOriginPreSignUrl().toString()（mobilelearn 原始 host 的 preSign URL）
   */
  static async CheckFaceResultAndGetEnc(cookies: string, activeId: string, objectId: string,
    clientId: string, referer: string): Promise<FaceEncResult> {
    const resolvedClientId = clientId ? clientId.trim() : '';
    if (!resolvedClientId) {
      throw new Error('未取得登录时的人脸签到凭据，请刷新账号信息后重试');
    }
    const url = ChaoXingApi.URL_CHECK_FACE_RESULT.buildUrl({
      'activeId': activeId,
      'faceResult': FaceApi.buildFaceResult(resolvedClientId, objectId)
    }).toString();
    const jsonResult = await Http.getJson(url, cookies, { 'Referer': referer });
    const code = jsonResult?.['code'] as string | undefined;
    if (code === 'CFR002') {
      throw new Error('人脸签到环境校验失败（CFR002），请更新学习通并刷新账号信息');
    }
    const enc = jsonResult?.['enc'] as string | undefined;
    const status = jsonResult?.['status'] as number | undefined;
    if (!enc || (enc as string).trim() === '' || status !== 1) {
      throw new Error('人脸结果校验未生成凭据（' + (code ? code : '未知错误') + '），请重新进入签到页后重试');
    }
    return { enc: enc as string, code: code };
  }

  /**
   * 按 objectId 下载云盘人脸照片到指定文件
   */
  static async DownloadFaceImage(objectId: string, filePath: string): Promise<void> {
    const url = `${ChaoXingApi.URL_FACE_SHARED_IMAGE}${objectId}/origin.jpg`;
    writeBufferToFile(filePath, await Http.getBuffer(url));
  }

  /**
   * 构造人脸结果 JSON（对齐上游 buildFaceResult 终局：clientId 必填、无条件签名，失败硬抛错）
   * TreeMap{currentFaceId, LiveDetectionStatus:1, collectStatus:1, cxtime, cxcid} key+value 拼接尾加 sc 后 MD5 小写 hex。
   */
  static buildFaceResult(clientId: string, objectId: string): string {
    const resolvedClientId = clientId ? clientId.trim() : '';
    if (!resolvedClientId) {
      throw new Error('未取得登录时的人脸签到凭据，请刷新账号信息后重试');
    }
    const deviceInfo = FaceApi.decryptClientId(resolvedClientId);
    if (!deviceInfo) {
      throw new Error('无法解析人脸签到环境凭据，请刷新账号信息后重试');
    }
    if (!deviceInfo.cid) {
      throw new Error('人脸签到环境凭据缺少 cid，请刷新账号信息后重试');
    }
    if (!deviceInfo.sc) {
      throw new Error('人脸签到环境凭据缺少 sc，请刷新账号信息后重试');
    }
    const cxtime = systemDateTime.getTime().toString();
    const keys: string[] = ['LiveDetectionStatus', 'collectStatus', 'currentFaceId', 'cxcid', 'cxtime'];
    const values: string[] = ['1', '1', objectId, deviceInfo.cid, cxtime];
    let raw = '';
    for (let i = 0; i < keys.length; i++) {
      raw += keys[i] + values[i];
    }
    raw += deviceInfo.sc;
    const faceResult: FaceResultParam = {
      currentFaceId: objectId,
      LiveDetectionStatus: 1,
      collectStatus: 1,
      cxtime: cxtime,
      cxcid: deviceInfo.cid,
      signToken: CryptoJS.MD5(raw).toString()
    };
    return JSON.stringify(faceResult);
  }

  /**
   * 解密 clientId（固定 RSA 公钥 modPow 还原 PKCS1 type-1 块得到 JSON {cid, sc}）
   */
  static decryptClientId(clientId: string): ClientIdInfo | null {
    try {
      const encrypted = new util.Base64Helper().decodeSync(clientId);
      const modulus = BigInt('0x' + FaceApi.CLIENT_ID_RSA_MODULUS_HEX);
      const exponent = BigInt(FaceApi.CLIENT_ID_RSA_EXPONENT);
      let output = '';
      for (let offset = 0; offset < encrypted.length; offset += FaceApi.CLIENT_ID_BLOCK_SIZE) {
        let cipher = 0n;
        const end = Math.min(offset + FaceApi.CLIENT_ID_BLOCK_SIZE, encrypted.length);
        for (let i = offset; i < end; i++) {
          cipher = (cipher << 8n) | BigInt(encrypted[i]);
        }
        let result = 1n;
        let base = cipher % modulus;
        let exp = exponent;
        while (exp > 0n) {
          if ((exp & 1n) === 1n) {
            result = (result * base) % modulus;
          }
          base = (base * base) % modulus;
          exp = exp >> 1n;
        }
        const block = new Uint8Array(FaceApi.CLIENT_ID_BLOCK_SIZE);
        let value = result;
        for (let i = FaceApi.CLIENT_ID_BLOCK_SIZE - 1; i >= 0; i--) {
          block[i] = Number(value & 0xffn);
          value = value >> 8n;
        }
        if (!(block.length > 2 && block[0] === 0 && block[1] === 1)) {
          return null;
        }
        let separator = -1;
        for (let i = 2; i < block.length; i++) {
          if (block[i] === 0) {
            separator = i;
            break;
          }
        }
        if (separator <= 2) {
          return null;
        }
        output += new util.TextDecoder('utf-8').decodeToString(block.subarray(separator + 1, block.length));
      }
      const info = JSON.parse(output) as ClientIdInfo;
      if (!info.cid || !info.sc) {
        return null;
      }
      return info;
    } catch {
      return null;
    }
  }
}

/**
 * 随机裁剪人脸图片（对齐上游 randomizeStylizeFaceImage 的随机裁剪，规避风控）
 * 独立导出，FacePicker 与 Debug 本地模拟测试共用同一实现
 */
export async function randomizeFaceImage(srcPath: string, dstPath: string): Promise<void> {
  const imageSource = image.createImageSource(srcPath);
  const pixelMap = await imageSource.createPixelMap();
  const imageInfo = await pixelMap.getImageInfo();
  const scale = 0.9 + Math.random() * 0.09;
  const cropWidth = Math.floor(imageInfo.size.width * scale);
  const cropHeight = Math.floor(imageInfo.size.height * scale);
  const cropX = Math.floor(Math.random() * (imageInfo.size.width - cropWidth));
  const cropY = Math.floor(Math.random() * (imageInfo.size.height - cropHeight));
  await pixelMap.crop({ x: cropX, y: cropY, size: { width: cropWidth, height: cropHeight } });
  const imagePacker = image.createImagePacker();
  const packedBuffer = await imagePacker.packToData(pixelMap, { format: 'image/jpeg', quality: 90 });
  const file = fs.openSync(dstPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  fs.writeSync(file.fd, packedBuffer);
  fs.closeSync(file);
  pixelMap.release();
  imagePacker.release();
  imageSource.release();
}

import fs from '@ohos.file.fs';
import { image } from '@kit.ImageKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'FaceStylize';
const DOMAIN = 0x0013;
const MAX_DECODE_DIMENSION = 3072;

/**
 * 人脸图片风格化（对齐上游 Bitmap.randomizeStylizeImage 终局流水线，参数范围忠实复刻）：
 * cropRotateWarp -> resampleTwice -> stylizePixels -> 终缩放 0.88+rand*0.24 -> JPEG(70+randInt18) -> JPEG(60+randInt26) 双重编码。
 * Harmony 无仿射 warp API：用 readPixelsToBuffer 读 RGBA 后 ArkTS 手写双线性采样（透视逆映射+旋转+形变一趟完成），
 * 随机参数范围与上游一致；输出经 ImagePacker 两次 pack/decode 重编码，解码失败返回原图。
 * 源图降级：Harmony 无持久人脸图库，调用方对当前 faceObjId 经 DownloadFaceImage 回下载 origin.jpg 后传入（与上游 resolveRestyleSourceImage 的差异）。
 */
export async function randomizeStylizeImage(srcPath: string, dstPath: string): Promise<void> {
  const imageSource = image.createImageSource(srcPath);
  let pixelMap: image.PixelMap | null = null;
  try {
    const srcInfo = await imageSource.getImageInfo();
    const srcW = srcInfo.size.width;
    const srcH = srcInfo.size.height;
    let decodeW = srcW;
    let decodeH = srcH;
    if (Math.max(srcW, srcH) > MAX_DECODE_DIMENSION) {
      const k = MAX_DECODE_DIMENSION / Math.max(srcW, srcH);
      decodeW = Math.max(1, Math.floor(srcW * k));
      decodeH = Math.max(1, Math.floor(srcH * k));
    }
    pixelMap = await imageSource.createPixelMap({
      desiredSize: { width: decodeW, height: decodeH },
      desiredPixelFormat: image.PixelMapFormat.RGBA_8888,
      editable: true
    });
    const info = await pixelMap.getImageInfo();
    const width = info.size.width;
    const height = info.size.height;
    const rgba = new ArrayBuffer(width * height * 4);
    await pixelMap.readPixelsToBuffer(rgba);
    const src = new Uint8Array(rgba);
    const styled = stylizeAll(src, width, height);
    const outMap = await image.createPixelMap(styled.pixels.buffer.slice(0) as ArrayBuffer, {
      alphaType: image.AlphaType.UNPREMUL,
      editable: true,
      pixelFormat: image.PixelMapFormat.RGBA_8888,
      size: { width: styled.width, height: styled.height }
    });
    try {
      const packed1 = await recaptureWithJpeg(outMap, 70 + randInt(18));
      let finalBuffer: ArrayBuffer = packed1;
      try {
        const decoded = image.createImageSource(packed1);
        const decodedMap = await decoded.createPixelMap({ desiredPixelFormat: image.PixelMapFormat.RGBA_8888 });
        finalBuffer = await recaptureWithJpeg(decodedMap, 60 + randInt(26));
        decodedMap.release();
        decoded.release();
      } catch (decodeError) {
        hilog.warn(DOMAIN, TAG, 'recapture decode failed, keep first jpeg: %{public}s', (decodeError as Error).message);
      }
      const file = fs.openSync(dstPath, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, finalBuffer);
      } finally {
        fs.closeSync(file);
      }
    } finally {
      outMap.release();
    }
  } finally {
    pixelMap?.release();
    imageSource.release();
  }
}

function randInt(bound: number): number {
  return Math.floor(Math.random() * bound);
}

function randIntRange(minInclusive: number, maxExclusive: number): number {
  return minInclusive + Math.floor(Math.random() * (maxExclusive - minInclusive));
}

interface StyledImage {
  pixels: Uint8Array;
  width: number;
  height: number;
}

/** 双线性采样：源坐标 clamp 到边缘，通道权重插值后截断（对齐上游 toInt 语义） */
function sampleBilinear(src: Uint8Array, srcW: number, srcH: number, x: number, y: number, out: number[]): void {
  const maxX = srcW - 1;
  const maxY = srcH - 1;
  const sx = Math.min(Math.max(x, 0), maxX);
  const sy = Math.min(Math.max(y, 0), maxY);
  const left = Math.floor(sx);
  const top = Math.floor(sy);
  const right = Math.min(left + 1, maxX);
  const bottom = Math.min(top + 1, maxY);
  const fx = sx - left;
  const fy = sy - top;
  const w00 = (1 - fx) * (1 - fy);
  const w10 = fx * (1 - fy);
  const w01 = (1 - fx) * fy;
  const w11 = fx * fy;
  const i00 = (top * srcW + left) * 4;
  const i10 = (top * srcW + right) * 4;
  const i01 = (bottom * srcW + left) * 4;
  const i11 = (bottom * srcW + right) * 4;
  for (let c = 0; c < 4; c++) {
    const v = src[i00 + c] * w00 + src[i10 + c] * w10 + src[i01 + c] * w01 + src[i11 + c] * w11;
    out[c] = Math.min(255, Math.max(0, Math.floor(v)));
  }
}

/** 透视逆映射：目标四角 -> 源四角求单应矩阵（PolyToPoly 逆向采样等价实现；上游用正向 Matrix，采样结果分布等价） */
function inverseHomography(dstPoints: number[], srcPoints: number[]): number[] {
  const a: number[][] = [];
  for (let i = 0; i < 4; i++) {
    const x = dstPoints[i * 2];
    const y = dstPoints[i * 2 + 1];
    const u = srcPoints[i * 2];
    const v = srcPoints[i * 2 + 1];
    a.push([x, y, 1, 0, 0, 0, -u * x, -u * y, u]);
    a.push([0, 0, 0, x, y, 1, -v * x, -v * y, v]);
  }
  for (let col = 0; col < 8; col++) {
    let pivot = col;
    for (let row = col + 1; row < 8; row++) {
      if (Math.abs(a[row][col]) > Math.abs(a[pivot][col])) {
        pivot = row;
      }
    }
    if (Math.abs(a[pivot][col]) < 1e-12) {
      return [1, 0, 0, 0, 1, 0, 0, 0, 1];
    }
    const tmp = a[col];
    a[col] = a[pivot];
    a[pivot] = tmp;
    const div = a[col][col];
    for (let j = col; j < 9; j++) {
      a[col][j] /= div;
    }
    for (let row = 0; row < 8; row++) {
      if (row !== col && Math.abs(a[row][col]) > 1e-12) {
        const factor = a[row][col];
        for (let j = col; j < 9; j++) {
          a[row][j] -= factor * a[col][j];
        }
      }
    }
  }
  return [a[0][8], a[1][8], a[2][8], a[3][8], a[4][8], a[5][8], a[6][8], a[7][8], 1];
}

function applyHomography(h: number[], x: number, y: number): number[] {
  const w = h[6] * x + h[7] * y + h[8];
  return [(h[0] * x + h[1] * y + h[2]) / w, (h[3] * x + h[4] * y + h[5]) / w];
}

/** cropRotateWarp 等价：裁剪(0.80+rand*0.15，永不取最末位) -> 四角抖动透视内缩 -> 绕中心旋转(rand*16-8) -> 四边独立裁 5%+rand*7% */
function cropRotateWarp(src: Uint8Array, width: number, height: number): StyledImage {
  const cropRatio = 0.80 + Math.random() * 0.15;
  const cropW = Math.max(1, Math.min(width, Math.floor(width * cropRatio)));
  const cropH = Math.max(1, Math.min(height, Math.floor(height * cropRatio)));
  const left = randInt(Math.max(width - cropW, 1));
  const top = randInt(Math.max(height - cropH, 1));
  const jitterX = cropW * 0.035;
  const jitterY = cropH * 0.035;
  const dstPoints = [
    Math.random() * jitterX, Math.random() * jitterY,
    cropW - Math.random() * jitterX, Math.random() * jitterY,
    Math.random() * jitterX, cropH - Math.random() * jitterY,
    cropW - Math.random() * jitterX, cropH - Math.random() * jitterY
  ];
  const srcPoints = [
    left, top,
    left + cropW, top,
    left, top + cropH,
    left + cropW, top + cropH
  ];
  const homography = inverseHomography(dstPoints, srcPoints);
  const angle = (Math.random() * 16 - 8) * Math.PI / 180;
  const cosA = Math.cos(angle);
  const sinA = Math.sin(angle);
  const centerX = cropW / 2;
  const centerY = cropH / 2;
  const warped = new Uint8Array(cropW * cropH * 4);
  const sampled: number[] = [0, 0, 0, 0];
  let cursor = 0;
  for (let row = 0; row < cropH; row++) {
    for (let col = 0; col < cropW; col++) {
      const dx = col - centerX;
      const dy = row - centerY;
      const rx = centerX + dx * cosA - dy * sinA;
      const ry = centerY + dx * sinA + dy * cosA;
      const mapped = applyHomography(homography, rx, ry);
      sampleBilinear(src, width, height, mapped[0], mapped[1], sampled);
      warped[cursor] = sampled[0];
      warped[cursor + 1] = sampled[1];
      warped[cursor + 2] = sampled[2];
      warped[cursor + 3] = sampled[3];
      cursor += 4;
    }
  }
  const insetLeft = Math.floor(cropW * (0.05 + Math.random() * 0.07));
  const insetRight = Math.floor(cropW * (0.05 + Math.random() * 0.07));
  const insetTop = Math.floor(cropH * (0.05 + Math.random() * 0.07));
  const insetBottom = Math.floor(cropH * (0.05 + Math.random() * 0.07));
  const safeW = Math.max(1, cropW - insetLeft - insetRight);
  const safeH = Math.max(1, cropH - insetTop - insetBottom);
  const safeLeft = Math.min(insetLeft, Math.max(0, cropW - safeW));
  const safeTop = Math.min(insetTop, Math.max(0, cropH - safeH));
  const safe = new Uint8Array(safeW * safeH * 4);
  for (let row = 0; row < safeH; row++) {
    const srcOffset = ((safeTop + row) * cropW + safeLeft) * 4;
    safe.set(warped.subarray(srcOffset, srcOffset + safeW * 4), row * safeW * 4);
  }
  return { pixels: safe, width: safeW, height: safeH };
}

/** resampleTwice 等价：先缩 0.48+rand*0.24 再回原 *(0.93+rand*0.14)，双线性采样 */
function resampleTwice(img: StyledImage): StyledImage {
  const intermediateScale = 0.48 + Math.random() * 0.24;
  const impliedW = Math.max(1, Math.floor(img.width * intermediateScale));
  const impliedH = Math.max(1, Math.floor(img.height * intermediateScale));
  const intermediate = resampleBilinear(img, impliedW, impliedH);
  const backScale = 0.93 + Math.random() * 0.14;
  const restoredW = Math.max(1, Math.floor(img.width * backScale));
  const restoredH = Math.max(1, Math.floor(img.height * backScale));
  return resampleBilinear(intermediate, restoredW, restoredH);
}

function resampleBilinear(img: StyledImage, targetW: number, targetH: number): StyledImage {
  const out = new Uint8Array(targetW * targetH * 4);
  const sampled: number[] = [0, 0, 0, 0];
  const scaleX = img.width / targetW;
  const scaleY = img.height / targetH;
  let cursor = 0;
  for (let row = 0; row < targetH; row++) {
    for (let col = 0; col < targetW; col++) {
      sampleBilinear(img.pixels, img.width, img.height, col * scaleX, row * scaleY, sampled);
      out[cursor] = sampled[0];
      out[cursor + 1] = sampled[1];
      out[cursor + 2] = sampled[2];
      out[cursor + 3] = sampled[3];
      cursor += 4;
    }
  }
  return { pixels: out, width: targetW, height: targetH };
}

function clampRound(value: number): number {
  return Math.min(255, Math.max(0, Math.round(value)));
}

/** stylizePixels 等价：通道 LUT + 块噪声(2px/5px) + 光照 + 正弦形变双线性采样，参数范围与上游一致 */
function stylizePixels(img: StyledImage): StyledImage {
  const width = img.width;
  const height = img.height;
  const src = img.pixels;
  const contrast = 0.90 + Math.random() * 0.24;
  const gamma = 0.90 + Math.random() * 0.24;
  const brightness = randIntRange(-14, 15) / 255;
  const luminanceGain = 0.94 + Math.random() * 0.12;
  const temperature = (Math.random() - 0.5) * 0.20;
  const tint = (Math.random() - 0.5) * 0.12;
  const saturation = 0.83 + Math.random() * 0.39;
  const buildLut = (gain: number): number[] => {
    const lut: number[] = new Array(256);
    for (let v = 0; v < 256; v++) {
      const normalized = Math.min(1, Math.max(0, (v / 255 - 0.5) * contrast + 0.5 + brightness));
      lut[v] = clampRound(Math.pow(normalized, gamma) * gain * 255);
    }
    return lut;
  };
  const redLut = buildLut((0.96 + Math.random() * 0.08) * luminanceGain * (1 + temperature));
  const greenLut = buildLut((0.96 + Math.random() * 0.08) * luminanceGain * (1 + tint));
  const blueLut = buildLut((0.96 + Math.random() * 0.08) * luminanceGain * (1 - temperature));
  const fineBlockSize = 2;
  const fineBlockWidth = Math.ceil(width / fineBlockSize);
  const fineBlockHeight = Math.ceil(height / fineBlockSize);
  const fineCount = fineBlockWidth * fineBlockHeight;
  const fineLum: number[] = new Array(fineCount);
  const fineRed: number[] = new Array(fineCount);
  const fineBlue: number[] = new Array(fineCount);
  for (let i = 0; i < fineCount; i++) {
    fineLum[i] = randIntRange(-16, 17);
    fineRed[i] = randIntRange(-7, 8);
    fineBlue[i] = randIntRange(-7, 8);
  }
  const coarseBlockSize = 5;
  const coarseBlockWidth = Math.ceil(width / coarseBlockSize);
  const coarseBlockHeight = Math.ceil(height / coarseBlockSize);
  const coarseCount = coarseBlockWidth * coarseBlockHeight;
  const coarseLum: number[] = new Array(coarseCount);
  const coarseRed: number[] = new Array(coarseCount);
  const coarseBlue: number[] = new Array(coarseCount);
  for (let i = 0; i < coarseCount; i++) {
    coarseLum[i] = randIntRange(-10, 11);
    coarseRed[i] = randIntRange(-5, 6);
    coarseBlue[i] = randIntRange(-5, 6);
  }
  const gradientX = (Math.random() - 0.5) * 0.76;
  const gradientY = (Math.random() - 0.5) * 0.76;
  const radialGain = -0.22 + Math.random() * 0.27;
  const redTintGain = 1 + (Math.random() - 0.5) * 0.12;
  const greenTintGain = 1 + (Math.random() - 0.5) * 0.12;
  const blueTintGain = 1 + (Math.random() - 0.5) * 0.12;
  const warpAmplitude = width * (0.005 + Math.random() * 0.006);
  const warpPeriod = Math.max(width * (0.25 + Math.random() * 0.25), 1);
  const warpPhaseX = Math.random() * 6.2831855;
  const warpPhaseY = Math.random() * 6.2831855;
  const centerX = (width - 1) / 2;
  const centerY = (height - 1) / 2;
  const maxDistSq = Math.max(centerX * centerX + centerY * centerY, 1);
  const out = new Uint8Array(width * height * 4);
  const sampled: number[] = [0, 0, 0, 0];
  const sampledAlpha: number[] = [0];
  for (let row = 0; row < height; row++) {
    const fineRowOffset = Math.floor(row / fineBlockSize) * fineBlockWidth;
    const coarseRowOffset = Math.floor(row / coarseBlockSize) * coarseBlockWidth;
    const rowDistance = row - centerY;
    const rowDistanceSq = rowDistance * rowDistance;
    const normalizedRow = centerY > 0 ? rowDistance / centerY : 0;
    const rowWarpX = warpAmplitude * Math.sin(6.2831855 * row / warpPeriod + warpPhaseX) +
      warpAmplitude * 0.6 * Math.sin(6.2831855 * row / (warpPeriod * 1.7) + warpPhaseY);
    const rowWarpY = warpAmplitude * 0.6 * Math.sin(6.2831855 * row / (warpPeriod * 0.9) + warpPhaseX);
    for (let col = 0; col < width; col++) {
      const fineIndex = fineRowOffset + Math.floor(col / fineBlockSize);
      const coarseIndex = coarseRowOffset + Math.floor(col / coarseBlockSize);
      const columnDistance = col - centerX;
      const distanceRatio = (rowDistanceSq + columnDistance * columnDistance) / maxDistSq;
      const warpX = rowWarpX + warpAmplitude * 0.6 * Math.sin(6.2831855 * col / (warpPeriod * 1.7) + warpPhaseY);
      const warpY = rowWarpY + warpAmplitude * Math.cos(6.2831855 * col / (warpPeriod * 1.3) + warpPhaseY);
      sampleBilinear(src, width, height, col + warpX, row + warpY, sampled);
      const alphaX = Math.min(width - 1, Math.max(0, col + Math.round(warpX)));
      const alphaY = Math.min(height - 1, Math.max(0, row + Math.round(warpY)));
      sampledAlpha[0] = src[(alphaY * width + alphaX) * 4 + 3];
      const normalizedColumn = centerX > 0 ? columnDistance / centerX : 0;
      const illumination = (1 + gradientX * normalizedColumn + gradientY * normalizedRow) *
        (1 + radialGain * distanceRatio);
      const lutRed = redLut[sampled[0]];
      const lutGreen = greenLut[sampled[1]];
      const lutBlue = blueLut[sampled[2]];
      const luminance = (lutRed + lutGreen + lutBlue) / 3;
      const satRed = luminance + (lutRed - luminance) * saturation;
      const satGreen = luminance + (lutGreen - luminance) * saturation;
      const satBlue = luminance + (lutBlue - luminance) * saturation;
      const noise = fineLum[fineIndex] + coarseLum[coarseIndex];
      const outOffset = (row * width + col) * 4;
      out[outOffset] = clampRound(satRed * illumination * redTintGain + noise + fineRed[fineIndex] + coarseRed[coarseIndex]);
      out[outOffset + 1] = clampRound(satGreen * illumination * greenTintGain + noise);
      out[outOffset + 2] = clampRound(satBlue * illumination * blueTintGain + noise + fineBlue[fineIndex] + coarseBlue[coarseIndex]);
      out[outOffset + 3] = sampledAlpha[0];
    }
  }
  return { pixels: out, width: width, height: height };
}

function stylizeAll(src: Uint8Array, width: number, height: number): StyledImage {
  const warped = cropRotateWarp(src, width, height);
  const resampled = resampleTwice(warped);
  const stylized = stylizePixels(resampled);
  const finalScale = 0.88 + Math.random() * 0.24;
  const targetW = Math.max(1, Math.floor(stylized.width * finalScale));
  const targetH = Math.max(1, Math.floor(stylized.height * finalScale));
  return resampleBilinear(stylized, targetW, targetH);
}

/** recaptureWithJpeg 等价：pack JPEG 后 decode 再 pack（解码失败由调用方保留上一段 buffer） */
async function recaptureWithJpeg(pixelMap: image.PixelMap, quality: number): Promise<ArrayBuffer> {
  const packer = image.createImagePacker();
  try {
    const clamped = Math.min(100, Math.max(1, quality));
    return await packer.packToData(pixelMap, { format: 'image/jpeg', quality: clamped });
  } finally {
    packer.release();
  }
}

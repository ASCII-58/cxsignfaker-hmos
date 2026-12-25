---
choro: v1
slug: entry-src
title: src
parents:
  - entry
sourceFiles:
  - entry/src/main/ets/utils/PublicAPI.ts
  - entry/src/main/ets/utils/urlTools.ts
  - entry/src/main/ets/utils/utils.ts
  - entry/src/main/resources/base/element/color.json
  - entry/src/main/resources/base/element/float.json
  - entry/src/main/resources/base/element/string.json
  - entry/src/main/resources/base/media/layered_image.json
  - entry/src/main/resources/base/profile/backup_config.json
  - entry/src/main/resources/base/profile/main_pages.json
  - entry/src/main/resources/base/profile/router_map.json
  - entry/src/main/resources/dark/element/color.json
  - entry/src/main/resources/rawfile/changelog.json
  - entry/src/main/resources/rawfile/map/leaflet.css
  - entry/src/main/resources/rawfile/map/leaflet.js
  - entry/src/main/resources/rawfile/map/map.html
gitBaseline: bcfc6d696e587d062a186e6d21a388e3e980918b
templateVersion: 1
language: zh
status: skeleton
generatedAt: 2026-12-22T12:41:39.635Z
---

# src

> 确定性骨架（T0，零模型）：由文件树与 import 图生成。CHORO:HUMAN 标记对（START/END 两个 HTML 注释）包住的内容在重生成时逐字节保留；标记对之外的手改不保留（想保住一段就把它挪进标记对里）。

## 文件清单（15 个）

| 文件 | 行数 |
| --- | ---: |
| entry/src/main/ets/utils/PublicAPI.ts | 133 |
| entry/src/main/ets/utils/urlTools.ts | 38 |
| entry/src/main/ets/utils/utils.ts | 343 |
| entry/src/main/resources/base/element/color.json | 164 |
| entry/src/main/resources/base/element/float.json | 8 |
| entry/src/main/resources/base/element/string.json | 60 |
| entry/src/main/resources/base/media/layered_image.json | 7 |
| entry/src/main/resources/base/profile/backup_config.json | 3 |
| entry/src/main/resources/base/profile/main_pages.json | 5 |
| entry/src/main/resources/base/profile/router_map.json | 44 |
| entry/src/main/resources/dark/element/color.json | 164 |
| entry/src/main/resources/rawfile/changelog.json | 147 |
| entry/src/main/resources/rawfile/map/leaflet.css | 661 |
| entry/src/main/resources/rawfile/map/leaflet.js | 6 |
| entry/src/main/resources/rawfile/map/map.html | 126 |

## 入口

- 无（没有 index/main 命名的文件，也不是包入口）

## 内部依赖

- 无内部依赖边（孤立模块）

## 外部依赖

- `@kit.ArkUI` ×1
- `@kit.BasicServicesKit` ×1
- `@ohos/crypto-js` ×1

## 生成说明

- 模块划分：目录初稿 + 兄弟组内聚合并（内部边 ≥3），超上限逐级下切；本组 15 个文件。

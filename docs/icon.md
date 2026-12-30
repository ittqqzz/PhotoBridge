# PhotoBridge 应用图标

使用内置 imagegen 生成一张共享图标。iOS 资源目录保存 1024 像素 PNG，Mac 构建时由 [mac-icon.swift](../scripts/mac-icon.swift) 直接读取相同 PNG，增加适配 macOS 的圆角、留白及投影，再通过 iconutil 生成十种尺寸的 ICNS。Mac 主窗口侧栏使用应用包的同一图标。

## 2026-12-30 系统图标验证

| macOS 原先返回的占位图 | 单独刷新 PhotoBridge 后 |
| --- | --- |
| <img src="prototypes/icon-before.png" width="112" alt="灰色网格"> | <img src="prototypes/icon-after.png" width="112" alt="蓝色照片与箭头"> |

上述图像均来自 `NSWorkspace.icon(forFile:)`。曾出现安装包内图稿正确、系统仍显示灰色占位图的情况。更新安装包顶层修改时间，再用 Launch Services 只注册该应用后恢复。无需重启程序坞、删除全局缓存或更新手机。

在项目根目录可分别复查系统图标和修复注册。

```bash
swift -module-cache-path .local/swift-cache scripts/check-mac-icon.swift
scripts/refresh-mac-icon.sh
```

[检查脚本](../scripts/check-mac-icon.swift) 对比已安装应用的 ICNS、系统文件图标和正在运行的同路径实例图标。测试 32、128、256 像素，允许系统插值带来的轻微像素差异。进程未运行时只检查文件图标。Mac 0.7 修复后 256 像素三份渲染文件的 SHA-256 一致，窗口侧栏也显示同一蓝色图案。0.7.1 升级脚本已加入此检查。

## 生成提示

Use case: logo-brand. Create a production 1024x1024 square, full-bleed iOS and macOS app icon artwork for PhotoBridge. Fill ALL corners with a saturated luminous deep ultramarine to azure blue gradient. Center a single bold dimensional pictogram, two slightly offset stacked white and aqua glossy photo prints, with an inset minimalist turquoise mountain silhouette and a warm yellow circular sun on the front print. A single chunky white arrow flowing right out of the front photo like a bridge conveys transfer. Premium polished Apple-style dimensional materials, soft ambient occlusion, crisp geometry, perfectly legible at 32 pixels, centered with 14% breathing room. No text, no letters, no mockup, no device, no added outer rounded tile, no white margins or transparency, square edge-to-edge background.

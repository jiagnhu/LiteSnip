# LiteSnip — macOS 极致轻量双进程截图工具（~4.5 MB 常驻）

采用**双进程架构**，把常驻内存压到极致，彻底杜绝截图后的内存缓存膨胀：

- **常驻守护进程 (`LiteSnip`)**：纯 C + Carbon 编写（零 AppKit、零 Swift 运行时、零图形框架），只监听全局快捷键，常驻内存稳定 **~4.5 MB**、缓存 **0 B**、CPU **0.0%**，截 1 万次也不会涨 1 KB。
- **用完即毁截图进程 (`LiteSnipCapture`)**：按下快捷键时毫秒级拉起，完成复制 / 保存 / OCR / 取消后**整个进程立即退出**，操作系统 100% 回收所有 ScreenCaptureKit / Metal / Vision 内存。

## 核心功能
- **Windows 键盘友好默认快捷键**：`Alt + A`（macOS `⌥A`，与 Windows 版微信一致）；可在截图工具栏右侧 `⚙` 按钮中随时切换 `Ctrl + Win + A` / `Alt + S` / `Shift + Win + A` / `F1`、开关开机自启或退出后台。
- **重复点击图标触发截图**：再次在访达/启动台打开 `LiteSnip.app` 会直接唤醒截图。
- **高清框选 & 微信同款标注**：矩形、箭头、画笔、马赛克打码、文字标注、6 色 + 细/中/粗、撤销 (`⌘Z`)、实时像素尺寸。
- **独立贴图置顶 & 原生离线 OCR**：贴图运行在独立的无 ScreenCaptureKit 进程中，关闭即释放；OCR 基于 Apple Vision 离线识别中英文。

## 编译与安装
```bash
chmod +x build.sh
./build.sh
```

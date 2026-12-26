# LiteSnip — macOS 极致轻量双进程截图工具（~5 MB 常驻）

专为 macOS (Apple Silicon) 打造的原生截图工具，采用**双进程架构**彻底杜绝截图后的内存缓存膨胀：

- **常驻守护进程 (`LiteSnip`)**：纯 C + Carbon 编写（仅 ~51 KB，零 AppKit、零 Swift 运行时、零图形框架），常驻内存稳定 **~4.5–5 MB**、残留缓存 **0 B**、CPU **0.0%**，截 1 万次也不会涨 1 KB。
- **用完即毁截图进程 (`LiteSnipCapture`)**：按下快捷键时毫秒级拉起，完成复制 / 保存 / OCR / 取消后**整个进程立即退出**，操作系统 100% 回收所有 `ScreenCaptureKit` / `Metal` / `Vision` 内存。

## 核心功能
- **Windows 键盘友好默认快捷键**：`Alt + A`（macOS `⌥A`，与 Windows 版微信一致）；在截图工具栏右侧 `⚙` 按钮中可随时切换 `Ctrl + Win + A` / `Alt + S` / `Shift + Win + A` / `F1`、开关开机自启或退出常驻后台。
- **高清框选 & 微信同款标注**：支持多屏 & Retina 无损、选区拖拽与 8 方向缩放、实时像素尺寸、矩形、箭头、画笔、马赛克打码、文字标注、6 色 + 细/中/粗、撤销 (`⌘Z`)。
- **独立贴图置顶**：贴图运行在独立的无 `ScreenCaptureKit` 子进程中，支持滚轮缩放、拖拽移动、透明度调节、右键复制/OCR/保存，关闭即释放全部内存。
- **原生离线 OCR**：调用 macOS 内置 `Vision` 框架离线识别中英文文字并复制到剪贴板，平时零常驻开销。
- **极速输出**：回车 / 双击选区 / `⌘C` 复制 PNG 到剪贴板，`⌘S` 保存文件，`ESC` 取消。

## 安装方式

### 方式一：直接下载预编译安装包（推荐，macOS 14+ Apple Silicon）
1. 前往 [Releases](https://github.com/jiagnhu/LiteSnip/releases/latest) 下载 `LiteSnip-v1.0.2-macos-arm64.zip` 并解压，将 `LiteSnip.app` 拖入 `/Applications`。
2. 因应用为本地自签名（未经过 Apple 付费公证），首次打开若提示“无法验证开发者”，在终端执行一次解除隔离属性即可：
   ```bash
   xattr -cr /Applications/LiteSnip.app
   open /Applications/LiteSnip.app
   ```
3. 首次按 `Alt + A` 截图时，按提示在「系统设置 → 隐私与安全性 → 录屏与系统录音」中勾选 **LiteSnip** 即可使用。

### 方式二：从源码一键编译安装
需要 macOS 14+ (Apple Silicon) 与 Xcode Command Line Tools：
```bash
git clone https://github.com/jiagnhu/LiteSnip.git
cd LiteSnip
chmod +x build.sh
./build.sh
```
脚本会自动编译、签名、安装到 `/Applications/LiteSnip.app` 并配置开机自启（可在截图工具栏 `⚙` 菜单中随时关闭）。

## License
[MIT](LICENSE)

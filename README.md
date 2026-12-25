# Orbiray

Orbiray 是一款面向 Apple 生态的原生跨平台影音播放器，支持 **macOS 14+、iOS / iPadOS 17+（含折叠屏自适应布局）与 tvOS 17+**。采用 **AVFoundation + 动态链接 LGPL libmpv** 混合播放内核与统一虚拟文件系统（VFS），无需架设额外服务端即可直连本地目录、NAS 与主流媒体服务器。

---

## 核心功能

### 1. 多协议媒体源直连
- **本地文件夹**：macOS / iOS 安全书签持久化绑定。
- **局域网共享与网盘**：原生支持 **SMB（SMB2/3，动态 `libsmb2`）**、**WebDAV（HTTP/HTTPS，支持 Range 随机读）** 与 **HTTP / HLS** 直连流，内置 Bonjour 局域网共享自动发现。
- **媒体服务器**：原生接入 **Emby / Jellyfin / Plex**，支持明确用户身份校验与播放进度 / 已看状态双向同步。
- **零明文存储**：所有共享密码、API Token 均保存在本机系统 Keychain，不写入配置文件或日志。

### 2. 混合播放内核与播控体验
- **双内核自动路由**：兼容格式优先使用系统原生 **AVFoundation**（支持原生杜比视界与低功耗硬解）；MKV / 高码率封装 / ASS 复杂特效字幕自动切换至动态 **libmpv**，播放失败自动回退与断线重连。
- **完整播控 HUD**：
  - macOS / iOS / tvOS 三端独立原生 HUD，支持倍速、音轨/字幕切换、音画/字幕延迟调节、字幕字号样式、缩略图预览拖动、画中画（PiP）与后台锁屏播控（NowPlaying）。
  - 记住每部影片/剧集独立的音轨、字幕（含显式关闭）与倍速偏好。
  - 支持同目录外挂字幕自动发现（SRT / ASS / SSA / VTT / SMI / SUB+IDX）与 **OpenSubtitles 在线字幕搜索下载**。

### 3. 智能媒体库与多版本聚合
- **自动与手动刮削**：支持 **TMDB**（多语言片名、简介、分集标题与独立海报缓存）与免 Key 公开库（Cinemeta）回退，支持按中文 / 英文 / 原产地切换并离线生效。
- **按季独立海报与多版本智能合并**：
  - 电视剧按季展示独立海报、年份与未看集数角标，支持跨季「接着看」与播完倒计时连播。
  - 同一影片的不同画质/压制版本（4K / 1080p / REMUX / 剪辑版 / 分盘 Part 1 & 2）自动折叠为单张海报，详情页提供版本切换器并自动在兼容清晰度版本间共享播放进度。
- **高性能冷启动与浏览**：单文件主屏幕快照（`gallery-snapshot.json`）、并发 BFS 目录扫描与持久化扫描指纹、后台 ImageIO 缩略图降采样缓存。
- **离线缓存与可选同步**：支持 iOS / macOS 对 SMB / WebDAV 视频断点续传离线下载；提供默认关闭、免账号的 **iCloud（NAS/本地源）** 与 **Emby / Jellyfin / Plex** 观看状态同步。
- **全形态屏幕适配**：支持普通 iPhone（竖屏/横屏）、折叠屏（外屏紧凑竖屏 ↔ 内屏展开宽屏分栏布局）、iPad、macOS 桌面窗口与 Apple TV。

---

## 项目架构

```text
Orbiray
├── apple/
│   ├── App/                        # 三端应用入口（OrbirayApp、AppState、PlayerWindowView）
│   ├── PlayerApp.xcodeproj         # macOS / iOS / tvOS Xcode 工程（Targets: Orbiray, OrbirayTV）
│   ├── Packages/
│   │   ├── CorePlayer/             # 统一播放协议、PlayerRouter、AVBackend、动态 MPVBackend、偏好与锁屏控制
│   │   ├── VFSKit/                 # 统一只读 VFS（Local / SMB / WebDAV / HTTP / Emby / Jellyfin / Plex）、回环代理、离线下载引擎
│   │   ├── PlatformHUD/            # 三端原生播控界面（MacHUD / IOSHUD / TVHUD）、字幕与连播浮层
│   │   ├── SharedUI/               # 主屏幕海报墙、搜索、文件浏览器、详情页、TMDB 缓存服务与同步协调器
│   │   └── NetworkClient/          # 可选后端 API / WebSocket 客户端与离线进度队列
│   └── Tests/                      # 集成验收测试套件
└── backend/                        # 可选 Rust 本地/独立媒体索引服务与构建脚本
```

### 核心模块职责
| 模块 | 职责说明 |
| --- | --- |
| `CorePlayer` | 抽象 `PlayerProtocol`，通过 `PlayerRouter` 协调 `AVFoundation` 与动态 `libmpv`（`dlopen` 加载）切换、故障回退与每片轨道偏好恢复 |
| `VFSKit` | 屏蔽不同存储协议差异，提供目录列举、Range/随机读句柄、本地 HTTP 回环代理（供 SMB 喂流给 AVPlayer/MPV）与断点续传离线下载 |
| `SharedUI` | 跨 macOS / iOS / tvOS 共用的媒体库 UI、文件网格与详情页、TMDB/Cinemeta 本地二级缓存、自适应布局度量（`AdaptiveLayoutMetrics`） |
| `PlatformHUD` | 针对鼠标键盘、触控手势（左亮右音、滑动 Seek、长按 2x）与 Apple TV 遥控器分别定制的播控层 |
| `App` | 管理应用生命周期、后台并发扫描调度、凭据安全存取、多端窗口与导航编排 |

---

## 快速开始与使用教程

### 方式一：直接下载预编译版本（macOS）
1. 前往 [Releases](https://github.com/shaoyuanhangyes/Orbiray/releases) 下载最新 `Orbiray-*-macos-arm64.dmg`（或 `.zip`）。
2. 将 `Orbiray.app` 拖入「应用程序」文件夹。
3. 首次打开若提示未公证开发者，可在「系统设置 → 隐私与安全性」中点击「仍要打开」（或在终端执行 `xattr -dr com.apple.quarantine /Applications/Orbiray.app`）。

### 方式二：本地从源码构建

**环境要求**
- macOS 14+ 与完整 Xcode（建议 Xcode 16 / 26+）
- Swift 5.10 / 6 工具链

**运行单元测试**
```bash
swift test --package-path apple/Packages/SharedUI
swift test --package-path apple/Packages/CorePlayer
swift test --package-path apple/Packages/PlatformHUD
swift test --package-path apple/Packages/VFSKit
swift test --package-path apple
```

**构建与运行应用**
1. 用 Xcode 打开 `apple/PlayerApp.xcodeproj`。
2. 选择 Scheme：
   - **macOS / iOS / iPadOS**：选择 `Orbiray`
   - **tvOS**：选择 `OrbirayTV`
3. 在 Signing & Capabilities 中选择自己的开发团队后直接编译运行。
4. 若需启用 `libmpv` 与 `libsmb2` 动态能力，可将对应平台动态 `LibmpvDynamic.xcframework` / `Libsmb2.xcframework` 放置于 `apple/.build/Frameworks/`（未放置时自动回退使用系统原生 AVFoundation 播放兼容格式）。

---

### 日常使用指南

1. **添加影片来源**
   - 打开底部/侧边栏 **「文件」** → 点击 **「+ 新增文件来源」**。
   - 可直接选择局域网自动发现的 SMB 设备，或手动添加 **本地文件夹 / SMB / WebDAV / HTTP / Emby / Jellyfin / Plex**。
   - 添加完成后，Orbiray 会在后台并发扫描并自动填充 **「主屏幕」** 海报墙。

2. **配置中文 / 多语言元数据与海报（推荐）**
   - 进入 **「设置 → TMDB 与元数据缓存」**，填入你自己的 TMDB API Key（或 Read Access Token）并保存。
   - 进入 **「设置 → 语言」**，将 **元数据** 与 **封面** 均设为 `Chinese (China mainland)`（或英文 / 原产地），后台会自动按片目 ID 补齐对应语言的标题、简介、分集名与海报并离线持久化。
   - 如某部影片自动识别有误，在卡片右键/长按或详情页右上角菜单选择 **「修改元数据 / 重新匹配…」**，支持按片名、`tmdb:<ID>` 或 `imdb:<ttID>` 精准指定（文件夹匹配会自动统一该目录下所有剧集）。

3. **在线字幕与离线下载**
   - 在 **「设置 → 在线字幕」** 填入 OpenSubtitles API Key 后，播放时可在字幕菜单中直接按剧集/季集号搜索并下载外挂字幕。
   - 在 iOS / macOS 打开 NAS / WebDAV 影片详情页，点击下载图标即可加入断点续传离线队列，断网亦可直接播放。

4. **多设备同步（可选）**
   - 进入 **「设置 → 同步（可选）」** 按需开启：
     - **iCloud 同步**：同步本地/NAS 源的观看进度、已看、待看与收藏（需构建时配置 iCloud KVS 签名权限）。
     - **媒体服务器同步**：与 Emby / Jellyfin / Plex 按明确登录用户双向同步进度与已看状态。

---

## 第三方组件与合规说明

- `libmpv` 与 `libsmb2` 均遵循 **LGPL-2.1**，采用动态框架（`.framework` / `dlopen`）边界接入，不进行静态链接，确保用户可依法替换兼容版本动态库。
- 本仓库不包含任何硬编码 API 密钥或用户凭据。

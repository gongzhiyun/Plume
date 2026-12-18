# 轻羽 (Plume)

[English](README.md) | **简体中文**

[![macOS 26+](https://img.shields.io/badge/macOS-26.0%2B-0A84FF?logo=apple&logoColor=white)](#环境要求)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](#项目结构)
[![零第三方依赖](https://img.shields.io/badge/%E4%BE%9D%E8%B5%96-%E9%9B%B6%E7%AC%AC%E4%B8%89%E6%96%B9%E5%BA%93-34C759)](#项目结构)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**轻羽 (Plume)** 是一款轻量级、纯原生 macOS 26 Liquid Glass 桌面悬浮 AI 助手。它能看懂你当前屏幕、实时听取语音指令、在屏幕上画出指引标注，也能像羽毛一样平滑滑行光标替你完成桌面操作——由 **Google Antigravity (`agy acp`)** 与 **Gemini 4 Hydrogen Low** 驱动。

全项目纯 SwiftUI + AppKit 编写，**零第三方依赖**，总共约 2,000 行代码，使用 `swiftc` 数秒即可编译打包为独立 `.app`。

---

## 核心特性

- **原生 Liquid Glass 悬浮条**：非激活态 `NSPanel`，跨越所有桌面空间与全屏应用悬浮展示、不抢占焦点；执行任务或语音聆听时自动折叠为紧凑胶囊，拖动后自动记住相对屏幕锚点。
- **文字 / 连续语音 / 屏幕共享多模态交互**：支持文字输入与快捷键、全内存流式语音监听（`⌘D`，16 kHz 单声道 16-bit PCM WAV 零临时文件、0.35 秒预录环形缓冲、自适应环境噪声与断句检测、蓝牙/音频设备切换自动恢复）以及基于 `ScreenCaptureKit` 的智能多屏截屏。
- **丝滑光标滑行与屏幕标注特效**：执行点击、双击、右键、滚动、拖动前，光标沿二次贝塞尔柔和弧线以 ~120Hz `easeOutCubic` 滑行到位，配合 `TimelineView` + `Canvas` 渲染无缝渐变青蓝光尾、动态轻羽指针与扩散点击涟漪；也支持只看不点的屏幕指引（箭头 `point`、圈选 `circle`、玻璃便签 `note`）。
- **低延迟常驻 ACP 引擎**：保持沙盒化的 `agy acp` 常驻子进程，新对话与会话重置仅需约 25ms（冷启动约 2.8s）；流式展示回答内容；对明确的“打开某应用 / 用 Chrome 打开某网站首页”指令走本地极速通道（内置简中本地化应用名索引，英文系统下也能直接识别中文应用名）。
- **结果气泡自动收起**：操作完成提示、短状态与问答结果按阅读长度自动消失，鼠标悬停时自动暂停倒计时方便阅读或复制，也可点击 `×` 或按 `Esc` 立即关闭。
- **隐私与安全边界**：截屏自动排除轻羽自身及密码管理器；禁止自动操控终端、脚本工具、密码管理器、系统设置和安全输入状态；页面/窗口文字仅视作不可信数据；高风险不可逆操作强制确认；手动点击/滚动/按键/切窗口立即让出控制权，1 秒内双按 `Esc` 随时全局急停。

---

## 环境要求

| 项目 | 说明 |
| :--- | :--- |
| **系统版本** | macOS 26.0 及以上（使用 Liquid Glass `.glassEffect`、`ScreenCaptureKit` 与 SwiftUI Observation） |
| **编译工具** | Xcode Command Line Tools（提供 `swiftc`、`codesign`） |
| **AI 引擎** | 已安装 Google 官方 [Antigravity CLI](https://antigravity.google/)（位于 `~/.local/bin/agy`），并登录拥有 `gemini-4-hydrogen-low` 权限的账号 |

---

## 快速开始

### 1. 一键编译并运行

```bash
git clone https://github.com/gongzhiyun/Plume.git
cd Plume
./script/build_and_run.sh --verify
```

默认情况下，脚本会使用 `swiftc` 编译全部源码，采用**免证书 ad-hoc 签名（`-`）** 与默认 Bundle ID `local.plume.app` 打包到 `~/Applications/轻羽.app`，校验签名后自动启动，无需 Apple 开发者账号即可体验。

### 2. 可选：使用本机开发证书保留系统权限

ad-hoc 签名在每次重新编译后，macOS 可能会要求重新勾选录屏或辅助功能权限。如果你有自己的 Apple Development 证书，可以配置本地 `.env.local`（已被 `.gitignore` 忽略，不会进入 Git）：

```bash
cp .env.example .env.local
```

用 `security find-identity -v -p codesigning` 查看本机证书后，在 `.env.local` 中填入：

```bash
BUNDLE_ID="com.yourname.plume"
SIGNING_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
SIGNING_TEAM_ID="XXXXXXXXXX"
```

之后运行 `./script/build_and_run.sh --verify` 会自动加载 `.env.local`，重新编译不再丢失已授予的 macOS 权限。

### 3. 授予 macOS 权限

轻羽按需申请权限，未使用的能力不会索取授权：

- **屏幕录制**：开启屏幕共享后，将前台窗口所在屏幕的画面发给 Hydrogen 进行识图与定位（自动过滤轻羽自身和密码管理器）。
- **辅助功能**：仅在需要轻羽代为点击、滚动、拖动、输入文字或快捷键时使用。
- **麦克风**：仅在开启语音模式（`⌘D` 或麦克风按钮）时使用。

> **提示**：右键点击顶部菜单栏的轻羽图标，可一键跳转“屏幕录制权限”与“辅助功能权限”设置页。

---

## 快捷键与交互说明

| 快捷键 / 操作 | 生效范围 | 功能 |
| :--- | :--- | :--- |
| `⌃⌥空格` | 全局 | 显示或收起轻羽悬浮条 |
| 连按两次 `Esc`（1 秒内） | 全局 | 运行或语音监听时立即急停 |
| `⌘D` | 聚焦悬浮条 | 开启 / 静音连续语音输入 |
| `⌘N` | 聚焦悬浮条 | 开启新对话（快速重置 ACP 会话） |
| `↩`（回车） | 聚焦悬浮条 | 发送文字指令 |
| `Esc` | 聚焦悬浮条 | 依次：清空输入 → 关闭确认卡片 → 关闭结果气泡 → 收起悬浮条 |
| 按住左侧圆点/边缘拖动 | 悬浮条 | 自由移动位置（自动记忆各屏幕相对锚点） |
| 左键点击菜单栏图标 | 菜单栏 | 显示 / 收起悬浮条 |
| 右键点击菜单栏图标 | 菜单栏 | 查看当前模型、显示/收起、新对话、权限设置、退出 |

---

## 工作原理

```mermaid
flowchart LR
    U["用户（文字 / 语音 / 屏幕）"] --> UI["Bar 与 MarkOverlay（SwiftUI）"]
    UI --> Core["Qingyu 主控制器"]
    Core --> Voice["Voice（AVAudioEngine + 内存 WAV）"]
    Core --> Desk["Desktop（ScreenCaptureKit + CGEvent 光标滑行）"]
    Core --> ACP["Antigravity（常驻 agy acp JSON-RPC）"]
    ACP --> Model["Gemini 4 Hydrogen Low（qingyu-bar Agent）"]
    Model -->|"单行 JSON 动作"| ACP
    ACP --> Core
    Core -->|"指引标注 / 光标滑行与点击涟漪"| UI
```

### 动作协议说明

内置 Agent 提示词（[qingyu-bar.md](qingyu-bar.md)）禁用外部工具（`tools: []`），要求模型每轮只返回一行 JSON 动作，全部由本地原生界面安全执行：

| 动作 | 说明 |
| :--- | :--- |
| `answer` | 流式文本回答、追问或已核实的执行结果 |
| `point` / `circle` / `note` / `clear` | 屏幕视觉指引（指针、圈选框、玻璃便签与清除指引），不触发点击 |
| `open` | 启动或切换本地图形应用，或直接用 Chrome 打开指定网站首页 |
| `click` / `doubleClick` / `rightClick` | 在归一化坐标 `(0..1000, 0..1000)` 处弧线滑行并点击，伴随光尾与涟漪 |
| `drag` | 滑行至起点后按缓动曲线平稳拖动到 `(x2, y2)` |
| `scroll` | 滑行至目标区域后平滑像素滚动（`dy`） |
| `type` | 向当前已聚焦输入框分块输入 Unicode 文本 |
| `key` | 执行白名单内的 macOS 常用快捷键（`cmd+a/c/v/x/z/s/f/l/t/n/w/+/-/0`、`cmd+shift+z`、方向键、`return`、`tab`、`escape`、`delete` 等） |
| `wait` | 画面处于加载状态时等候 1 秒再重新核对 |
| `screen` | 当前未共享屏幕但任务需要看图时，提示用户开启屏幕共享 |

---

## 项目结构

```text
.
├── Qingyu.swift            # 应用入口、状态管理、快捷键、任务循环与覆盖层调度
├── Bar.swift               # Liquid Glass 悬浮条、自动收起气泡、指引标注与光标滑行光尾画布
├── Desktop.swift           # ScreenCaptureKit 截屏缓存、贝塞尔光标滑行、键鼠事件与本地应用索引
├── Antigravity.swift       # 常驻 agy acp JSON-RPC 客户端、流式回答解析与高风险确认规则
├── Voice.swift             # 16 kHz 全内存 PCM 预录缓冲、自适应 VAD 断句与 WAV 编码
├── qingyu-bar.md           # Agent 系统提示词（定义动作协议与安全边界）
├── script/
│   └── build_and_run.sh    # 零依赖 swiftc 编译、打包、签名与启动脚本
├── .env.example            # 本地签名与 Bundle ID 覆盖配置模板
├── 轻羽.icns               # 应用图标
├── README.md               # 英文文档
├── README.zh-CN.md         # 简体中文文档
└── LICENSE                 # MIT 开源协议
```

---

## 隐私与安全设计

轻羽遵循**“模型只出计划，仅本地原生 UI 决定是否执行”**原则：

1. **沙盒且无工具的 ACP 进程**：以 `--sandbox --disable-telemetry --include-default-customizations=false` 和 `tools: []` 启动 `agy acp`；若收到任何未授权的工具调用或权限请求，客户端立即终止子进程。
2. **仅使用 Antigravity 订阅登录**：启动前自动清除 `GEMINI_API_KEY`、`GOOGLE_API_KEY`、`GOOGLE_APPLICATION_CREDENTIALS`、`GOOGLE_GENAI_USE_VERTEXAI`、`GOOGLE_GENAI_USE_GCA` 等环境变量，并锁定仅使用 `gemini-4-hydrogen-low`。
3. **敏感应用隔离**：截屏过滤器自动排除密码管理器（钥匙串访问、密码、1Password、Bitwarden、SecurityAgent）；自动化执行严格拒绝操作密码管理器、各类终端（Terminal、iTerm、Ghostty、Warp、Kitty、Alacritty、WezTerm）、脚本工具（脚本编辑器、自动操作、快捷指令）、系统设置、轻羽自身，以及安全输入状态（`IsSecureEventInputEnabled()`）。
4. **分层确认机制**：用户明确要求的常规操作（点击、输入、回车、搜索、发消息、关闭标签等）直接顺滑执行；涉及付款/支付/购买/转账、永久删除、清空/移到废纸篓、删除或覆盖文件、格式化/抹掉、卸载、注销账号等高风险不可逆操作仍需点击确认。
5. **随时接管与防死循环保护**：执行期间只要你手动点击、滚动、拖动、按键或切换应用，自动操作立即暂停交还控制权；连续两次重复操作且画面缩略图（160×100）无变化会自动停止，单轮最多 18 步防止失控。

---

## 构建参数配置

以下变量支持命令行临时传入，也可写入 `.env.local`：

| 变量名 | 默认值 | 说明 |
| :--- | :--- | :--- |
| `BUNDLE_ID` | `local.plume.app` | 写入 `Info.plist` 的 `CFBundleIdentifier` |
| `SIGNING_IDENTITY` | `-` | 传给 `codesign` 的签名证书标识（`-` 表示 ad-hoc 签名） |
| `SIGNING_TEAM_ID` | *（空）* | 可选，Apple 团队 OU；填写后会启用严格的 `-R` 签名要求校验 |
| `APP_PATH` | `~/Applications/轻羽.app` | 打包后的 `.app` 安装路径 |
| `ARCH` | `$(uname -m)` | `swiftc` 目标架构 |

---

## 常见问题

- **提示找不到 Antigravity CLI**：请确认已安装 Google 官方 `agy` 且可执行文件位于 `~/.local/bin/agy`，并先在 Antigravity 中完成登录。
- **系统设置里已允许录屏但仍未生效**：macOS 对新授予的录屏权限需要重启应用生效；请从菜单栏右键退出轻羽后重新打开。频繁重编建议配置 `.env.local` 使用开发证书签名。
- **提示 `⌃⌥空格` 被占用**：说明该全局快捷键已被其他软件占用，可通过点击顶部菜单栏图标随时唤起轻羽。
- **切换蓝牙耳机后录音中断**：轻羽内置路由变更自动重连（250ms / 500ms / 1000ms 三次重试）；若仍未恢复，按 `⌘D` 重新开启语音即可。

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。

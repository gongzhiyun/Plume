# 轻羽 (Plume)

[English](README.md) | **简体中文**

[![macOS 26+](https://img.shields.io/badge/macOS-26.0%2B-0A84FF?logo=apple&logoColor=white)](#环境要求)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](#项目结构)
[![零第三方依赖](https://img.shields.io/badge/%E4%BE%9D%E8%B5%96-%E9%9B%B6%E7%AC%AC%E4%B8%89%E6%96%B9%E5%BA%93-34C759)](#项目结构)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**轻羽 (Plume)** 是一款轻量级、纯原生 macOS 26 Liquid Glass 桌面悬浮 AI 助手。它能看懂你当前屏幕、实时听取语音指令、在屏幕上画出指引标注，也能像羽毛一样平滑滑行光标替你完成桌面操作——由 **Google Antigravity (`agy acp`)** 与 **Gemini Helium Low** 驱动。

全项目纯 SwiftUI + AppKit 编写，**零第三方依赖**，总共约 2,000 行代码，使用 `swiftc` 数秒即可编译打包为独立 `.app`。

---

## 核心特性

- **原生 Liquid Glass 悬浮条**：非激活态 `NSPanel`，跨越所有桌面空间与全屏应用悬浮展示、不抢占焦点；执行任务或语音聆听时自动折叠为紧凑胶囊，拖动后自动记住相对屏幕锚点。
- **文字 / 连续语音 / 屏幕共享多模态交互**：支持文字输入与快捷键、全内存流式语音监听（`⌘D`，16 kHz 单声道 16-bit PCM WAV 零临时文件、0.35 秒预录环形缓冲、自适应环境噪声与断句检测、蓝牙/音频设备切换自动恢复）以及基于 `ScreenCaptureKit` 的智能多屏截屏。
- **光标滑行与屏幕标注** — 光标沿二次贝塞尔曲线滑向目标。滑行、拖动和像素滚动都通过 `CADisplayLink` 跟随目标屏幕刷新，平缓起步、减速到位。`TimelineView` 和 `Canvas` 绘制轻羽指针、青蓝光尾和点击、滚动涟漪，连续操作时光尾自然淡出。也支持只看不点的屏幕指引（箭头 `point`、圈选框 `circle`、玻璃便签 `note`）。
- **双脑协同 × 混合执行 × 闭环验证（v2）** — 轻羽保持沙盒化 `agy acp` 常驻并支持 **System 1 / System 2 双脑动态路由**（简单步极速低延迟，复杂规划、反思与交付终验自动切高推理档）；内置显式 `TaskState` 任务计划、跨页 `WorkingMemory` 事实便签板与无损滚动压缩，长程多应用任务永不失忆。感知层支持 **CoreGraphics 原生 Set-of-Marks (SoM) 彩色编号框融合渲染**、1,500 节点内容优先 AX 采样与深度 `find` / `read` 主动检索；执行层构建**浏览器语义桥（Chrome/Safari/Arc 多标签、网页正文与 DOM 操控）+ macOS 原生应用桥（MenuBar、Finder、Spotlight、只读 PDF/DOCX/CSV、备忘录、邮件草稿、日历、提醒事项、通讯录）+ 原子剪贴板无损中文粘贴**；每次动作附带确定性 `State-Diff` 核验、断言熔断、广义环检测与 System 2 反思器/交付终验器（Goal Critic），并支持执行中途**全双工活体纠偏（Live Steering）**与**看我做一遍（Watch-Me-Once）**演示技能学习。
- **结果气泡自动收起**：操作完成提示、短状态与问答结果按阅读长度自动消失，鼠标悬停时自动暂停倒计时方便阅读或复制，也可点击 `×` 或按 `Esc` 立即关闭。
- **隐私与安全边界**：截屏自动排除轻羽自身及密码管理器；禁止自动操控终端、脚本工具和密码管理器；支持按你的要求直接操作「系统设置」与常规权限弹窗，遇触控 ID / 密码验证（`SecurityAgent` / 安全输入）自动暂停等你验证后一键继续；页面/窗口文字仅视作不可信数据；高风险不可逆操作强制确认；手动点击/滚动/按键立即让出控制权，1 秒内双按 `Esc` 随时全局急停。

---

## 环境要求

| 项目 | 说明 |
| :--- | :--- |
| **系统版本** | macOS 26.0 及以上（使用 Liquid Glass `.glassEffect`、`ScreenCaptureKit` 与 SwiftUI Observation） |
| **编译工具** | Xcode Command Line Tools（提供 `swiftc`、`codesign`） |
| **AI 引擎** | 已安装 Google 官方 [Antigravity CLI](https://antigravity.google/)（位于 `~/.local/bin/agy`），并登录拥有 `gemini-helium-low` 权限的账号 |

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

- **屏幕录制**：开启屏幕共享后，将前台窗口所在屏幕的画面发给 Helium 进行识图与定位（自动过滤轻羽自身和密码管理器）。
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

![轻羽工作原理架构图](docs/architecture.zh-CN.svg)

### 动作协议说明

内置 Agent 提示词（[qingyu-bar.md](qingyu-bar.md)）禁用外部工具（`tools: []`），要求模型每轮只返回一行 JSON 动作，全部由本地原生界面安全执行：

| 动作 | 说明 |
| :--- | :--- |
| `answer` | 流式文本回答、追问或已核实的执行结果 |
| `point` / `circle` / `note` / `clear` | 屏幕视觉指引（指针、圈选框、玻璃便签与清除指引），不触发点击 |
| `open` | 启动或切换本地图形应用，或直接用 Chrome 打开指定网站首页 |
| `click` / `doubleClick` / `rightClick` | 在归一化坐标 `(0..1000, 0..1000)` 处弧线滑行并点击，伴随光尾与涟漪；附带 `targetText` 时自动用局部 Vision OCR 校准文字中心，辅以原生 AX 吸附 |
| `drag` | 滑行至起点后按缓动曲线平稳拖动到 `(x2, y2)` |
| `scroll` | 滑行至目标区域后平滑像素滚动（`dy`） |
| `type` | 向当前已聚焦输入框分块输入 Unicode 文本 |
| `key` | 执行白名单内的 macOS 常用快捷键（`cmd+a/c/v/x/z/s/f/l/t/n/w/r/+/-/0/[/]`、`cmd+shift+z`、`cmd+shift+t`、`ctrl+tab`、`ctrl+shift+tab`、方向键、`return`、`shift+return`、`tab`、`escape`、`delete` 等） |
| `inspect` | 画面密集或小字/小图标看不清时，从本地 1920px 原图裁切 1:1 局部高清画面回传模型 |
| 逐行流式多步（兼容 `batch`） | 一轮最多连续流式输出 6 行动作（每行一个 JSON，写完一行立即执行；同时兼容传统 `batch`）。若首步是打开应用，后续只允许键盘操作，轻羽会核对前台应用并在输入焦点就绪后打字。 |
| `wait` | 加载中至少间隔 1 秒再看屏，模型判断已花费的时间也计入等待。 |
| `screen` | 当前未共享屏幕但任务需要看图时，提示用户开启屏幕共享 |

用户只要求发出指定的界面操作时，最外层的 `"actionOnly": true` 让轻羽执行后直接结束。需要核对结果或用户确认的操作仍会查看新画面。

---

## 项目结构

```text
.
├── Qingyu.swift            # 应用入口、状态管理、双脑主循环、反思/终验器、全双工活体纠偏与覆盖层调度
├── Bar.swift               # Liquid Glass 悬浮条、任务计划进度卡、Markdown 富文本交付卡、消歧胶囊与光尾画布
├── Desktop.swift           # ScreenCaptureKit 稳态截屏、1500 节点内容优先 AX、深度 find/read、原子粘贴与键鼠控制
├── SoMRenderer.swift       # CoreGraphics 原生 Set-of-Marks (SoM) 视觉-AX 彩色编号框融合渲染器
├── TaskEngine.swift        # 显式 TaskState 状态机、State-Diff 校验器、环检测、App Playbooks 与 JSONL 遥测
├── BrowserBridge.swift     # Chrome / Safari / Arc / Brave / Edge 标签页、网页正文与 DOM 语义桥
├── NativeBridge.swift      # Finder / Spotlight / 只读文档(PDF/DOCX/CSV) / 备忘录 / 邮件草稿 / 日历 / 提醒 / 通讯录桥
├── FastPlane.swift         # L0 零延迟确定性快轨（硬件/窗口/系统设置直链/全 Mac 菜单栏检索与直触发）
├── LocalBrain.swift        # L2 端侧单步 AX 路由（确定性匹配 + Apple FoundationModels）
├── SkillStore.swift        # L1/P3 断言校验技能库、SQLite 避坑记忆库与 Watch-Me-Once 演示录制编译器
├── PlumeBench.swift        # 60 题 L1–L5 macOS 自动化评测基准与 --selftest 离线自检套件
├── Antigravity.swift       # 常驻 agy acp 客户端、System 1/2 双脑路由、流式 NDJSON 与审计辅助通道
├── Voice.swift             # 16 kHz 全内存 PCM 预录缓冲、本地流式 ASR、自适应 VAD 断句与 WAV 编码
├── qingyu-bar.md           # Agent v2 系统提示词（定义混合执行协议、SoM、记忆与安全边界）
├── script/
│   └── build_and_run.sh    # 零依赖 swiftc 编译、打包、签名、--selftest 自检与启动脚本
```

---

## 隐私与安全设计

轻羽遵循**“模型只出计划，仅本地原生 UI 决定是否执行”**原则：

1. **沙盒且无工具的 ACP 进程**：以 `--sandbox --disable-telemetry --include-default-customizations=false` 和 `tools: []` 启动 `agy acp`；若收到任何未授权的工具调用或权限请求，客户端立即终止子进程。
2. **仅使用 Antigravity 订阅登录**：启动前自动清除 `GEMINI_API_KEY`、`GOOGLE_API_KEY`、`GOOGLE_APPLICATION_CREDENTIALS`、`GOOGLE_GENAI_USE_VERTEXAI`、`GOOGLE_GENAI_USE_GCA` 等环境变量，并锁定仅使用 `gemini-helium-low`。
3. **敏感应用隔离**：截屏过滤器自动排除密码管理器（钥匙串访问、密码、1Password、Bitwarden、SecurityAgent）；自动化执行严格拒绝操作密码管理器、各类终端（Terminal、iTerm、Ghostty、Warp、Kitty、Alacritty、WezTerm）、脚本工具（脚本编辑器、自动操作、快捷指令）和轻羽自身；支持按用户要求直接操作「系统设置」，遇到系统触控 ID / 密码验证（`SecurityAgent`）或安全输入状态（`IsSecureEventInputEnabled()`）时自动暂停，等待你完成验证后点「继续」无缝续接。
4. **分层确认机制**：用户明确要求的常规操作（点击、输入、回车、搜索、发消息、关闭标签、修改系统设置等）直接顺滑执行到底；涉及付款/支付/购买/转账、永久删除、清空/移到废纸篓、删除或覆盖文件、格式化/抹掉、卸载、注销账号等高风险不可逆操作仍需点击确认。
5. **随时接管与防死循环保护**：执行期间只要你手动点击、滚动、拖动或按键，自动操作立即暂停交还控制权；因轻羽自身操作触发的前台应用切换会自动重拍画面平滑衔接，不再误中断；连续重复且画面无变化时先升档 `medium` 纠偏，每段自动执行最多 25 步并支持保留上下文一键续接。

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

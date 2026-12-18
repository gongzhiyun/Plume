# Plume (轻羽)

**English** | [简体中文](README.zh-CN.md)

[![macOS 26+](https://img.shields.io/badge/macOS-26.0%2B-0A84FF?logo=apple&logoColor=white)](#requirements)
[![Swift 5](https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white)](#architecture)
[![Zero Dependencies](https://img.shields.io/badge/Dependencies-Zero-34C759)](#architecture)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

**Plume** is a lightweight, native macOS Liquid Glass floating AI assistant that sees your screen, listens to your voice, points out controls visually, and glides across your desktop to get things done — powered by **Google Antigravity (`agy acp`)** and **Gemini 4 Hydrogen Low**.

Built in pure SwiftUI + AppKit with **zero third-party dependencies** and ~2,000 lines of code, Plume compiles straight to a self-contained `.app` bundle via `swiftc` in seconds.

---

## Highlights

- **Native Liquid Glass Floating Bar** — A non-activating `NSPanel` that floats above all Spaces and full-screen apps without stealing focus, folds into a compact pill while working or listening, and remembers its relative screen anchor across displays.
- **Multimodal Input (Text, Voice & Screen)** — Type naturally, toggle hands-free continuous voice (`⌘D`) with in-memory 16 kHz PCM WAV streaming (zero temp files, 0.35s pre-roll ring buffer, adaptive VAD endpointing, automatic Bluetooth route recovery), and share the active window's display on demand via `ScreenCaptureKit`.
- **Skydive-Style Cursor Glide & Visual Overlays** — Cursor glides, drags, and pixel scrolling ease in and out in sync with the target display via `CADisplayLink`. The cursor follows a gentle quadratic Bézier curve. `TimelineView` and `Canvas` render a tapered cyan trail, an animated petal pointer, and click and scroll ripples that fade smoothly between steps. Visual guidance (`point`, `circle`, and floating glass `note` callouts) works without clicking.
- **Faster desktop actions** — Plume keeps a sandboxed `agy acp` process warm. It handles explicit app launches and Chrome homepage requests locally. With screen sharing and control enabled, it can also handle explicit navigation shortcuts and quoted text for a focused input field locally. The model receives a JPEG up to 1152 pixels on the long edge. Plume keeps the larger capture for local Vision OCR and uses Accessibility (AX) to check focus and align clicks.
- **Auto-Dismissing Result Bubbles** — Action completions, short notices, and Q&A replies fade away automatically based on reading length, pause while hovered so you can read or copy text, and can be dismissed anytime via `×` or `Esc`.
- **Privacy & Safety First** — Password managers are excluded from screen capture; terminals, script tools, password managers, System Settings automation, and secure input fields are strictly blocked; screen content is treated as untrusted data; irreversible high-risk actions require confirmation; manual clicks/scrolls/keys yield immediately, and double-tapping `Esc` stops everything instantly.

---

## Requirements

| Requirement | Details |
| :--- | :--- |
| **OS** | macOS 26.0+ (uses Liquid Glass `.glassEffect`, `ScreenCaptureKit`, SwiftUI Observation) |
| **Toolchain** | Xcode Command Line Tools (`swiftc`, `codesign`) |
| **AI Runtime** | Official [Google Antigravity CLI](https://antigravity.google/) installed at `~/.local/bin/agy`, signed in with an account that has access to `gemini-4-hydrogen-low` |

---

## Quick Start

### 1. Build & Launch

```bash
git clone https://github.com/gongzhiyun/Plume.git
cd Plume
./script/build_and_run.sh --verify
```

By default, the build script compiles with `swiftc`, packages `~/Applications/轻羽.app` using **ad-hoc code signing (`-`)** and Bundle ID `local.plume.app`, verifies the signature, and launches the app immediately — no Apple Developer account required.

### 2. Optional: Preserve macOS Permissions Across Rebuilds

With ad-hoc signing (`-`), macOS may ask you to re-grant Screen Recording / Accessibility permissions after rebuilding. To preserve permissions across rebuilds, sign with your own Apple Development certificate:

```bash
cp .env.example .env.local
```

Inspect available certificates via `security find-identity -v -p codesigning`, then edit `.env.local` (gitignored):

```bash
BUNDLE_ID="com.yourname.plume"
SIGNING_IDENTITY="Apple Development: Your Name (XXXXXXXXXX)"
SIGNING_TEAM_ID="XXXXXXXXXX"
```

Run `./script/build_and_run.sh --verify` again — the script loads `.env.local` automatically.

### 3. Grant macOS Permissions

Plume requests only the permissions needed for the features you enable:

- **Screen Recording** — Required to let Plume see the active window's screen (excluding Plume itself and password managers).
- **Accessibility** — Required when asking Plume to click, scroll, drag, type, or press shortcuts.
- **Microphone** — Required only when you activate voice mode (`⌘D` or mic button).

> **Tip:** Right-click the menu bar icon (`cursorarrow.rays`) anytime for quick links to **Screen Recording** and **Accessibility** settings.

---

## Keyboard Shortcuts & Controls

| Shortcut / Action | Scope | Description |
| :--- | :--- | :--- |
| `⌃⌥Space` | Global | Show or hide the Plume floating bar |
| `Esc` `Esc` (within 1s) | Global | Emergency stop while running or listening |
| `⌘D` | Bar focused | Toggle continuous voice input |
| `⌘N` | Bar focused | Start a new conversation (resets ACP session) |
| `↩` (Enter) | Bar focused | Send text prompt |
| `Esc` | Bar focused | Step-by-step: clear draft → dismiss prompt → close result bubble → hide bar |
| Drag left grip / bar edge | Bar | Reposition anywhere (anchor saved per display) |
| Left-click menu bar icon | Menu bar | Toggle show / hide |
| Right-click menu bar icon | Menu bar | Model indicator, Show/Hide, New Chat, Permission Settings, Quit |

---

## How It Works

![Plume Architecture](docs/architecture.svg)

### Supported Action Protocol

The bundled agent instruction ([qingyu-bar.md](qingyu-bar.md)) constrains the model to return a single JSON action object per turn with `tools: []`:

| Action | Description |
| :--- | :--- |
| `answer` | Streamed text reply, follow-up question, or verified completion summary |
| `point` / `circle` / `note` / `clear` | Read-only visual overlays on the screen (arrow pointer, highlighted circle, floating glass note) |
| `open` | Launch or switch to a local GUI app (or open a homepage directly in Google Chrome) |
| `click` / `doubleClick` / `rightClick` | Smooth curved cursor glide + click ripple at normalized `(0..1000, 0..1000)` coordinates; optional `targetText` enables ROI Vision OCR centering, with native AX click snapping as fallback |
| `drag` | Smooth glide to start point + ease-in-out drag to `(x2, y2)` with glowing trail |
| `scroll` | Smooth glide to target + pixel-smooth vertical scrolling (`dy`) |
| `type` | Chunked Unicode text input into the currently focused field |
| `key` | Whitelisted macOS shortcuts (`cmd+a/c/v/x/z/s/f/l/t/n/w/+/-/0`, `cmd+shift+z`, arrows, `return`, `tab`, `escape`, `delete`, etc.) |
| `batch` | Plan up to six actions in one turn. After an initial `open`, only keyboard steps are allowed. Plume checks the active app and waits for a text field before typing. |
| `wait` | Recheck loading screens at least one second after the previous observation, including model response time. |
| `screen` | Ask the user to enable screen sharing when visual context is needed |

For requests that only ask for input events, `"actionOnly": true` on the outer action ends the turn after dispatch. Tasks that require a result or confirmation still use a fresh screen observation.

---

## Project Structure

```text
.
├── Qingyu.swift            # App entry point, state machine, shortcuts, turn loop & overlay lifecycle
├── Bar.swift               # Liquid Glass floating bar, auto-dismiss bubbles, Mark & GlideOverlay (Canvas)
├── Desktop.swift           # ScreenCaptureKit capture, AX focus/snap, ROI Vision OCR, curved glide & CGEvent input
├── Antigravity.swift       # Persistent agy acp JSON-RPC client, streaming answer parser & safety checks
├── Voice.swift             # 16 kHz in-memory PCM ring buffer, adaptive VAD endpointing & WAV encoder
├── qingyu-bar.md           # Agent system prompt defining JSON actions and safety rules
├── script/
│   └── build_and_run.sh    # Zero-dependency swiftc build, bundle, codesign & launch script
├── docs/
│   ├── architecture.svg    # English architecture diagram
│   └── architecture.zh-CN.svg # Simplified Chinese architecture diagram
├── .env.example            # Optional local code-signing / Bundle ID override template
├── 轻羽.icns               # Application icon
├── README.md               # English documentation
├── README.zh-CN.md         # Simplified Chinese documentation
└── LICENSE                 # MIT License
```

---

## Safety & Privacy Model

Plume is designed so that **only the local macOS UI can execute desktop actions**:

1. **Sandboxed, Tool-Free ACP Process** — `agy acp` runs with `--sandbox --disable-telemetry --include-default-customizations=false` and `tools: []`. Any unexpected server tool call or permission request immediately terminates the subprocess.
2. **Subscription-Only Auth** — Ambient API key environment variables (`GEMINI_API_KEY`, `GOOGLE_API_KEY`, `GOOGLE_APPLICATION_CREDENTIALS`, `GOOGLE_GENAI_USE_VERTEXAI`, `GOOGLE_GENAI_USE_GCA`) are cleared before spawning `agy`, and the session enforces `gemini-4-hydrogen-low`.
3. **Sensitive App Isolation** — Password managers (`Keychain Access`, `Passwords`, `1Password`, `Bitwarden`, `SecurityAgent`) are excluded from `SCContentFilter` screenshots. Automation refuses to control password managers, terminals (`Terminal`, `iTerm`, `Ghostty`, `Warp`, `Kitty`, `Alacritty`, `WezTerm`), script runners (`Script Editor`, `Automator`, `Shortcuts`), System Settings, Plume itself, or any secure input field (`IsSecureEventInputEnabled()`).
4. **High-Risk Confirmation** — Routine explicitly requested actions (clicking, typing, searching, pressing Return, sending requested messages, closing tabs) execute smoothly without nagging, while genuinely irreversible / financial / destructive actions (payments, purchases, transfers, permanent deletion, emptying trash, deleting/overwriting files, uninstalling, deleting accounts) require explicit user confirmation.
5. **Instant Human Takeover & Loop Guards** — Any user click, drag, scroll, keypress, or foreground app switch pauses automation immediately. Repeated stalled steps (no visual diff in 160×100 preview after 2 attempts) or turns exceeding 18 steps stop automatically.

---

## Build Configuration

All build variables can be passed inline or placed in `.env.local`:

| Variable | Default | Description |
| :--- | :--- | :--- |
| `BUNDLE_ID` | `local.plume.app` | `CFBundleIdentifier` written into `Info.plist` |
| `SIGNING_IDENTITY` | `-` | Signing identity passed to `codesign` (`-` = ad-hoc) |
| `SIGNING_TEAM_ID` | *(empty)* | Optional Apple Team OU for strict `-R` signature verification |
| `APP_PATH` | `~/Applications/轻羽.app` | Target install location for the built `.app` bundle |
| `ARCH` | `$(uname -m)` | Target CPU architecture for `swiftc` |

---

## Troubleshooting

- **"Cannot find Antigravity CLI"** — Make sure Google Antigravity CLI is installed and executable at `~/.local/bin/agy`, and sign in via Antigravity before using Plume.
- **Screen capture still asks for permission after granting** — macOS applies new Screen Recording grants on restart; quit Plume from the menu bar icon and reopen it. If you rebuild frequently, configure `.env.local` with your Apple Development certificate.
- **`⌃⌥Space` hotkey conflict** — Another app has already registered `Control + Option + Space`. You can still open Plume anytime by clicking its menu bar icon.
- **Audio input drops when switching Bluetooth headphones** — Plume automatically retries `AVAudioEngine` recovery at 250ms / 500ms / 1000ms after route changes; if it still fails, toggle voice off and on (`⌘D`).

---

## License

Released under the [MIT License](LICENSE).

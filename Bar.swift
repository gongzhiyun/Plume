import SwiftUI
import QuartzCore

struct Petal: Shape {
    private static let unitPath: Path = {
        var path = Path()
        for i in 0...120 {
            let a = CGFloat(i) * .pi / 60
            let r = 0.46 + 0.036 * cos(6 * a + 1.1)
            let point = CGPoint(x: 0.5 + r * cos(a), y: 0.5 + r * sin(a))
            if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }()

    func path(in box: CGRect) -> Path {
        let transform = CGAffineTransform(translationX: box.minX, y: box.minY)
            .scaledBy(x: box.width, y: box.height)
        return Self.unitPath.applying(transform)
    }
}

struct Pointer: View {
    var size: CGFloat
    var level: Float = 0
    var body: some View {
        ZStack {
            Petal().fill(RadialGradient(colors: [Color(red: 0.07, green: 0.49, blue: 1),
                                                .cyan, Color(red: 0.8, green: 0.97, blue: 1)],
                                        center: .center, startRadius: size * 0.15, endRadius: size * 0.51))
                .overlay(Petal().stroke(.white.opacity(0.55), lineWidth: 0.8))
                .rotationEffect(.degrees(Double(level) * 21))
            Image(systemName: "location.north.fill").resizable().scaledToFit()
                .foregroundStyle(Color(red: 0.01, green: 0.17, blue: 0.29))
                .rotationEffect(.degrees(-43)).frame(width: size * 0.37, height: size * 0.37)
        }
        .frame(width: size, height: size)
        .scaleEffect(1 + 0.13 * CGFloat(level))
        .shadow(color: .blue.opacity(0.23), radius: 3, y: 1)
        .accessibilityHidden(true)
    }
}

struct MarkOverlay: View {
    let state: OverlayState
    var body: some View {
        if let glide = state.glide {
            GlideOverlay(model: glide)
        } else if let model = state.model {
            Mark(step: model.step, size: model.size, target: model.target, screen: model.screen)
        } else {
            Color.clear
        }
    }
}

private struct GlideOverlay: View {
    let model: GlideModel

    private static func ribbonPath(points: [(point: CGPoint, life: Double)], maxHalfWidth: CGFloat) -> Path? {
        guard points.count >= 2 else { return nil }
        var left: [CGPoint] = []
        var right: [CGPoint] = []
        left.reserveCapacity(points.count)
        right.reserveCapacity(points.count)
        var lastNormal = CGPoint(x: 0, y: 1)
        let denom = Double(points.count - 1)
        for i in points.indices {
            let prev = points[max(0, i - 1)].point
            let next = points[min(points.count - 1, i + 1)].point
            let dx = next.x - prev.x
            let dy = next.y - prev.y
            let len = hypot(dx, dy)
            let normal = len > 0.001 ? CGPoint(x: -dy / len, y: dx / len) : lastNormal
            lastNormal = normal
            let progress = Double(i) / denom
            let w = maxHalfWidth * CGFloat(pow(progress, 1.35) * points[i].life)
            let p = points[i].point
            left.append(CGPoint(x: p.x + normal.x * w, y: p.y + normal.y * w))
            right.append(CGPoint(x: p.x - normal.x * w, y: p.y - normal.y * w))
        }
        var path = Path()
        path.move(to: left[0])
        for p in left.dropFirst() { path.addLine(to: p) }
        for p in right.reversed() { path.addLine(to: p) }
        path.closeSubpath()
        return path
    }

    var body: some View {
        TimelineView(.animation) { _ in
            let now = CACurrentMediaTime()
            let pointerAlpha = model.fadeStart.map { min(1, max(0, 1 - (now - $0) / GlideModel.fadeDuration)) } ?? 1
            let pressed = now < model.pressedUntil

            ZStack(alignment: .topLeading) {
                Canvas { [trail = model.trail, ripples = model.ripples] context, _ in
                    // Tapered glowing comet ribbon (seam-free)
                    var live: [(point: CGPoint, life: Double)] = []
                    live.reserveCapacity(trail.count)
                    for sample in trail {
                        let age = now - sample.time
                        guard age >= 0, age < TrailSample.lifetime else { continue }
                        let life = 1 - age / TrailSample.lifetime
                        if let prev = live.last, hypot(sample.point.x - prev.point.x, sample.point.y - prev.point.y) < 0.8 {
                            live[live.count - 1] = (sample.point, life)
                        } else {
                            live.append((sample.point, life))
                        }
                    }
                    if live.count >= 2,
                       let startPt = live.first?.point,
                       let endPt = live.last?.point,
                       hypot(endPt.x - startPt.x, endPt.y - startPt.y) >= 1.5 {
                        let headLife = live.last?.life ?? 0
                        let glowGrad = Gradient(stops: [
                            .init(color: Color.cyan.opacity(0), location: 0),
                            .init(color: Color.cyan.opacity(0.28 * headLife), location: 1)
                        ])
                        let bodyGrad = Gradient(stops: [
                            .init(color: Color(red: 0.12, green: 0.68, blue: 1).opacity(0), location: 0),
                            .init(color: Color(red: 0.12, green: 0.68, blue: 1).opacity(0.76 * headLife), location: 1)
                        ])
                        let coreGrad = Gradient(stops: [
                            .init(color: Color.white.opacity(0), location: 0.35),
                            .init(color: Color.white.opacity(0.82 * headLife), location: 1)
                        ])
                        if let glow = Self.ribbonPath(points: live, maxHalfWidth: 7.5) {
                            context.fill(glow, with: .linearGradient(glowGrad, startPoint: startPt, endPoint: endPt))
                        }
                        if let body = Self.ribbonPath(points: live, maxHalfWidth: 3.0) {
                            context.fill(body, with: .linearGradient(bodyGrad, startPoint: startPt, endPoint: endPt))
                        }
                        if let core = Self.ribbonPath(points: live, maxHalfWidth: 1.2) {
                            context.fill(core, with: .linearGradient(coreGrad, startPoint: startPt, endPoint: endPt))
                        }
                        let capR = 2.8 * CGFloat(headLife)
                        if capR > 0.4 {
                            let capRect = CGRect(x: endPt.x - capR, y: endPt.y - capR, width: capR * 2, height: capR * 2)
                            context.fill(Path(ellipseIn: capRect), with: .color(.white.opacity(0.85 * headLife)))
                        }
                    }

                    // Click / scroll ripples
                    for ripple in ripples {
                        let age = now - ripple.time
                        guard age >= 0, age < ClickRipple.lifetime else { continue }
                        let p = age / ClickRipple.lifetime
                        let ease = 1 - pow(1 - p, 2.5)
                        let fade = (1 - p) * (1 - p)
                        switch ripple.kind {
                        case .scroll:
                            let r = 8 + 15 * ease
                            let rect = CGRect(x: ripple.center.x - r, y: ripple.center.y - r, width: r * 2, height: r * 2)
                            context.stroke(Path(ellipseIn: rect),
                                           with: .color(Color.cyan.opacity(0.55 * fade)),
                                           style: StrokeStyle(lineWidth: 2))
                        case .click, .rightClick:
                            let accent = ripple.kind == .rightClick
                                ? Color(red: 0.42, green: 0.44, blue: 1)
                                : Color(red: 0.06, green: 0.61, blue: 1)
                            if p < 0.45 {
                                let fillR = 5 + 12 * ease
                                let fillRect = CGRect(x: ripple.center.x - fillR, y: ripple.center.y - fillR,
                                                      width: fillR * 2, height: fillR * 2)
                                context.fill(Path(ellipseIn: fillRect),
                                             with: .color(accent.opacity(0.22 * (1 - p / 0.45))))
                            }
                            let r = 6 + 26 * ease
                            let rect = CGRect(x: ripple.center.x - r, y: ripple.center.y - r, width: r * 2, height: r * 2)
                            let ring = Path(ellipseIn: rect)
                            context.stroke(ring, with: .color(.white.opacity(0.68 * fade)),
                                           style: StrokeStyle(lineWidth: 3.4 * (1 - 0.35 * p)))
                            context.stroke(ring, with: .color(accent.opacity(0.95 * fade)),
                                           style: StrokeStyle(lineWidth: 2.1 * (1 - 0.3 * p)))
                        }
                    }
                }
                .allowsHitTesting(false)

                if pointerAlpha > 0.01 {
                    Pointer(size: 36, level: Float(model.speed * 0.8))
                        .scaleEffect(pressed ? 0.84 : 1.0)
                        .animation(.easeOut(duration: 0.08), value: pressed)
                        .opacity(pointerAlpha)
                        .position(x: model.cursor.x + 14, y: model.cursor.y + 14)
                }
            }
            .frame(width: model.frame.width, height: model.frame.height)
        }
    }
}

struct Mark: View {
    let step: Step
    let size: CGSize
    let target: CGPoint
    let screen: CGSize
    var body: some View {
        ZStack(alignment: .topLeading) {
            if step.action == .drag, let x = step.x2, let y = step.y2,
               (0...1000).contains(x), (0...1000).contains(y) {
                let end = CGPoint(x: x * screen.width / 1000, y: y * screen.height / 1000)
                Path { path in
                    path.move(to: target)
                    path.addLine(to: end)
                }
                .stroke(.cyan, style: StrokeStyle(lineWidth: 3, dash: [6, 4]))
                Circle().stroke(.cyan, lineWidth: 3).frame(width: 20, height: 20).position(end)
            }
            if [.circle, .click, .doubleClick, .rightClick, .drag].contains(step.action) {
                Ellipse().stroke(.white, lineWidth: 6)
                    .overlay(Ellipse().stroke(Color(red: 0.06, green: 0.61, blue: 1), lineWidth: 3.5))
                    .shadow(color: .black.opacity(0.22), radius: 3)
                    .frame(width: size.width, height: size.height)
                    .position(target)
            }
            if step.action != .circle && step.action != .note {
                Pointer(size: 44).position(x: target.x + 13, y: target.y + 13)
            }
            if [.point, .circle, .note].contains(step.action), !step.label.isEmpty {
                let offset = max(62, size.height / 2 + 40)
                Text(step.label).font(.system(size: 14, weight: .medium))
                    .lineLimit(3).padding(.horizontal, 14).padding(.vertical, 9)
                    .glassEffect(.regular, in: .rect(cornerRadius: 18))
                    .frame(maxWidth: 260)
                    .position(x: min(screen.width - 136, max(136, target.x)),
                              y: min(screen.height - 48, max(48, target.y + offset <= screen.height - 48
                                ? target.y + offset : target.y - offset)))
            }
        }.frame(width: screen.width, height: screen.height)
    }
}

final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { !ignoresMouseEvents }
    override var canBecomeMain: Bool { false }

    init(overlay: Bool = false) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        backgroundColor = .clear
        isOpaque = false
        isReleasedWhenClosed = false
        level = overlay ? .popUpMenu : .statusBar
        hasShadow = !overlay
        if overlay { animationBehavior = .none }
        hidesOnDeactivate = false
        isFloatingPanel = true
        ignoresMouseEvents = overlay
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        setAccessibilityLabel(overlay ? "轻羽屏幕指引" : "轻羽")
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "z" {
            return NSApp.sendAction(Selector(("redo:")), to: nil, from: self)
        }
        if modifiers == .command,
           let key = event.charactersIgnoringModifiers?.lowercased(),
           let action = ["v": #selector(NSText.paste(_:)), "c": #selector(NSText.copy(_:)),
                         "a": #selector(NSText.selectAll(_:)), "x": #selector(NSText.cut(_:)),
                         "z": Selector(("undo:"))][key] {
            return NSApp.sendAction(action, to: nil, from: self)
        }
        return super.performKeyEquivalent(with: event)
    }
}

private struct DragArea: NSViewRepresentable {
    let app: Qingyu

    final class Handle: NSView {
        weak var app: Qingyu?
        private var grab = CGPoint.zero
        private var moved = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            grab = event.locationInWindow
            moved = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window else { return }
            let cursor = window.convertPoint(toScreen: event.locationInWindow)
            let origin = CGPoint(x: cursor.x - grab.x, y: cursor.y - grab.y)
            if !moved && hypot(origin.x - window.frame.minX, origin.y - window.frame.minY) < 2 { return }
            moved = true
            NSCursor.closedHand.set()
            window.setFrameOrigin(origin)
        }

        override func mouseUp(with event: NSEvent) {
            if moved { app?.finishDrag() } else { app?.focus() }
            window?.invalidateCursorRects(for: self)
        }
    }

    func makeNSView(context: Context) -> Handle {
        let handle = Handle()
        handle.app = app
        return handle
    }

    func updateNSView(_ view: Handle, context: Context) {}
}

// Isolated subviews keep high-frequency updates (audio level, hover, streaming status)
// from re-evaluating the entire Bar view tree.
private struct CompactPointer: View {
    let app: Qingyu
    var body: some View {
        Pointer(size: 39, level: app.level)
            .animation(.easeOut(duration: 0.11), value: app.level)
    }
}

private struct AudioBars: View {
    let app: Qingyu
    private static let weights: [CGFloat] = [8, 13, 19, 13, 8]
    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { i in
                Capsule().fill(Color.cyan).frame(width: 2.5, height: 4 + CGFloat(app.level) * Self.weights[i])
            }
        }.animation(.linear(duration: 0.09), value: app.level)
    }
}

private struct CloseBadge: View {
    let app: Qingyu
    var body: some View {
        if app.hover {
            Button { app.hide() } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                    .frame(width: 19, height: 19).glassEffect(.regular, in: .circle)
            }.help("收起  ⌃⌥空格").accessibilityLabel("收起")
        }
    }
}

private struct ResultBubble: View {
    let app: Qingyu
    var body: some View {
        if !app.status.isEmpty {
            Group {
                if !app.streamingAnswer && app.status.count < 19 && !app.status.contains("\n") {
                    HStack(spacing: 8) {
                        if app.running && !app.streamingAnswer { ProgressView().controlSize(.small) }
                        Text(app.status).textSelection(.enabled)
                    }
                    .font(.system(size: 13, weight: .medium)).padding(.horizontal, 15).padding(.vertical, 8)
                    .glassEffect(.regular, in: .capsule)
                } else {
                    ViewThatFits(in: .vertical) {
                        Text(app.status).fixedSize(horizontal: false, vertical: true)
                        ScrollView { Text(app.status).frame(maxWidth: .infinity, alignment: .leading) }
                            .defaultScrollAnchor(.bottom)
                    }
                    .font(.system(size: 14)).lineSpacing(3).textSelection(.enabled)
                    .frame(width: 300, alignment: .leading).frame(maxHeight: 245)
                    .padding(.horizontal, 16).padding(.vertical, 13)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
                }
            }
            .overlay(alignment: .topTrailing) {
                if !app.running && app.bubbleHover {
                    Button { app.clearStatus() } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            .frame(width: 19, height: 19).glassEffect(.regular, in: .circle)
                    }
                    .help("关闭  Esc").accessibilityLabel("关闭")
                }
            }
            .onHover { app.setBubbleHover($0) }
            .onDisappear { app.setBubbleHover(false) }
        }
    }
}

struct Bar: View {
    @Bindable var app: Qingyu
    @FocusState private var editing: Bool

    private var dragArea: some View { DragArea(app: app) }

    var body: some View {
        VStack(spacing: 6) {
            if app.compact {
                let label = app.running ? app.status : "正在听"
                VStack(spacing: -3) {
                    CompactPointer(app: app)
                        .overlay(dragArea)
                    HStack(spacing: 9) {
                        Button { app.focus() } label: {
                            Text(label).lineLimit(1)
                                .contentTransition(.opacity)
                                .animation(.easeOut(duration: 0.12), value: label)
                                .frame(minWidth: app.running ? 91 : nil, maxWidth: 230).fixedSize()
                        }
                        stopButton
                    }
                    .font(.system(size: 13, weight: .medium))
                    .padding(.leading, 14).padding(.trailing, 7).frame(height: 34)
                    .glassEffect(.regular, in: .capsule)
                }
                .onTapGesture { app.focus() }
            } else {
                field
                if let prompt = app.prompt {
                    promptView(prompt)
                } else {
                    ResultBubble(app: app)
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(dragArea)
        .fixedSize()
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
            DispatchQueue.main.async { app.fit(size) }
        }
        .onChange(of: app.focusID, initial: true) { _, _ in
            if app.activeField { editing = true }
        }
        .onChange(of: app.activeField) { _, active in editing = active }
        .onChange(of: editing) { _, new in if new { app.activeField = true } }
    }

    var field: some View {
        HStack(spacing: 7) {
            VStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { _ in
                    HStack(spacing: 3) {
                        Circle().frame(width: 3, height: 3)
                        Circle().frame(width: 3, height: 3)
                    }
                }
            }
            .foregroundStyle(.secondary).frame(width: 26, height: 40)
            .overlay(dragArea)
            .help("按住拖动轻羽")
            .accessibilityLabel("拖动轻羽")
            TextField("轻羽", text: $app.draft)
                .textFieldStyle(.plain).font(.system(size: 16, weight: .medium))
                .focused($editing).onSubmit { app.submit() }
                .accessibilityLabel("问轻羽")
            if app.listening {
                AudioBars(app: app)
            }
            symbol(app.sharing ? "display" : "rectangle.slash", app.sharing ? "停止共享屏幕" : "共享当前屏幕",
                   active: app.sharing) { app.toggleScreen() }
            symbol(app.listening ? "mic.fill" : "mic", app.listening ? "静音  ⌘D" : "语音  ⌘D", active: app.listening) {
                app.toggleVoice()
            }
            if !app.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { app.submit() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 25)).foregroundStyle(.primary)
                }.help("发送  ↩").accessibilityLabel("发送")
            } else if app.running || app.listening {
                stopButton
            }
        }
        .padding(.leading, 10).padding(.trailing, 11)
        .frame(width: 322, height: 46)
        .glassEffect(.regular, in: .capsule)
        .overlay {
            Capsule().stroke(Color.cyan.opacity(editing ? 0.65 : 0), lineWidth: 1.4)
                .shadow(color: .cyan.opacity(0.65), radius: 3)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topLeading) {
            CloseBadge(app: app)
        }
        .onHover { app.hover = $0 }
    }

    var stopButton: some View {
        Button { app.stop() } label: {
            Image(systemName: "stop.circle.fill").font(.system(size: app.compact ? 21 : 25))
        }.help("停止  Esc Esc").accessibilityLabel("停止")
    }

    func symbol(_ name: String, _ label: String, active: Bool = false,
                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name).font(.system(size: 16, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : .primary)
                .frame(width: 25, height: 31).contentShape(Rectangle())
        }.help(label).accessibilityLabel(label)
    }

    func promptView(_ prompt: Qingyu.Prompt) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(app.status).font(.system(size: 13, weight: .medium)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(app.running ? "停止" : "仅文字") { app.dismissPrompt() }
                    .foregroundStyle(.secondary)
                Spacer()
                Button(app.buttonTitle) { app.accept() }
                    .fontWeight(.medium).padding(.horizontal, 12).frame(height: 28)
                    .foregroundStyle(.white).background(Color.accentColor, in: .capsule)
            }.font(.system(size: 13))
        }
        .frame(width: 284).padding(.horizontal, 17).padding(.vertical, 13)
        .glassEffect(.regular, in: .rect(cornerRadius: 23))
    }
}

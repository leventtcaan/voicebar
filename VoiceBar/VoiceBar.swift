import Cocoa
import Carbon

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()

// Prevents click on pill from stealing keyboard focus from the active text field.
// mouseDown is overridden to ensure clicks reach PillView even though the window
// never becomes key (NSApp would otherwise route clicks to the key window).
class VoiceBarWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func mouseDown(with event: NSEvent) {
        contentView?.mouseDown(with: event)
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    var overlayWindow: VoiceBarWindow?
    var pillView: PillView!
    var isRecording = false
    var targetApp: NSRunningApplication?   // app that owned focus when recording started
    var recordingProcess: Process?
    var hotKeyRef: EventHotKeyRef?
    var axObserver: AXObserver?
    var watchedPID: pid_t = 0
    var isBarVisible = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let trusted = AXIsProcessTrusted()
        log("VoiceBar started. AXTrusted=\(trusted) pid=\(ProcessInfo.processInfo.processIdentifier)")
        if !trusted {
            let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
            AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
            log("Requested AX permission prompt")
        }
        setupOverlayWindow()
        registerHotKey()
        startFocusWatcher()
    }

    func log(_ msg: String) {
        let line = "\(Date()): \(msg)\n"
        guard let data = line.data(using: .utf8) else { return }
        let url = URL(fileURLWithPath: "/tmp/voicebar.log")
        if let fh = try? FileHandle(forWritingTo: url) {
            fh.seekToEndOfFile(); fh.write(data); fh.closeFile()
        } else { try? data.write(to: url) }
    }

    // MARK: - Window
    // Extra 20pt padding (10 per side) so the glow shadow has room to render
    let winW: CGFloat = 160
    let winH: CGFloat = 46

    func setupOverlayWindow() {
        guard let screen = NSScreen.main else { return }
        let winX = (screen.frame.width - winW) / 2
        let winY = screen.visibleFrame.minY + 6   // just above dock

        let window = VoiceBarWindow(
            contentRect: NSRect(x: winX, y: winY, width: winW, height: winH),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.level = .floating
        window.backgroundColor = .clear
        window.isOpaque = false
        window.hasShadow = false
        window.ignoresMouseEvents = false          // ← allow clicks
        window.collectionBehavior = [.canJoinAllSpaces, .stationary]
        window.alphaValue = 0
        overlayWindow = window

        pillView = PillView(frame: NSRect(x: 0, y: 0, width: winW, height: winH))
        pillView.onTap = { [weak self] in
            self?.log("pill clicked")
            self?.toggleRecording()
        }
        window.contentView = pillView
    }

    // MARK: - Focus Detection

    func startFocusWatcher() {
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(appActivated(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )
        if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
            updateAXObserver(for: pid)
            checkFocusedElement()
        }
    }

    @objc func appActivated(_ note: Notification) {
        guard let ra = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        log("App activated: \(ra.localizedName ?? "?") pid=\(ra.processIdentifier)")
        updateAXObserver(for: ra.processIdentifier)
        checkFocusedElement()
    }

    func updateAXObserver(for pid: pid_t) {
        if let obs = axObserver, watchedPID != 0 {
            let old = AXUIElementCreateApplication(watchedPID)
            AXObserverRemoveNotification(obs, old, kAXFocusedUIElementChangedNotification as CFString)
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
            axObserver = nil
        }
        watchedPID = pid
        var obs: AXObserver?
        let err = AXObserverCreate(pid, { (_, _, _, refcon) in
            guard let ptr = refcon else { return }
            Unmanaged<AppDelegate>.fromOpaque(ptr).takeUnretainedValue().checkFocusedElement()
        }, &obs)
        guard err == .success, let observer = obs else { return }
        axObserver = observer
        let appEl = AXUIElementCreateApplication(pid)
        AXObserverAddNotification(observer, appEl,
                                  kAXFocusedUIElementChangedNotification as CFString,
                                  Unmanaged.passUnretained(self).toOpaque())
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    func checkFocusedElement() {
        let sysEl = AXUIElementCreateSystemWide()
        var ref: CFTypeRef?
        let axErr = AXUIElementCopyAttributeValue(sysEl, kAXFocusedUIElementAttribute as CFString, &ref)
        guard axErr == .success, let focused = ref else {
            log("checkFocused: AXError=\(axErr.rawValue), no element")
            if !isRecording { hideBar() }
            return
        }
        let el = focused as! AXUIElement
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? "nil"
        let capable = isTextCapable(el)
        log("checkFocused: role=\(role) textCapable=\(capable) barVisible=\(isBarVisible)")
        if capable {
            if !isBarVisible { showBar(state: .idle) }
        } else {
            if !isRecording { hideBar() }
        }
    }

    func isTextCapable(_ el: AXUIElement) -> Bool {
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? ""
        if ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"].contains(role) { return true }
        if role == "AXScrollArea" {
            var childrenRef: CFTypeRef?
            AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &childrenRef)
            if let children = childrenRef as? [AXUIElement] {
                return children.contains {
                    var r: CFTypeRef?
                    AXUIElementCopyAttributeValue($0, kAXRoleAttribute as CFString, &r)
                    return (r as? String) == "AXTextArea"
                }
            }
        }
        return false
    }

    // MARK: - Visibility

    func showBar(state: BarState) {
        DispatchQueue.main.async {
            let fadingIn = !self.isBarVisible
            if fadingIn {
                // Capture the text-field owner NOW — before any click can make VoiceBar frontmost
                let front = NSWorkspace.shared.frontmostApplication
                let myID  = Bundle.main.bundleIdentifier
                if front?.bundleIdentifier != myID {
                    self.targetApp = front
                    self.log("showBar: captured targetApp=\(front?.localizedName ?? "nil")")
                }
                self.isBarVisible = true
                self.overlayWindow?.alphaValue = 0
                self.overlayWindow?.orderFront(nil)
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.15
                    self.overlayWindow?.animator().alphaValue = 1.0
                }
            }
            // Apply state after fade-in completes so glow doesn't fight the alpha animation
            let delay = fadingIn ? 0.15 : 0.0
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                self.pillView.setState(state)
            }
        }
    }

    func hideBar() {
        DispatchQueue.main.async {
            guard self.isBarVisible else { return }
            self.isBarVisible = false
            self.pillView.setState(.idle)
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.15
                self.overlayWindow?.animator().alphaValue = 0
            }) {
                self.overlayWindow?.orderOut(nil)
                self.overlayWindow?.alphaValue = 1.0
            }
        }
    }

    // MARK: - Hot Key (⌥Space)

    func registerHotKey() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { (_, _, userData) -> OSStatus in
            Unmanaged<AppDelegate>.fromOpaque(userData!).takeUnretainedValue().hotKeyPressed()
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), nil)
        let hotKeyID = EventHotKeyID(signature: OSType(0x5654_4253), id: 1)
        RegisterEventHotKey(49, UInt32(optionKey), hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)

        // Global NSEvent monitor as belt-and-suspenders fallback for the Carbon hotkey
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 49,
                  event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .option else { return }
            self?.log("NSEvent global monitor: ⌥Space")
            DispatchQueue.main.async { self?.toggleRecording() }
        }
    }

    @objc func hotKeyPressed() {
        log("hotkey: ⌥Space fired, isBarVisible=\(isBarVisible) isRecording=\(isRecording)")
        toggleRecording()
    }

    // MARK: - Recording (triggered by click or ⌥Space)

    func toggleRecording() {
        log("toggleRecording: isBarVisible=\(isBarVisible) isRecording=\(isRecording)")
        // Always allow stopping a recording in progress
        if isRecording { stopRecording(); return }
        // Only start if the bar is visible (we're in a text context)
        guard isBarVisible else {
            log("toggleRecording: skipped — bar not visible (not in text context)")
            return
        }
        startRecording()
    }

    func startRecording() {
        // targetApp was already set in showBar() when Terminal was still frontmost.
        // Re-capture only if it's still a non-VoiceBar app (covers hotkey path where
        // focus never left Terminal). Never overwrite with VoiceBar itself.
        let front = NSWorkspace.shared.frontmostApplication
        if front?.bundleIdentifier != Bundle.main.bundleIdentifier {
            targetApp = front
        }
        isRecording = true
        log("startRecording: targetApp=\(targetApp?.localizedName ?? "nil") pid=\(targetApp?.processIdentifier ?? -1)")
        showBar(state: .recording)
        let soxPath = FileManager.default.fileExists(atPath: "/opt/homebrew/bin/sox")
            ? "/opt/homebrew/bin/sox" : "/usr/local/bin/sox"
        recordingProcess = Process()
        recordingProcess?.executableURL = URL(fileURLWithPath: soxPath)
        recordingProcess?.arguments = ["-d", "-r", "16000", "-c", "1", "-b", "16",
                                       "/tmp/voicebar.wav", "trim", "0", "30"]
        try? recordingProcess?.run()
    }

    func stopRecording() {
        isRecording = false
        showBar(state: .processing)
        recordingProcess?.terminate()
        recordingProcess = nil
        DispatchQueue.global().async { self.transcribe() }
    }

    // MARK: - Transcription

    func transcribe() {
        let home = NSHomeDirectory()
        log("transcribe: starting whisper")
        let whisper = Process()
        whisper.executableURL = URL(fileURLWithPath: "\(home)/whisper.cpp/build/bin/whisper-cli")
        whisper.arguments = ["-m", "\(home)/whisper.cpp/models/ggml-base.en.bin",
                             "-f", "/tmp/voicebar.wav", "--no-timestamps", "-np", "-l", "en"]
        let pipe = Pipe()
        whisper.standardOutput = pipe
        whisper.standardError = Pipe()
        try? whisper.run()
        whisper.waitUntilExit()
        log("transcribe: whisper exited, status=\(whisper.terminationStatus)")

        let raw = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        log("transcribe: raw=[\(raw)]")

        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                      .replacingOccurrences(of: "[BLANK_AUDIO]", with: "")
                      .trimmingCharacters(in: .whitespacesAndNewlines)
        log("transcribe: cleaned=[\(text)]")

        guard !text.isEmpty else {
            log("transcribe: empty result, returning to idle")
            showBar(state: .idle)
            return
        }

        let app = targetApp   // capture before async hop
        log("transcribe: will paste into \(app?.localizedName ?? "nil")")

        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            self.showBar(state: .done)

            // 1. Re-activate the recorded app so keyboard focus returns to it
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                if let app = app {
                    // activate() is the macOS 14+ replacement; activate(options:) is
                    // deprecated and has no effect on macOS 14+ (Darwin 23+).
                    if #available(macOS 14.0, *) {
                        app.activate()
                    } else {
                        app.activate(options: [.activateIgnoringOtherApps])
                    }
                    self.log("transcribe: activated \(app.localizedName ?? "?")")
                }

                // 2. Give the activation a moment to settle, then paste
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil"
                    self.log("transcribe: frontmost before paste=\(front)")

                    let src  = CGEventSource(stateID: .hidSystemState)
                    let down = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: true)
                    let up   = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: false)
                    down?.flags = .maskCommand
                    up?.flags   = .maskCommand
                    down?.post(tap: .cgSessionEventTap)
                    up?.post(tap: .cgSessionEventTap)
                    self.log("transcribe: paste CGEvent fired")

                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        self.showBar(state: .idle)
                    }
                }
            }
        }
    }
}

// MARK: - States

enum BarState { case idle, recording, processing, done }

// MARK: - Outlined Pill View

class PillView: NSView {
    var onTap: (() -> Void)?

    // Dim base stroke — always visible
    private let baseStroke = CAShapeLayer()
    // Glow/highlight stroke — animated per state
    private let glowStroke = CAShapeLayer()
    // Running light for processing
    private var runnerLayer: CAShapeLayer?

    // Visual pill is inset 10pt from the window edges so shadow has room
    private let pad: CGFloat = 10

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false

        let p = pillPath()

        baseStroke.path = p
        baseStroke.fillColor = NSColor.clear.cgColor
        baseStroke.strokeColor = NSColor(white: 1, alpha: 0.7).cgColor
        baseStroke.lineWidth = 1
        baseStroke.masksToBounds = false
        layer?.addSublayer(baseStroke)

        glowStroke.path = p
        glowStroke.fillColor = NSColor.clear.cgColor
        glowStroke.strokeColor = NSColor.white.cgColor
        glowStroke.lineWidth = 1.5
        glowStroke.opacity = 0
        glowStroke.shadowColor = NSColor.white.cgColor
        glowStroke.shadowOffset = .zero
        glowStroke.shadowOpacity = 1.0
        glowStroke.shadowRadius = 8
        glowStroke.masksToBounds = false
        layer?.addSublayer(glowStroke)
    }

    required init?(coder: NSCoder) { fatalError() }

    private func pillPath() -> CGPath {
        let rect = bounds.insetBy(dx: pad, dy: pad)
        return CGPath(roundedRect: rect, cornerWidth: rect.height / 2,
                      cornerHeight: rect.height / 2, transform: nil)
    }

    override func layout() {
        super.layout()
        let p = pillPath()
        baseStroke.path = p
        glowStroke.path = p
        runnerLayer?.path = p
    }

    func setState(_ state: BarState) {
        baseStroke.removeAllAnimations()
        glowStroke.removeAllAnimations()
        glowStroke.opacity = 0
        runnerLayer?.removeFromSuperlayer()
        runnerLayer = nil

        switch state {

        case .idle:
            baseStroke.strokeColor = NSColor(white: 1, alpha: 0.7).cgColor
            baseStroke.lineWidth = 1.0

        case .recording:
            baseStroke.strokeColor = NSColor.white.cgColor
            baseStroke.lineWidth = 1.5
            glowStroke.lineWidth = 3
            glowStroke.shadowRadius = 10
            // Pulse: glow breathes 0.25 ↔ 1.0
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = 0.25
            pulse.toValue   = 1.0
            pulse.duration  = 0.85
            pulse.autoreverses = true
            pulse.repeatCount  = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            glowStroke.opacity = 0.25
            glowStroke.add(pulse, forKey: "glow")

        case .processing:
            baseStroke.strokeColor = NSColor(white: 1, alpha: 0.25).cgColor
            baseStroke.lineWidth = 1.0

            // Running light: a lit segment travels around the perimeter
            let runner = CAShapeLayer()
            runner.path = pillPath()
            runner.fillColor = NSColor.clear.cgColor
            runner.strokeColor = NSColor.white.cgColor
            runner.lineWidth   = 1.5
            runner.shadowColor = NSColor.white.cgColor
            runner.shadowRadius = 6
            runner.shadowOpacity = 0.9
            runner.shadowOffset = .zero
            runner.masksToBounds = false
            layer?.addSublayer(runner)
            runnerLayer = runner

            let startAnim = CABasicAnimation(keyPath: "strokeStart")
            startAnim.fromValue = 0.0
            startAnim.toValue   = 1.0

            let endAnim = CABasicAnimation(keyPath: "strokeEnd")
            endAnim.fromValue = 0.22
            endAnim.toValue   = 1.22       // clamps at 1; brief gap is acceptable

            let group = CAAnimationGroup()
            group.animations  = [startAnim, endAnim]
            group.duration    = 1.1
            group.repeatCount = .infinity
            group.timingFunction = CAMediaTimingFunction(name: .linear)
            runner.add(group, forKey: "runner")

        case .done:
            baseStroke.strokeColor = NSColor.white.cgColor
            baseStroke.lineWidth = 1.5
            glowStroke.lineWidth = 4
            glowStroke.shadowRadius = 14
            glowStroke.opacity = 1.0
            // Flash then extinguish
            let flash = CABasicAnimation(keyPath: "opacity")
            flash.fromValue = 1.0
            flash.toValue   = 0.0
            flash.duration  = 0.5
            flash.fillMode  = .forwards
            flash.isRemovedOnCompletion = false
            glowStroke.add(flash, forKey: "flash")
        }
    }

    // Accept the first click even when window is not key, so the tap isn't eaten
    // by AppKit just to activate the window (which can never become key anyway).
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        onTap?()
    }

    override func resetCursorRects() {
        addCursorRect(bounds.insetBy(dx: pad, dy: pad), cursor: .pointingHand)
    }
}

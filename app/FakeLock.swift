// Fake lock screen: a full-screen cover that looks like the macOS lock screen.
// The Mac is NOT locked underneath — apps, Claude, downloads and remote control
// keep running as an unlocked session — but someone who opens the lid sees a
// lock screen and needs your login password to get past it.
//
// It's a privacy cover, not real security: anyone who can SSH in, or who
// holds the power button, gets past it. If the password can't be checked
// (no OpenDirectory record), it refuses to appear so it can't lock you out.
import AppKit
import IOKit
import OpenDirectory
import SwiftUI

@MainActor
final class FakeLock {
    static let shared = FakeLock()
    nonisolated static let enabledKey = "fakeLock"

    /// Set by the menu bar app; the cover only arms itself during a LidWake session.
    var sessionActive = false
    private var windows: [NSWindow] = []
    private var lidWasClosed = false
    private var timer: Timer?
    private var started = false
    private var keyMonitor: Any?
    private var escapeTimer: Timer?

    /// Owner's way out without the password: hold Control-Option-Shift-Command-L for 2 seconds.
    /// Cmd-Q and every other Command shortcut are swallowed while covered.
    static let escapeKeyCode: UInt16 = 37   // L
    static let escapeModifiers: NSEvent.ModifierFlags = [.control, .option, .shift, .command]
    static let escapeHold: TimeInterval = 2

    private var armed: Bool { sessionActive && UserDefaults.standard.bool(forKey: Self.enabledKey) }
    var isShowing: Bool { !windows.isEmpty }

    func start() {
        guard !started else { return }
        started = true
        lidWasClosed = Self.lidClosed() ?? false
        // The lid is polled because a closed-lid Mac kept awake by `disablesleep`
        // doesn't post a wake notification when the lid is opened again.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in FakeLock.shared.tick() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in if FakeLock.shared.armed { FakeLock.shared.show() } }
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
            // A display was added or removed while covered: rebuild so every screen stays covered.
            Task { @MainActor in
                guard FakeLock.shared.isShowing else { return }
                FakeLock.shared.removeWindows()
                FakeLock.shared.show()
            }
        }
    }

    private func tick() {
        if let closed = Self.lidClosed() {
            if lidWasClosed && !closed && armed { show() }
            lidWasClosed = closed
        }
        // Stay in front if something managed to take focus.
        if isShowing && !NSApp.isActive {
            NSApp.activate(ignoringOtherApps: true)
            windows.first?.makeKeyAndOrderFront(nil)
        }
    }

    func show() {
        guard !isShowing else { return }
        guard let record = Self.userRecord() else {
            NSSound.beep()   // can't verify a password, so never cover the screen
            return
        }
        let photo = Self.photo(of: record)
        let shieldLevel = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        NSApp.activate(ignoringOtherApps: true)
        for (i, screen) in NSScreen.screens.enumerated() {
            let w = LockWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            w.setFrame(screen.frame, display: false)
            w.level = shieldLevel
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            w.isReleasedWhenClosed = false
            w.backgroundColor = .black
            w.hasShadow = false
            w.contentView = NSHostingView(rootView: LockView(
                wallpaper: NSWorkspace.shared.desktopImageURL(for: screen),
                showsPrompt: i == 0,   // screens[0] is the one with the menu bar
                photo: photo,
                onUnlock: { FakeLock.shared.hide() }))
            w.orderFrontRegardless()
            windows.append(w)
        }
        // Block Cmd-Tab, Force Quit, the Dock, the menu bar and log-out shortcuts while covered.
        NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableAppleMenu, .disableProcessSwitching,
                                     .disableForceQuit, .disableSessionTermination, .disableHideApplication]
        if keyMonitor == nil {
            // Local monitors run on the main thread; NSEvent just isn't marked Sendable.
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
                nonisolated(unsafe) let event = event
                nonisolated(unsafe) var out: NSEvent?
                MainActor.assumeIsolated { out = FakeLock.shared.filter(event) }
                return out
            }
        }
        windows.first?.makeKeyAndOrderFront(nil)
    }

    func hide() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        cancelEscape()
        removeWindows()
        NSApp.presentationOptions = []
        NSApp.hide(nil)   // hand focus back to whatever app was in front
    }

    /// Runs before menu key equivalents, so Cmd-Q, Cmd-W, Cmd-H, Cmd-, etc. never reach the app.
    private func filter(_ event: NSEvent) -> NSEvent? {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .intersection([.control, .option, .shift, .command])
        switch event.type {
        case .keyDown:
            if event.keyCode == Self.escapeKeyCode && mods == Self.escapeModifiers {
                if escapeTimer == nil {
                    escapeTimer = Timer.scheduledTimer(withTimeInterval: Self.escapeHold, repeats: false) { _ in
                        Task { @MainActor in FakeLock.shared.hide() }
                    }
                }
                return nil
            }
            guard mods.contains(.command) else { return event }
            // Editing shortcuts still work in the password field; everything else is eaten.
            let editing: Set<String> = ["a", "c", "v", "x", "z"]
            if mods == .command, let c = event.charactersIgnoringModifiers?.lowercased(), editing.contains(c) {
                return event
            }
            return nil
        case .keyUp:
            if event.keyCode == Self.escapeKeyCode { cancelEscape() }
            return event
        default:   // .flagsChanged: letting go of any modifier cancels the hold
            if mods != Self.escapeModifiers { cancelEscape() }
            return event
        }
    }

    private func cancelEscape() {
        escapeTimer?.invalidate()
        escapeTimer = nil
    }

    private func removeWindows() {
        windows.forEach { $0.orderOut(nil) }
        windows = []
    }

    // MARK: - System queries

    /// true when the lid is closed, nil on Macs without a lid.
    static func lidClosed() -> Bool? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        let v = IORegistryEntryCreateCFProperty(svc, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return v?.takeRetainedValue() as? Bool
    }

    nonisolated static func userRecord() -> ODRecord? {
        guard let node = try? ODNode(session: ODSession.default(), type: ODNodeType(kODNodeTypeAuthentication)) else { return nil }
        return try? node.record(withRecordType: kODRecordTypeUsers, name: NSUserName(), attributes: nil)
    }

    /// Checks the macOS login password locally. Nothing is stored or sent anywhere.
    nonisolated static func verify(_ password: String) -> Bool {
        guard let record = userRecord() else { return false }
        return (try? record.verifyPassword(password)) != nil
    }

    static func photo(of record: ODRecord) -> NSImage? {
        guard let values = try? record.values(forAttribute: kODAttributeTypeJPEGPhoto),
              let data = values.first as? Data else { return nil }
        return NSImage(data: data)
    }
}

/// Borderless windows can't take keyboard input unless they say so.
final class LockWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct LockView: View {
    let wallpaper: URL?
    let showsPrompt: Bool
    let photo: NSImage?
    let onUnlock: () -> Void

    @State private var password = ""
    @State private var checking = false
    @State private var hint = ""
    @State private var shake: CGFloat = 0
    @FocusState private var focused: Bool

    var body: some View {
        ZStack {
            background
            VStack(spacing: 0) {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    VStack(spacing: 0) {
                        Text(ctx.date, format: .dateTime.weekday(.wide).month(.wide).day())
                            .font(.system(size: 22, weight: .semibold))
                        Text(ctx.date, format: .dateTime.hour().minute())
                            .font(.system(size: 96, weight: .bold))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .shadow(color: .black.opacity(0.2), radius: 8)
                }
                .padding(.top, 70)
                Spacer()
                if showsPrompt { prompt.padding(.bottom, 90) }
            }
        }
        .ignoresSafeArea()
        .onAppear { focused = true }
    }

    private var background: some View {
        GeometryReader { geo in
            Group {
                if let wallpaper, let image = NSImage(contentsOf: wallpaper) {
                    Image(nsImage: image).resizable().scaledToFill().blur(radius: 24)
                } else {
                    LinearGradient(colors: [Color(white: 0.25), Color(white: 0.08)], startPoint: .top, endPoint: .bottom)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            .overlay(Color.black.opacity(0.2))
        }
    }

    private var prompt: some View {
        VStack(spacing: 10) {
            Group {
                if let photo {
                    Image(nsImage: photo).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.crop.circle.fill").resizable().foregroundStyle(.white.opacity(0.85))
                }
            }
            .frame(width: 64, height: 64)
            .clipShape(Circle())

            Text(NSFullUserName()).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)

            SecureField("Enter Password", text: $password)
                .textFieldStyle(.plain)
                .foregroundStyle(.white)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .frame(width: 190)
                .background(.white.opacity(0.22), in: Capsule())
                .focused($focused)
                .disabled(checking)
                .onSubmit(submit)
                .offset(x: shake)

            Text(hint.isEmpty ? " " : hint)
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.8))
        }
    }

    private func submit() {
        guard !password.isEmpty, !checking else { return }
        checking = true
        let attempt = password
        Task.detached {
            let ok = FakeLock.verify(attempt)
            await MainActor.run {
                checking = false
                password = ""
                if ok {
                    hint = ""
                    onUnlock()
                } else {
                    hint = "Incorrect password"
                    shakeField()
                    focused = true
                }
            }
        }
    }

    private func shakeField() {
        for (i, x) in [-14.0, 14, -10, 10, -5, 0].enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.05) {
                withAnimation(.linear(duration: 0.05)) { shake = x }
            }
        }
    }
}

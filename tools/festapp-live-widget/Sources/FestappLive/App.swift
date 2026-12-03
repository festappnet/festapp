import AppKit
import Combine
import FestappLiveCore
import Network
import SwiftUI

@main
struct FestappLiveApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = LiveAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class LiveAppDelegate: NSObject, NSApplicationDelegate {
    private var model: LiveModel!
    private var panel: NSPanel!
    private var settingsWindow: NSWindow?
    private var statusItem: NSStatusItem!
    private var celebrationWindow: NSPanel?
    private var celebrationID: UUID?
    private let network = NWPathMonitor()
    private var networkAvailable: Bool?
    private var observers: Set<AnyCancellable> = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let smokePath = smokeTestDirectory
        let preferences = smokePath.map { _ in UserDefaults(suiteName: "net.festapp.live-widget.smoke")! } ?? .standard
        model = LiveModel(settings: preferences)
        if smokePath != nil { model.celebrationDisplayID = "" }
        model.celebrationDisplays = CelebrationDisplay.connected
        makeStatusMenu()
        showWidget()
        model.$celebration.sink { [weak self] value in self?.showCelebration(value) }.store(in: &observers)
        model.$fullScreenCelebrations.sink { [weak self] enabled in
            if !enabled { self?.hideCelebration() }
        }.store(in: &observers)
        model.$celebrationDisplayID.removeDuplicates().sink { [weak self] id in
            guard let self else { return }
            showCelebration(model.celebration, selectedID: id)
        }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
            .sink { [weak self] _ in self?.displayConfigurationChanged() }.store(in: &observers)
        NotificationCenter.default.publisher(for: NSWindow.didChangeScreenNotification, object: panel)
            .sink { [weak self] _ in
                guard let self, model.celebrationDisplayID.isEmpty else { return }
                showCelebration(model.celebration)
            }.store(in: &observers)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.model.refresh() }.store(in: &observers)
        if let smokePath { Task { await runSmokeTest(output: smokePath) } }
        else {
            network.pathUpdateHandler = { [weak self] path in
                let available = path.status == .satisfied
                Task { @MainActor in
                    guard let self else { return }
                    if let previous = self.networkAvailable, previous != available { self.model.refresh() }
                    self.networkAvailable = available
                }
            }
            network.start(queue: .main)
            model.restoreAccount()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWidget()
        return true
    }

    private func makeStatusMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let icon = Bundle.main.url(forResource: "PortalIcon", withExtension: "png").flatMap(NSImage.init(contentsOf:))
        icon?.size = NSSize(width: 17, height: 17)
        icon?.accessibilityDescription = "Festapp Live"
        statusItem.button?.image = icon
        let menu = NSMenu()
        menu.addItem(withTitle: "Zobrazit widget", action: #selector(showWidget), keyEquivalent: "")
        menu.addItem(withTitle: "Nastavení…", action: #selector(showSettings), keyEquivalent: ",")
        menu.addItem(withTitle: "Spravovat přístup…", action: #selector(manageAccess), keyEquivalent: "")
        menu.addItem(.separator())
        let quit = menu.addItem(withTitle: "Ukončit Festapp Live", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) { item.target = self }
        statusItem.menu = menu
        model.$count.combineLatest(model.$checkoutCount, model.$status).sink { [weak self] roster, checkout, state in
            self?.statusItem.button?.title = (state == .live || state == .stale) ? (checkout ?? roster).map { " \($0)" } ?? "" : ""
        }.store(in: &observers)
    }

    @objc private func showWidget() {
        if panel == nil {
            let size = NSSize(width: LiveCard.width, height: LiveCard.height(showCapacity: model.showCapacity, status: model.status))
            let frame = model.celebrationDisplays.first?.widgetPosition(for: size) ?? NSRect(origin: .zero, size: size)
            panel = WidgetPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "Festapp Live"
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.hidesOnDeactivate = false
            panel.isMovableByWindowBackground = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            let hosting = NSHostingView(rootView: liveCard())
            // The panel owns its compact and expanded sizes.
            hosting.sizingOptions = []
            hosting.autoresizingMask = [.width, .height]
            hosting.frame = NSRect(origin: .zero, size: size)
            panel.contentView = hosting
            panel.setFrameAutosaveName("FestappLiveWidget")
            model.$alwaysOnTop.sink { [weak self] in self?.panel.level = $0 ? .floating : .normal }.store(in: &observers)
            model.$showCapacity.combineLatest(model.$status)
                .map { LiveCard.height(showCapacity: $0, status: $1) }
                .removeDuplicates()
                .dropFirst()
                .receive(on: RunLoop.main)
                .sink { [weak self] height in
                    guard let self, panel.frame.height != height else { return }
                    var frame = panel.frame
                    frame.origin.y = frame.maxY - height
                    frame.size.height = height
                    panel.setFrame(frame, display: true)
                }.store(in: &observers)
        }
        keepWidgetReachable()
        panel.orderFrontRegardless()
    }

    private func displayConfigurationChanged() {
        model.celebrationDisplays = CelebrationDisplay.connected
        keepWidgetReachable()
        showCelebration(model.celebration)
    }

    private func keepWidgetReachable() {
        let frame = panel.frame
        let displays = model.celebrationDisplays
        guard !displays.contains(where: {
            let overlap = $0.visibleFrame.intersection(frame)
            return overlap.width >= min(120, frame.width) && overlap.height >= min(64, frame.height)
        }), let primary = displays.first else { return }
        panel.setFrame(primary.widgetPosition(for: frame.size), display: true)
    }

    private func liveCard() -> LiveCard {
        LiveCard(model: model, openSettings: showSettings, hideWindow: hideWidget)
    }

    private func showCelebration(_ celebration: LiveModel.Celebration?, selectedID: String? = nil) {
        guard model.fullScreenCelebrations, let celebration,
              let display = CelebrationDisplay.target(in: model.celebrationDisplays,
                  selectedID: selectedID ?? model.celebrationDisplayID, widgetFrame: panel.frame) else {
            hideCelebration()
            return
        }
        if celebration.id == celebrationID, let overlay = celebrationWindow {
            if overlay.frame != display.frame { overlay.setFrame(display.frame, display: true) }
            return
        }
        hideCelebration()
        celebrationID = celebration.id
        let overlay = NSPanel(contentRect: display.frame, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        overlay.contentView = NSHostingView(rootView: FullScreenCelebration(model: model))
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.ignoresMouseEvents = true
        overlay.hidesOnDeactivate = false
        overlay.level = .screenSaver
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        celebrationWindow = overlay
        overlay.orderFrontRegardless()
    }

    private func hideCelebration() {
        celebrationWindow?.orderOut(nil)
        celebrationWindow = nil
        celebrationID = nil
    }

    @objc private func manageAccess() { NSWorkspace.shared.open(WidgetAuthorization.managementURL) }

    private func hideWidget() { panel.orderOut(nil) }

    @objc private func showSettings() {
        prepareSettingsWindow()
        NSApp.activate()
        if settingsWindow?.isMiniaturized == true { settingsWindow?.deminiaturize(nil) }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func prepareSettingsWindow() {
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: LiveSettings(model: model)))
            window.title = "Nastavení Festapp Live"
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.isReleasedWhenClosed = false
            window.contentMinSize = NSSize(width: 416, height: 320)
            let availableHeight = NSScreen.main?.visibleFrame.height ?? 640
            window.setContentSize(NSSize(width: 448, height: min(510, availableHeight - 60)))
            window.center()
            settingsWindow = window
        }
    }

    private var smokeTestDirectory: URL? {
        let args = CommandLine.arguments
        guard let index = args.firstIndex(of: "--smoke-test"), args.indices.contains(index + 1) else { return nil }
        return URL(fileURLWithPath: args[index + 1], isDirectory: true)
    }

    private func runSmokeTest(output: URL) async {
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try await Task.sleep(for: .milliseconds(200))
            try verify(model.status == .disconnected && model.selectedOccasion == nil)
            try verify(panel.frame.height == LiveCard.height(showCapacity: model.showCapacity, status: .disconnected))
            try capture(panel, to: output.appendingPathComponent("propojit-s-akci.png"))
            model.startDemo()
            try await Task.sleep(for: .milliseconds(150))
            model.fullScreenCelebrations = false
            model.nameStyle = .hidden
            model.showCapacity = true
            model.showFreePlaces = false
            try verify(panel.isVisible && model.count == 24 && model.celebration == nil && model.nameStyle == .hidden)
            try verify(model.selectedForm?.capacity?.limit == 40 && model.selectedForm?.capacity?.remainingPublic == 15)
            model.setTarget(34)
            try verify(model.effectiveTarget == 34)
            try verify(PortalBrand.logo != nil && statusItem.button?.image != nil)
            try capture(panel, to: output.appendingPathComponent("widget.png"))
            model.showCapacity = false
            try await Task.sleep(for: .milliseconds(120))
            try verify(panel.frame.height == LiveCard.height(showCapacity: false, status: .demo))
            try capture(panel, to: output.appendingPathComponent("bez-kapacity.png"))
            model.showCapacity = true
            model.showFreePlaces = true
            try await Task.sleep(for: .milliseconds(120))
            try verify(panel.frame.height == LiveCard.height(showCapacity: true, status: .demo))
            try capture(panel, to: output.appendingPathComponent("volna-mista.png"))
            model.showFreePlaces = false
            prepareSettingsWindow()
            settingsWindow?.orderFrontRegardless()
            try await Task.sleep(for: .milliseconds(200))
            if let settingsWindow {
                try verify(settingsWindow.styleMask.contains(.miniaturizable))
                settingsWindow.miniaturize(nil)
                try await Task.sleep(for: .milliseconds(500))
                try verify(settingsWindow.isMiniaturized)
                showSettings()
                try await Task.sleep(for: .milliseconds(350))
                try verify(!settingsWindow.isMiniaturized && settingsWindow.isVisible)
                try capture(settingsWindow, to: output.appendingPathComponent("pripojeni.png"))
                settingsWindow.orderOut(nil)
            }
            model.addDemoParticipant()
            try verify(model.count == 25 && model.celebration?.name == nil && model.celebration?.product == nil)
            try verify(model.celebration?.headline == "Byl přihlášen nový účastník")
            try await Task.sleep(for: .milliseconds(350))
            try capture(panel, to: output.appendingPathComponent("celebration.png"))
            hideWidget()
            try verify(!panel.isVisible)
            showWidget()
            try verify(panel.isVisible)
            model.alwaysOnTop = false
            try verify(panel.level == .normal)
            model.alwaysOnTop = true
            try verify(panel.level == .floating)
            model.startDemo()
            model.demoHasTickets = true
            model.chooseExtraProduct(1)
            model.nameStyle = .givenName
            model.fullScreenCelebrations = true
            model.showCelebrationNote = true
            model.celebrationNote = "Těšíme se na vás!"
            model.addDemoParticipant()
            let first = model.celebration?.id
            model.addDemoParticipant()
            try verify(model.count == 26 && first != nil && model.celebration?.id == first)
            try verify(model.visibleCountTitle == "Objednané vstupenky")
            try verify(model.celebration?.product == "Bezplatný workshop")
            try verify(model.celebration?.name == "Eliška")
            try verify(model.celebration?.headline == "Byla objednána nová vstupenka")
            try await Task.sleep(for: .milliseconds(700))
            guard let overlay = celebrationWindow else { throw NSError(domain: "FestappLiveSmoke", code: 3) }
            let automaticDisplay = CelebrationDisplay.target(in: model.celebrationDisplays, selectedID: "", widgetFrame: panel.frame)
            try verify(overlay.ignoresMouseEvents && overlay.isVisible && overlay.frame == automaticDisplay?.frame)
            if let secondary = model.celebrationDisplays.first(where: { $0.frame != automaticDisplay?.frame }) {
                let widgetFrame = panel.frame
                model.celebrationDisplayID = secondary.id
                try verify(overlay.frame == secondary.frame && panel.frame == widgetFrame)
                try verify(model.celebration?.id == first)
                model.celebrationDisplayID = ""
                try verify(overlay.frame == automaticDisplay?.frame)
                FileHandle.standardOutput.write(Data("Native fullscreen routing to a second display passed.\n".utf8))
            }
            try capture(overlay, to: output.appendingPathComponent("oslava-cela-obrazovka.png"))
            try await Task.sleep(for: .seconds(4))
            try verify(overlay.isVisible && model.celebration?.id == first)
            try capture(overlay, to: output.appendingPathComponent("oslava-extra-produkt.png"))
            let deadline = SuspendingClock.now.advanced(by: .seconds(3))
            while model.celebration?.id == first && SuspendingClock.now < deadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try verify(!overlay.isVisible && celebrationWindow?.isVisible == true)
            try verify(model.celebration?.name == "Matěj")
            try await Task.sleep(for: .milliseconds(700))
            if let second = celebrationWindow {
                try capture(second, to: output.appendingPathComponent("druha-oslava.png"))
            }
            model.celebrationDisplayID = "unavailable-test-display"
            try verify(celebrationWindow == nil && model.nameStyle == .givenName && model.celebration?.name == "Matěj")
            model.celebrationDisplayID = ""
            try verify(celebrationWindow?.frame == automaticDisplay?.frame)
            model.showCelebrationNote = false
            try verify(model.visibleCelebrationNote == nil)
            model.fullScreenCelebrations = false
            try verify(celebrationWindow == nil)
            try await verifyBrowserCallback()
            let store = ConnectionStore(service: "net.festapp.live-widget.smoke.\(UUID())")
            let credential = SavedConnection(eventID: 42, refreshToken: "synthetic-test-credential")
            try store.write(credential)
            let cached = try store.read()
            try store.clear()
            let cleared = try store.read()
            try verify(cached == credential && cleared == nil)
            FileHandle.standardOutput.write(Data("Native window, capacity, free product demo, full-screen overlay, loopback and Keychain passed.\n".utf8))
            NSApp.terminate(nil)
        } catch {
            FileHandle.standardError.write(Data("Widget smoke test failed: \(error)\n".utf8))
            exit(1)
        }
    }

    private func verifyBrowserCallback() async throws {
        let attempt = WidgetAuthorization()
        let callback = try await authorizeInBrowser(attempt, timeoutSeconds: 5) { url in
            guard let request = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  let redirect = request.queryItems?.first(where: { $0.name == "redirect_uri" })?.value,
                  var callback = URLComponents(string: redirect) else { return false }
            Task {
                callback.queryItems = [
                    .init(name: "state", value: "wrong-state"),
                    .init(name: "iss", value: WidgetAuthorization.issuer.absoluteString),
                    .init(name: "code", value: "fixture-code"),
                ]
                guard let (_, rejected) = try? await URLSession.shared.data(from: callback.url!),
                      (rejected as? HTTPURLResponse)?.statusCode == 400 else { return }
                callback.queryItems?[0].value = attempt.state
                _ = try? await URLSession.shared.data(from: callback.url!)
            }
            return true
        }
        try verify(callback.code == "fixture-code" && callback.redirect.host == "127.0.0.1")
    }

    private func verify(_ condition: @autoclosure () -> Bool, line: UInt = #line) throws {
        if !condition() {
            throw NSError(domain: "FestappLiveSmoke", code: Int(line))
        }
    }

    private func capture(_ window: NSWindow, to path: URL) throws {
        guard let view = window.contentView,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw NSError(domain: "FestappLiveSmoke", code: 1)
        }
        view.layoutSubtreeIfNeeded()
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "FestappLiveSmoke", code: 2)
        }
        try png.write(to: path)
    }
}

private final class WidgetPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

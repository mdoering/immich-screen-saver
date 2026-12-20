import AppKit
import ScreenSaver
import SwiftUI

// Throwaway host probe: records what works inside legacyScreenSaver.

private let moduleName = "io.github.mdoering.ImmichScreenSaver.Probe"
private let logLock = NSLock()

private var logURL: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("probe.log")
}

private func logLine(_ message: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) [pid \(ProcessInfo.processInfo.processIdentifier)] \(message)\n"
    logLock.lock()
    defer { logLock.unlock() }
    let url = logURL
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
    } else {
        try? Data(line.utf8).write(to: url)
    }
}

private func keychainRoundTrip(dataProtection: Bool) -> String {
    var base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: moduleName,
        kSecAttrAccount as String: dataProtection ? "probe-dp" : "probe",
    ]
    if dataProtection { base[kSecUseDataProtectionKeychain as String] = true }
    SecItemDelete(base as CFDictionary)
    var add = base
    add[kSecValueData as String] = Data("secret".utf8)
    let addStatus = SecItemAdd(add as CFDictionary, nil)
    var query = base
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var item: CFTypeRef?
    let copyStatus = SecItemCopyMatching(query as CFDictionary, &item)
    let value = (item as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? "nil"
    SecItemDelete(base as CFDictionary)
    return "keychain(\(dataProtection ? "dataProtection" : "default")) add=\(addStatus) copy=\(copyStatus) value=\(value)"
}

private struct OptionsView: View {
    @State var text: String
    let done: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Probe URLs, one per line")
            TextEditor(text: $text)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 140)
            HStack {
                Spacer()
                Button("Done") { done(text) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 560, height: 260)
    }
}

@objc(ProbeView)
final class ProbeView: ScreenSaverView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private var lines: [String] = []
    private var probeTask: Task<Void, Never>?

    private var defaults: ScreenSaverDefaults? { ScreenSaverDefaults(forModuleWithName: moduleName) }

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        setUp()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setUp()
    }

    private func setUp() {
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        label.font = .monospacedSystemFont(ofSize: isPreview ? 6 : 13, weight: .regular)
        label.textColor = .white
        label.frame = bounds.insetBy(dx: 12, dy: 12)
        label.autoresizingMask = [.width, .height]
        label.maximumNumberOfLines = 0
        addSubview(label)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(willStop(_:)),
            name: NSNotification.Name("com.apple.screensaver.willstop"), object: nil)
        logLine("init isPreview=\(isPreview) frame=\(frame)")
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        logLine("deinit")
    }

    @objc private func willStop(_ note: Notification) {
        logLine("notification willstop")
    }

    private func emit(_ text: String) {
        logLine(text)
        lines.append(text)
        label.stringValue = lines.joined(separator: "\n")
    }

    override func startAnimation() {
        super.startAnimation()
        logLine("startAnimation isPreview=\(isPreview)")
        lines = []
        emit("pid \(ProcessInfo.processInfo.processIdentifier)  isPreview=\(isPreview)")
        emit("log: \(logURL.path)")
        emit(keychainRoundTrip(dataProtection: false))
        emit(keychainRoundTrip(dataProtection: true))

        let raw = defaults?.string(forKey: "urls") ?? ""
        let urls = raw.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if urls.isEmpty { emit("no URLs configured; open Options and paste some") }
        probeTask?.cancel()
        probeTask = Task { [weak self] in
            for string in urls {
                let outcome = await Self.probe(string)
                if Task.isCancelled { return }
                self?.emit(outcome)
            }
        }
    }

    override func stopAnimation() {
        super.stopAnimation()
        logLine("stopAnimation")
        probeTask?.cancel()
    }

    override func animateOneFrame() {}

    private static func probe(_ string: String) async -> String {
        guard let url = URL(string: string) else { return "\(string)  ->  invalid URL" }
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        let start = ContinuousClock.now
        let outcome: String
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            outcome = "HTTP \((response as? HTTPURLResponse)?.statusCode ?? -1)"
        } catch {
            let e = error as NSError
            outcome = "ERROR \(e.domain) \(e.code) \(e.localizedDescription)"
        }
        let elapsed = (ContinuousClock.now - start).components
        let ms = elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000
        return "\(string)  ->  \(outcome)  (\(ms) ms)"
    }

    override var hasConfigureSheet: Bool { true }

    override var configureSheet: NSWindow? {
        logLine("configureSheet called")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 260),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let current = defaults?.string(forKey: "urls") ?? ""
        window.contentView = NSHostingView(rootView: OptionsView(text: current) { [weak window] text in
            let d = ScreenSaverDefaults(forModuleWithName: moduleName)
            d?.set(text, forKey: "urls")
            d?.synchronize()
            logLine("options saved (\(text.count) chars)")
            guard let window else { return }
            if let parent = window.sheetParent {
                parent.endSheet(window)
            }
            window.orderOut(nil)
        })
        return window
    }
}

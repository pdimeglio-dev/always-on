// Always On: a menu bar switch for always-on.sh.
// The app never changes a setting itself: it runs the bundled script (as the user
// for Homebrew, as admin through the standard password box for the rest) and
// reads the real state back from the system every time the menu opens.

import AppKit
import ServiceManagement

// MARK: - Running commands without ever blocking the menu bar

struct RunResult {
    let output: String
    let status: Int32
    let timedOut: Bool
}

final class Box<T>: @unchecked Sendable { var value: T; init(_ v: T) { value = v } }

/// Runs a command, kills it after `timeout` seconds. Call off the main thread.
func run(_ executable: String, _ args: [String], timeout: TimeInterval) -> RunResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.standardInput = FileHandle.nullDevice
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe

    let finished = DispatchSemaphore(value: 0)
    process.terminationHandler = { _ in finished.signal() }
    do { try process.run() } catch {
        return RunResult(output: "could not start \(executable): \(error.localizedDescription)", status: -1, timedOut: false)
    }

    let data = Box(Data())
    let read = DispatchGroup()
    read.enter()
    DispatchQueue.global().async {
        data.value = pipe.fileHandleForReading.readDataToEndOfFile()
        read.leave()
    }

    var timedOut = false
    if finished.wait(timeout: .now() + timeout) == .timedOut {
        timedOut = true
        process.terminate()
        _ = finished.wait(timeout: .now() + 3)
    }
    _ = read.wait(timeout: .now() + 3)
    let text = String(decoding: data.value, as: UTF8.self)
    return RunResult(output: text, status: process.isRunning ? -1 : process.terminationStatus, timedOut: timedOut)
}

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// MARK: - State, read from the system

struct PowerState {
    var sleep: Int?         // AC sleep minutes, 0 = never
    var display: Int?       // AC display sleep minutes
    var hasTool = false     // bclm installed
    var limit: Int?         // charge limit %
    var persisted = false   // bclm startup file present and pointing to a real bclm
    var startupStale = false // startup file points to a bclm that no longer exists
    var battery = ""

    var awake: Bool { sleep == 0 }
    var limited: Bool { (limit ?? 100) < 100 }
    var isOn: Bool { awake && limited && persisted }
    var isOff: Bool { !awake && !limited && !persisted && !startupStale }

    static func parse(_ text: String) -> PowerState {
        var s = PowerState()
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "sleep": s.sleep = Int(parts[1])
            case "display": s.display = Int(parts[1])
            case "bclm": s.hasTool = parts[1] == "1"
            case "limit": s.limit = Int(parts[1].trimmingCharacters(in: .whitespaces))
            case "persisted": s.persisted = parts[1] == "1"
            case "startup": s.startupStale = parts[1] == "stale"
            case "battery": s.battery = parts[1]
            default: break
            }
        }
        return s
    }
}

struct StepResult {
    let name: String
    let status: String   // OK, FAIL, SKIP
    let message: String

    static func parse(_ text: String) -> [StepResult] {
        text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }).compactMap { line in
            let parts = line.split(separator: " ", maxSplits: 3).map(String.init)
            guard parts.count >= 3, parts[0] == "RESULT" else { return nil }
            return StepResult(name: parts[1], status: parts[2], message: parts.count > 3 ? parts[3] : "")
        }
    }

    var label: String {
        let what = ["tool": "Battery tool", "awake": "Stay awake", "limit": "Battery limit", "persist": "Keep limit after restart"][name] ?? name
        return message.isEmpty ? what : "\(what): \(message)"
    }
}

// MARK: - App

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var state = PowerState()
    var busy = false
    var lastRun: (time: Date, action: String, results: [StepResult], note: String?)?
    var timer: Timer?

    let script = Bundle.main.path(forResource: "always-on", ofType: "sh") ?? ""
    let logPath = NSHomeDirectory() + "/Library/Logs/AlwaysOn.log"
    let launchAgent = NSHomeDirectory() + "/Library/LaunchAgents/dev.dimeglio.alwayson.plist"

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Create the log as the user, so admin runs append to their file. Never
        // overwrite it: createFile on an existing file empties it.
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil, attributes: nil)
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        render()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.refresh() }
    }

    // Read the truth every time the menu opens.
    func menuWillOpen(_ menu: NSMenu) { refresh() }

    func refresh() {
        let script = self.script
        DispatchQueue.global().async {
            let r = run("/bin/zsh", [script, "status", "--machine"], timeout: 15)
            let s = PowerState.parse(r.output)
            DispatchQueue.main.async {
                if !r.timedOut && r.status == 0 { self.state = s }
                self.render()
            }
        }
    }

    // MARK: Turning on and off

    @objc func turnOn() { perform("on") }
    @objc func turnOff() { perform("off") }

    func perform(_ action: String) {
        guard !busy else { return }
        busy = true
        render()
        let needsTool = action == "on" && !state.hasTool
        let script = self.script, logPath = self.logPath

        DispatchQueue.global().async {
            var results: [StepResult] = []
            var note: String?

            // Homebrew refuses to run as admin, so install the tool first, as the user.
            if needsTool {
                let r = run("/bin/zsh", [script, "install-tool", "--log", logPath], timeout: 330)
                results += StepResult.parse(r.output)
                if r.timedOut { results.append(StepResult(name: "tool", status: "FAIL", message: "timed out")) }
            }

            // One password box for all the admin steps.
            let command = "/bin/zsh \(shellQuote(script)) \(action) --log \(shellQuote(logPath))"
            let r = run("/usr/bin/osascript", [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with prompt \"Always On needs your password to change sleep and battery settings.\" with administrator privileges without altering line endings",
                "-e", "end run",
                command,
            ], timeout: 600)

            if r.output.contains("-128") || r.output.localizedCaseInsensitiveContains("User canceled") {
                note = "Cancelled, nothing changed"
            } else if r.timedOut {
                note = "Timed out waiting for the password"
            } else {
                let steps = StepResult.parse(r.output)
                if steps.isEmpty {
                    let first = r.output.split(separator: "\n").first.map(String.init) ?? "exit \(r.status)"
                    note = "Could not run: \(first)"
                }
                results += steps
            }

            DispatchQueue.main.async {
                self.lastRun = (Date(), action, results, note)
                self.busy = false
                self.refresh()
            }
        }
    }

    // MARK: Open at login

    var opensAtLogin: Bool {
        SMAppService.mainApp.status == .enabled || FileManager.default.fileExists(atPath: launchAgent)
    }

    @objc func toggleLogin() {
        if opensAtLogin {
            try? SMAppService.mainApp.unregister()
            try? FileManager.default.removeItem(atPath: launchAgent)
        } else {
            do {
                try SMAppService.mainApp.register()
            } catch {
                // Fallback: a plain LaunchAgent that opens the app once at login.
                let plist: [String: Any] = [
                    "Label": "dev.dimeglio.alwayson",
                    "ProgramArguments": ["/usr/bin/open", "-a", Bundle.main.bundlePath],
                    "RunAtLoad": true,
                ]
                let dir = (launchAgent as NSString).deletingLastPathComponent
                try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
                (plist as NSDictionary).write(toFile: launchAgent, atomically: true)
            }
        }
        render()
    }

    @objc func openLog() { NSWorkspace.shared.open(URL(fileURLWithPath: logPath)) }
    @objc func quit() { NSApp.terminate(nil) }

    // MARK: Drawing the icon and menu

    func render() {
        let symbol: String
        var title = ""
        if busy { symbol = "hourglass" }
        else if state.isOn { symbol = "cup.and.saucer.fill" }
        else if state.isOff { symbol = "cup.and.saucer" }
        else { symbol = "cup.and.saucer.fill"; title = "!" }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Always On")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.title = title
        statusItem.button?.imagePosition = .imageLeading

        menu.removeAllItems()
        let headline = busy ? "Always On: working…" : state.isOn ? "Always On: On" : state.isOff ? "Always On: Off" : "Always On: partly on"
        add(headline, bold: true)

        if let sleep = state.sleep {
            if sleep == 0 {
                let screen = state.display.map { $0 == 0 ? "screen never turns off" : "screen off after \($0) min" } ?? ""
                add("✓ Awake on charger, \(screen)")
            } else {
                add("Sleeps on charger after \(sleep) min")
            }
        }
        if !state.hasTool {
            add("Battery tool not installed")
        } else if let limit = state.limit {
            if limit < 100 {
                add(state.persisted ? "✓ Battery limit \(limit)%, kept after restart" : "Battery limit \(limit)%, not kept after restart")
            } else {
                add(state.persisted ? "Charges to 100% (startup item still there)" : "Charges to 100%")
            }
        }
        if state.startupStale { add("✗ Startup file points to a missing bclm: Turn On to fix") }
        if !state.battery.isEmpty { add("Battery: \(state.battery)") }

        menu.addItem(.separator())
        if !state.isOn { add("Turn On", action: #selector(turnOn), enabled: !busy) }
        if !state.isOff { add("Turn Off", action: #selector(turnOff), enabled: !busy) }

        if let last = lastRun {
            let time = DateFormatter.localizedString(from: last.time, dateStyle: .none, timeStyle: .short)
            let failed = last.results.filter { $0.status == "FAIL" }
            let summary = last.note ?? (failed.isEmpty ? "all steps OK" : "\(failed.count) step\(failed.count == 1 ? "" : "s") failed")
            add("Last \(last.action == "on" ? "Turn On" : "Turn Off") at \(time): \(summary)")
            for f in failed { add("  ✗ \(f.label)") }
        }

        menu.addItem(.separator())
        add("Open log", action: #selector(openLog))
        let login = add("Open at login", action: #selector(toggleLogin))
        login.state = opensAtLogin ? .on : .off
        add("Quit Always On", action: #selector(quit))
    }

    @discardableResult
    func add(_ title: String, action: Selector? = nil, enabled: Bool = true, bold: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = action != nil && enabled
        if bold {
            item.attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.menuBarFont(ofSize: 0).withTraits(.bold)])
        }
        menu.addItem(item)
        return item
    }
}

extension NSFont {
    func withTraits(_ traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        NSFont(descriptor: fontDescriptor.withSymbolicTraits(traits), size: pointSize) ?? self
    }
}

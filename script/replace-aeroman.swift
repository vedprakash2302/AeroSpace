// Final install step. Both bundles are on the destination volume and their signatures have been verified.
import AppKit
import CoreGraphics
import Darwin

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func unlockedSession() -> Bool {
    guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
    return session[kCGSessionOnConsoleKey as String] as? Bool == true &&
        session[kCGSessionUserIDKey as String] as? Int == Int(getuid()) &&
        session["CGSSessionScreenIsLocked"] as? Bool != true
}

func launchApp(_ url: URL) async throws {
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    if let config = ProcessInfo.processInfo.environment["AEROMAN_RELAUNCH_CONFIG"] {
        configuration.arguments = ["--config-path", config]
    }
    if ProcessInfo.processInfo.environment["AEROMAN_RELAUNCH_READ_ONLY"] == "1" {
        configuration.arguments.append("--read-only")
    }
    _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
}

let staged = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
let app = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
let launch = CommandLine.arguments[3] == "1"
let existing = FileManager.default.fileExists(atPath: app.path)
let instances = NSRunningApplication.runningApplications(withBundleIdentifier: "com.ved.aeroman")
let running = instances.filter { $0.bundleURL?.resolvingSymlinksInPath().path == app.resolvingSymlinksInPath().path }
if launch && (!unlockedSession() || instances.count != running.count) {
    fail("Unlock this session and quit any other copy of Aeroman before updating.")
}
if !launch && !running.isEmpty { fail("Can't replace a running Aeroman with --no-launch.") }
for instance in running {
    guard kill(instance.processIdentifier, SIGTERM) == 0 || errno == ESRCH else { fail("Couldn't quit the installed Aeroman.") }
}
let deadline = Date().addingTimeInterval(10)
while running.contains(where: { !$0.isTerminated }), Date() < deadline {
    try await Task.sleep(for: .milliseconds(100))
}
guard running.allSatisfy(\.isTerminated) else { fail("Aeroman didn't finish quitting. The installed app is unchanged.") }

// An exchange keeps the old bundle at `staged` until Launch Services accepts the new one.
func swapBundles() throws {
    if renamex_np(staged.path, app.path, UInt32(RENAME_SWAP)) != 0 {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

var swapped = false
do {
    if existing {
        try swapBundles()
        swapped = true
    } else {
        try FileManager.default.moveItem(at: staged, to: app)
    }
    if launch {
        guard unlockedSession() else { throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError) }
        try await launchApp(app)
    }
} catch {
    if swapped {
        do { try swapBundles() } catch {
            let marker = staged.deletingLastPathComponent().appendingPathComponent("keep-for-recovery")
            FileManager.default.createFile(atPath: marker.path, contents: nil)
            fail("Couldn't roll back the update. The previous app is at \(staged.path): \(error.localizedDescription)")
        }
    }
    if !running.isEmpty && unlockedSession() { try? await launchApp(app) }
    fail("Couldn't finish installing Aeroman: \(error.localizedDescription)")
}

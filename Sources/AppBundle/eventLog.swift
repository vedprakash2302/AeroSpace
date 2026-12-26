import AppKit
import Common

/// What AeroSpace does to windows on its own, e.g. once the displays change, so that it can be told later why a window
/// ended up where it is. A file a day in the app's state directory, under `logs`. Files older than a week are deleted
private let eventLogDir = appStateDir.appending(path: "logs")
private let eventLogFilePrefix = "\(aeroSpaceAppName.lowercased())-"
private let eventLogRetention: TimeInterval = 7 * 24 * 60 * 60

private func logFormatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = format
    return formatter
}

/// Some entries are emitted between hiding one app and activating the next. A single consumer keeps
/// them in order without putting file writes, directory scans or midnight rotation on the main actor.
private let eventLogEntries: AsyncStream<(Date, String)>.Continuation = {
    let (entries, input) = AsyncStream<(Date, String)>.makeStream(bufferingPolicy: .bufferingNewest(1024))
    Task.detached(priority: .utility) {
        let dayFormatter = logFormatter("yyyy-MM-dd")
        let timeFormatter = logFormatter("HH:mm:ss.SSS")
        var file: (day: String, handle: FileHandle)?
        for await (now, message) in entries {
            let day = dayFormatter.string(from: now)
            if file?.day != day {
                try? file?.handle.close()
                file = openEventLogFile(day: day)
                deleteOldEventLogs(now: now)
            }
            let line = "\(timeFormatter.string(from: now)) \(message)\n"
            try? file?.handle.write(contentsOf: Data(line.utf8))
        }
    }
    return input
}()

@MainActor func eventLog(_ message: @autoclosure () -> String) {
    if isUnitTest { return }
    eventLogEntries.yield((Date(), message()))
}

/// Log outliers only, without recording the key, command arguments or window title.
func slowShortcutMessage(
    started: ContinuousClock.Instant,
    commandStarted: ContinuousClock.Instant,
    commandEnded: ContinuousClock.Instant,
    layoutEnded: ContinuousClock.Instant,
    finished: ContinuousClock.Instant,
    kind: CmdKind?,
) -> String? {
    guard finished - started >= .milliseconds(100) else { return nil }
    func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
    return "Slow shortcut: \(ms(finished - started)) ms (focus query and setup: \(ms(commandStarted - started)), " +
        "command: \(ms(commandEnded - commandStarted)), layout and activation: \(ms(layoutEnded - commandEnded)), " +
        "tray and border: \(ms(finished - layoutEnded)), kind: \(kind?.rawValue ?? "compound"))"
}

private func openEventLogFile(day: String) -> (day: String, handle: FileHandle)? {
    let url = eventLogDir.appending(path: "\(eventLogFilePrefix)\(day).log")
    try? FileManager.default.createDirectory(at: eventLogDir, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: url.path) {
        FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    guard let handle = try? FileHandle(forWritingTo: url) else { return nil }
    _ = try? handle.seekToEnd()
    return (day, handle)
}

private func deleteOldEventLogs(now: Date) {
    let urls = (try? FileManager.default.contentsOfDirectory(at: eventLogDir, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey])) ?? []
    for url in urls where url.lastPathComponent.hasPrefix(eventLogFilePrefix) && url.pathExtension == "log" {
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
              values.isRegularFile == true, let modified = values.contentModificationDate else { continue }
        if now.timeIntervalSince(modified) > eventLogRetention {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

extension Rect {
    var logDescription: String { "(\(Int(topLeftX)), \(Int(topLeftY)), \(Int(width))x\(Int(height)))" }
}

extension Window {
    @MainActor var logDescription: String { "\(app.name ?? app.rawAppBundleId ?? "?") [\(windowId.rawId)]" }
}

@MainActor var monitorsLogDescription: String {
    globalUnsortedMonitorInfos.map { "\($0.name.isEmpty ? "(no name)" : $0.name) \($0.rect.logDescription)" }.joined(separator: ", ")
}

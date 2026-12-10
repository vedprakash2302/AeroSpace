import AppKit
import Common

/// What AeroSpace does to windows on its own, e.g. once the displays change, so that it can be told later why a window
/// ended up where it is. A file a day in the app's state directory, under `logs`. Files older than a week are deleted
@MainActor private var eventLogFile: (day: String, handle: FileHandle)? = nil
private let eventLogDir = appStateDir.appending(path: "logs")
private let eventLogFilePrefix = "\(aeroSpaceAppName.lowercased())-"
private let eventLogRetention: TimeInterval = 7 * 24 * 60 * 60

@MainActor private let eventLogDayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
}()

@MainActor private let eventLogTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter
}()

@MainActor func eventLog(_ message: @autoclosure () -> String) {
    if isUnitTest { return }
    let now = Date()
    let day = eventLogDayFormatter.string(from: now)
    if eventLogFile?.day != day {
        try? eventLogFile?.handle.close()
        eventLogFile = openEventLogFile(day: day)
        deleteOldEventLogs(now: now)
    }
    let line = "\(eventLogTimeFormatter.string(from: now)) \(message())\n"
    try? eventLogFile?.handle.write(contentsOf: Data(line.utf8))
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

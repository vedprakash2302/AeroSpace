import Foundation

/// The id of the installed app. A debug build keeps it disabled while the debug build runs
public let stableAeroSpaceAppId: String = "com.ved.aeroman"
#if DEBUG
    public let aeroSpaceAppId: String = "com.ved.aeroman.debug"
    public let aeroSpaceAppName: String = "Aeroman-Debug"
#else
    public let aeroSpaceAppId: String = stableAeroSpaceAppId
    public let aeroSpaceAppName: String = "Aeroman"
#endif

/// What the app remembers between launches, e.g. desks and minimum window sizes. Debug builds keep theirs apart
public let appStateDir: URL = FileManager.default.homeDirectoryForCurrentUser
    .appending(path: ".local/state/\(aeroSpaceAppName.lowercased())")

@testable import AppBundle
import AppKit
import Common
import Testing

@Suite
struct NonRegularPidsTest {
    @Test func firstScanChecksAllButTheRegisteredApps() {
        var cache = NonRegularPids()
        assertEquals(cache.pidsToCheck(running: [1, 2, 3, 4], registered: [2], isFullRescan: false), [1, 3, 4])
    }

    @Test func incrementalScanSkipsKnownApps() {
        var cache = NonRegularPids()
        _ = cache.pidsToCheck(running: [1, 2, 3], registered: [], isFullRescan: false)
        cache.insert(1) // E.g. a background helper
        cache.insert(3)
        // Another app launched, and 2 got registered as a regular one
        assertEquals(cache.pidsToCheck(running: [1, 2, 3, 4], registered: [2], isFullRescan: false), [4])
        cache.insert(4)
        assertEquals(cache.pidsToCheck(running: [1, 2, 3, 4], registered: [2], isFullRescan: false), [])
    }

    @Test func fullRescanChecksNonRegularAppsAgain() {
        var cache = NonRegularPids()
        _ = cache.pidsToCheck(running: [1, 2], registered: [], isFullRescan: false)
        cache.insert(1)
        cache.insert(2)
        // E.g. an accessory app that became a regular one
        assertEquals(cache.pidsToCheck(running: [1, 2], registered: [], isFullRescan: true), [1, 2])
        // 1 is a regular app now, and got registered. 2 is still a background one
        cache.insert(2)
        assertEquals(cache.pidsToCheck(running: [1, 2], registered: [1], isFullRescan: false), [])
    }

    @Test func pidsOfAppsThatQuitArePruned() {
        var cache = NonRegularPids()
        _ = cache.pidsToCheck(running: [1, 2], registered: [], isFullRescan: false)
        cache.insert(1)
        cache.insert(2)
        // 1 quit
        assertEquals(cache.pidsToCheck(running: [2], registered: [], isFullRescan: false), [])
        // Its pid is given to another app
        assertEquals(cache.pidsToCheck(running: [1, 2], registered: [], isFullRescan: false), [1])
    }

    @Test func quitAppsAreRemoved() {
        var cache = NonRegularPids()
        _ = cache.pidsToCheck(running: [1, 2], registered: [], isFullRescan: false)
        cache.insert(1)
        cache.insert(2)
        cache.remove([1])
        assertEquals(cache.pidsToCheck(running: [1, 2], registered: [], isFullRescan: false), [1])
    }
}

@Suite
struct RunningAppsChangeLogTest {
    @Test func allAppsAreListedTheFirstTime() {
        var log = RunningAppsChangeLog<pid_t>()
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "listAll")
        log.record(.launched([1]))
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "listAll")
        log.markDone(upTo: log.generation)
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "upToDate")
    }

    @Test func onlyTheAppsThatLaunchedOrQuit() {
        var log = listed()
        log.record(.launched([1]))
        log.record(.quit([2]))
        log.record(.launched([3, 4]))
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "launched: [1, 3, 4] quit: [2]")
        log.markDone(upTo: log.generation)
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "upToDate")
    }

    @Test func fullRescanListsAllApps() {
        var log = listed()
        assertEquals(describe(log.pendingWork(isFullRescan: true)), "listAll")
        log.record(.launched([1]))
        assertEquals(describe(log.pendingWork(isFullRescan: true)), "listAll")
    }

    @Test func unknownChangeListsAllApps() {
        var log = listed()
        log.record(.launched([1]))
        log.record(.unknown)
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "listAll")
        log.markDone(upTo: log.generation)
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "upToDate")
    }

    @Test func changesDuringTheRefreshAreLeftForTheNextOne() {
        var log = listed()
        log.record(.launched([1]))
        let generation = log.generation
        // The refresh registers the app, and another one launches meanwhile
        log.record(.launched([2]))
        log.markDone(upTo: generation)
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "launched: [2] quit: []")
    }

    @Test func cancelledRefreshLeavesTheChanges() {
        var log = listed()
        log.record(.launched([1]))
        // The refresh was cancelled before markDone
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "launched: [1] quit: []")
    }

    @Test func tooManyChangesListAllApps() {
        var log = listed()
        for pid in 0 ... pid_t(RunningAppsChangeLog<pid_t>.maxChanges) {
            log.record(.launched([pid]))
        }
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "listAll")
        log.markDone(upTo: log.generation)
        assertEquals(describe(log.pendingWork(isFullRescan: false)), "upToDate")
    }
}

private func listed() -> RunningAppsChangeLog<pid_t> {
    var log = RunningAppsChangeLog<pid_t>()
    log.markDone(upTo: log.generation)
    return log
}

private func describe(_ work: RunningAppsWork<pid_t>) -> String {
    switch work {
        case .upToDate: "upToDate"
        case .listAll: "listAll"
        case .apply(let launched, let quit): "launched: \(launched) quit: \(quit)"
    }
}

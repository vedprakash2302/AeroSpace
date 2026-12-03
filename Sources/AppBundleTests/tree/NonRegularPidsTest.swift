@testable import AppBundle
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
}

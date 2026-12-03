@testable import AppBundle
import Common
import Testing

@MainActor
@Suite
struct TimedCacheTest {
    @Test func freshUntilTtl() {
        var cache = TimedCache<Int>(ttl: 0.25)
        assertNil(cache.get(now: 10))
        cache.set(1, now: 10)
        assertEquals(cache.get(now: 10), 1)
        assertEquals(cache.get(now: 10.24), 1)
        assertNil(cache.get(now: 10.25))
        assertNil(cache.get(now: 9)) // A clock that went back
        cache.set(2, now: 11)
        assertEquals(cache.get(now: 11.1), 2)
    }

    @Test func invalidate() {
        var cache = TimedCache<Int>(ttl: 0.25)
        cache.set(1, now: 10)
        cache.invalidate()
        assertNil(cache.get(now: 10))
        cache.set(2, now: 10.1)
        assertEquals(cache.get(now: 10.1), 2)
    }

    @Test func monitorsOfTests() {
        // The monitors aren't cached in tests
        invalidateMonitorInfosCache()
        assertEquals(globalUnsortedMonitorInfos.map(\.name), ["Test Monitor"])
        assertEquals(mainMonitorInfo.name, "Test Monitor")
    }
}

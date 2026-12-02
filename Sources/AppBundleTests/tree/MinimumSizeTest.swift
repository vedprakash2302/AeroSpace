@testable import AppBundle
import AppKit
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct MinimumSizeTest {
    init() { setUpWorkspacesForTests() }

    @Test func testFitMinimumSizes() {
        assertEquals(fitMinimumSizes([838, 838], minimums: [1065, 0]), [1065, 611])
        assertEquals(fitMinimumSizes([600, 600, 600], minimums: [0, 800, 0]), [500, 800, 500])
        // Not enough space: they keep their minimum
        assertEquals(fitMinimumSizes([500, 500], minimums: [700, 700]), [700, 700])
        assertEquals(fitMinimumSizes([500, 500], minimums: [0, 0]), [500, 500])
    }

    @Test func testWindowGetsItsMinimumWidthAndTheSplitComesBack() async throws {
        let workspace = Workspace.get(byName: name)
        var window1: TestWindow!
        var window2: TestWindow!
        workspace.rootTilingContainer.apply {
            window1 = TestWindow.new(id: 1, parent: $0)
            window2 = TestWindow.new(id: 2, parent: $0)
        }
        window2.learnedMinimumSize = CGSize(width: 1200, height: 0)
        try await workspace.layoutWorkspace()
        assertEquals(try await window1.getAxRect(.nonCancellable)?.width, 720)
        let rect2 = try #require(try await window2.getAxRect(.nonCancellable))
        assertEquals(rect2.topLeftX, 720)
        assertEquals(rect2.width, 1200)
        // The weights keep the even split
        assertEquals(window1.getWeight(.h), window2.getWeight(.h))

        window2.learnedMinimumSize = .zero
        try await workspace.layoutWorkspace()
        assertEquals(try await window2.getAxRect(.nonCancellable)?.width, 960)
    }

    @Test func testMinimumOfANestedContainer() async throws {
        let workspace = Workspace.get(byName: name)
        var window3: TestWindow!
        workspace.rootTilingContainer.apply {
            TestWindow.new(id: 1, parent: $0)
            TilingContainer.newVTiles(parent: $0, adaptiveWeight: 1).apply {
                TestWindow.new(id: 2, parent: $0)
                window3 = TestWindow.new(id: 3, parent: $0)
            }
        }
        window3.learnedMinimumSize = CGSize(width: 1500, height: 0)
        try await workspace.layoutWorkspace()
        assertEquals(try await window3.getAxRect(.nonCancellable)?.width, 1500)
    }

    @Test func testStartingMinimumSize() {
        // The main window, which is at least as big as its minimum
        assertEquals(startingMinimumSize(remembered: CGSize(width: 1045, height: 0), windowSize: CGSize(width: 1460, height: 1624)), CGSize(width: 1045, height: 0))
        // A smaller window of the same app can't have that minimum
        assertEquals(startingMinimumSize(remembered: CGSize(width: 1045, height: 0), windowSize: CGSize(width: 700, height: 600)), CGSize(width: 700, height: 0))
        assertEquals(startingMinimumSize(remembered: CGSize(width: 1045, height: 0), windowSize: nil), .zero)
    }

    private let laptop = CGSize(width: 1672, height: 1061)
    private let dell = CGSize(width: 2952, height: 1621)

    @Test func testLearnMinimumSize() {
        let workspace = Workspace.get(byName: name)
        let window = TestWindow.new(id: 1, parent: workspace.rootTilingContainer)
        #expect(window.learnMinimumSize(actual: CGSize(width: 1045, height: 1043), slot: CGSize(width: 830, height: 1043), area: laptop))
        assertEquals(window.learnedMinimumSize, CGSize(width: 1045, height: 0))
        // Fits a bigger slot: nothing new
        #expect(!window.learnMinimumSize(actual: CGSize(width: 1460, height: 1624), slot: CGSize(width: 1460, height: 1624), area: dell))
        // Smaller than was thought, e.g. the app changed its minimum
        #expect(window.learnMinimumSize(actual: CGSize(width: 900, height: 1043), slot: CGSize(width: 830, height: 1043), area: laptop))
        assertEquals(window.learnedMinimumSize.width, 900)
    }

    @Test func testAWindowAsBigAsTheDisplayTeachesNothing() {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer)
        // After undocking, macOS fits a window that was wider to the laptop's display
        #expect(!window.learnMinimumSize(actual: CGSize(width: 1672, height: 1061), slot: CGSize(width: 826, height: 1061), area: laptop))
        assertEquals(window.learnedMinimumSize, .zero)
    }

    @Test func testAWrongMinimumIsCorrectedWhenTheUserMakesTheWindowSmaller() {
        let window = TestWindow.new(id: 1, parent: Workspace.get(byName: name).rootTilingContainer)
        let appKey = TestApp.shared.rawAppBundleId.orDie()
        window.learnedMinimumSize = CGSize(width: 1672, height: 0)
        // The user drags the window's edge, and the app lets it be smaller than was thought
        window.lowerLearnedMinimumSize(toAtMost: CGSize(width: 1100, height: 1621))
        assertEquals(window.learnedMinimumSize, CGSize(width: 1100, height: 0))
        assertEquals(rememberedMinimumSize(appKey: appKey), CGSize(width: 1100, height: 0))
        // Until the app stops the drag at its real minimum
        window.lowerLearnedMinimumSize(toAtMost: CGSize(width: 1045, height: 1621))
        assertEquals(rememberedMinimumSize(appKey: appKey), CGSize(width: 1045, height: 0))

        // After the drag, the window fits the slot the user gave it. That's no reason to forget its minimum
        #expect(!window.learnMinimumSize(actual: CGSize(width: 1045, height: 1621), slot: CGSize(width: 1045, height: 1621), area: dell))
        // Neither is a drag that makes it bigger
        window.lowerLearnedMinimumSize(toAtMost: CGSize(width: 2000, height: 1621))
        assertEquals(window.learnedMinimumSize, CGSize(width: 1045, height: 0))
        assertEquals(rememberedMinimumSize(appKey: appKey), CGSize(width: 1045, height: 0))

        // The remembered size can go down after a layout too
        #expect(window.learnMinimumSize(actual: CGSize(width: 980, height: 1621), slot: CGSize(width: 900, height: 1621), area: dell))
        assertEquals(rememberedMinimumSize(appKey: appKey), CGSize(width: 980, height: 0))
    }
}

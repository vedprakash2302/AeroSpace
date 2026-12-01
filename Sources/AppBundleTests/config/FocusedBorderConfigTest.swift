@testable import AppBundle
import Common
import Testing

@MainActor
@Suite(.serializedGlobally)
struct FocusedBorderConfigTest {
    @Test func testParseConfig() {
        let result = parseConfig(
            """
            config-version = 2
            [focused-border]
            width = 4
            color = '#5E81AC'
            floating-color = '#EBCB8B80'
            radius = 12
            """,
        )
        assertEquals(result.errors, [])
        assertEquals(result.config.focusedBorder, FocusedBorderConfig(
            width: 4,
            color: RgbaColor(red: 0x5E, green: 0x81, blue: 0xAC, alpha: 0xFF),
            floatingColor: RgbaColor(red: 0xEB, green: 0xCB, blue: 0x8B, alpha: 0x80),
            radius: 12,
        ))
        #expect(result.config.focusedBorder.isEnabled)
    }

    @Test func testDisabledByDefault() {
        #expect(!parseConfig("config-version = 2").config.focusedBorder.isEnabled)
    }

    @Test func testParseErrors() {
        let result = parseConfig(
            """
            config-version = 2
            [focused-border]
            width = 100
            color = 'blue'
            floating-color = '#12345'
            """,
        )
        assertEquals(result.strErrors.sorted(), [
            "[ERROR] focused-border.color: Can't parse color 'blue'. Expected '#RRGGBB' or '#RRGGBBAA'",
            "[ERROR] focused-border.floating-color: Can't parse color '#12345'. Expected '#RRGGBB' or '#RRGGBBAA'",
            "[ERROR] focused-border.width: Must be in [0, 32] range",
        ])
    }
}

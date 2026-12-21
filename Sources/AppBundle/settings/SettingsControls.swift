import Common
import SwiftUI

private extension Int {
    func coerce(in range: ClosedRange<Int>) -> Int {
        Swift.min(range.upperBound, Swift.max(range.lowerBound, self))
    }
}

struct SettingHeading: View {
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 20).padding(.bottom, 6)
            .accessibilityAddTraits(.isHeader)
    }
}

struct SettingHelp: View {
    let text: String
    @State private var visible = false

    init(_ text: String) { self.text = text }

    var body: some View {
        Button { visible.toggle() } label: {
            Image(systemName: "info.circle").foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(text)
        .accessibilityLabel("About this setting")
        .popover(isPresented: $visible) {
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true).frame(width: 242).padding(14)
        }
    }
}

struct SettingReset: View {
    let title: String
    let action: (() -> Void)?

    var body: some View {
        // Reserve the same space while dragging through the default value.
        Button { action?() } label: {
            Image(systemName: "arrow.counterclockwise").font(.callout).foregroundStyle(.secondary)
                .frame(width: 20, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Reset \(title) to default")
        .accessibilityLabel("Reset \(title) to default")
        .disabled(action == nil).opacity(action == nil ? 0 : 1)
    }
}

struct SettingRow<Content: View>: View {
    let title: String
    var help: String? = nil
    var reset: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 7) {
            Text(title)
            if let help { SettingHelp(help) }
            Spacer(minLength: 4)
            SettingReset(title: title, action: reset)
            content()
        }
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) { Divider().opacity(0.6) }
    }
}

struct SettingSwitch: View {
    let title: String
    @Binding var isOn: Bool
    var defaultValue = false
    var help: String? = nil

    var body: some View {
        SettingRow(title: title, help: help, reset: isOn == defaultValue ? nil : { isOn = defaultValue }) {
            Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

/// A continuous track for scrubbing and a bounded, exact numeric entry. The track can cover a
/// smaller range than the text field, e.g. gaps are usually small but can exceed 48 points.
struct SettingSlider: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    var entryRange: ClosedRange<Int>? = nil
    var unit = "pt"
    var labelWidth: CGFloat = 148
    var reset: (() -> Void)? = nil
    var editing: (Bool) -> Void = { _ in }
    @FocusState private var focused: Bool
    @State private var dragging = false
    @State private var hovering = false

    private var highlighted: Bool { hovering || dragging || focused }

    var body: some View {
        HStack(spacing: 7) {
            Text(title).foregroundStyle(highlighted ? Color.accentColor : .primary)
                .frame(width: labelWidth, alignment: .leading)
            SettingReset(title: title, action: reset)
            Slider(value: Binding(
                get: { Double(value.coerce(in: range)) },
                set: { value = Int($0.rounded()).coerce(in: range) },
            ), in: Double(range.lowerBound) ... Double(range.upperBound), onEditingChanged: { dragging = $0 })
                .controlSize(.small).accessibilityLabel(title)
            HStack(spacing: 3) {
                TextField(title, value: Binding(
                    get: { value }, set: { value = $0.coerce(in: entryRange ?? range) },
                ), format: .number.grouping(.never))
                    .focused($focused).textFieldStyle(.plain).labelsHidden()
                    .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 32)
                Text(unit).foregroundStyle(.secondary)
            }
            .font(.callout).padding(.horizontal, 6).frame(height: 25)
            .background(.primary.opacity(0.035), in: .rect(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? Color.accentColor : .primary.opacity(0.13)) }
        }
        .frame(minHeight: 39)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onChange(of: highlighted) { _, active in editing(active) }
        .onDisappear { if highlighted { editing(false) } }
    }
}

struct SettingsFilter: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).labelsHidden().textFieldStyle(.plain)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Clear search")
            }
        }
        .padding(.horizontal, 9).frame(height: 30)
        .background(.primary.opacity(0.055), in: .rect(cornerRadius: 7))
    }
}

extension SettingsModel {
    func option(_ path: [String], default fallback: String) -> Binding<String> {
        binding({ $0.get(path)?.asStringOrNil ?? fallback }, { $0.set(path, $1 == fallback ? nil : .string($1)) })
    }

    func number(_ path: [String], default fallback: Int) -> Binding<Int> {
        binding({ $0.get(path)?.asIntOrNil ?? fallback }, { $0.set(path, $1 == fallback ? nil : .int(Int64($1))) })
    }
}

import Common
import SwiftUI

enum LayoutTab: String, CaseIterable {
    case layout = "Layout"
    case focus = "Focus & pointer"
}

struct LayoutPane: View {
    @ObservedObject var model: SettingsModel
    @State private var showGroups = false

    private var layout: Binding<String> { model.option(["default-root-container-layout"], default: "tiles") }
    private var direction: Binding<String> { model.option(["default-root-container-orientation"], default: "auto") }
    private var reveal: Binding<Int> { model.number(["accordion-padding"], default: Config().accordionPadding) }
    private var collapse: Binding<Bool> { model.boolBinding("enable-normalization-flatten-containers", default: true) }
    private var alternate: Binding<Bool> { model.boolBinding("enable-normalization-opposite-orientation-for-nested-containers", default: true) }

    var body: some View {
        VStack(spacing: 0) {
            PaneHeaderBar("Layout & Focus")
            PaneTabs(selection: $model.layoutTab)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch model.layoutTab {
                        case .layout: arrangement
                        case .focus: focus
                    }
                }.padding(.bottom, 18)
            }
        }
    }

    @ViewBuilder private var arrangement: some View {
        HStack {
            Text("Default for new workspaces").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            Spacer()
            SettingReset(title: "workspace layout", action: layout.wrappedValue == "tiles" ? nil : { layout.wrappedValue = "tiles" })
        }.padding(.top, 14).padding(.bottom, 7)
        HStack(spacing: 12) {
            layoutChoice("Tiles", value: "tiles")
            layoutChoice("Accordion", value: "accordion")
        }.padding(.bottom, 12)
        SettingRow(title: "Split direction", help: "Automatic uses columns on wide displays and rows on tall ones.",
                   reset: direction.wrappedValue == "auto" ? nil : { direction.wrappedValue = "auto" }) {
            Picker("Split direction", selection: direction) {
                Text("Automatic").tag("auto")
                Text("Left to right").tag("horizontal")
                Text("Top to bottom").tag("vertical")
            }.labelsHidden().fixedSize()
        }
        let standard = Config().accordionPadding
        SettingSlider(title: "Accordion reveal", value: reveal, range: 0 ... 500,
                      reset: reveal.wrappedValue == standard ? nil : { reveal.wrappedValue = standard })
        Text("How much of the windows behind the front window stays visible in Accordion.")
            .font(.callout).foregroundStyle(.secondary)
        Divider().padding(.top, 18)
        Button { showGroups = true } label: {
            HStack {
                Text("Nested groups")
                Spacer()
                Text(collapse.wrappedValue && alternate.wrappedValue ? "Automatic" : "Custom").foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            }.frame(height: 43).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showGroups) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Nested groups").font(.headline).padding(.bottom, 8)
                SettingSwitch(title: "Collapse single-item groups", isOn: collapse, defaultValue: true,
                              help: "Remove a group when just one window or group is left. Turn this off for manual split shortcuts.")
                SettingSwitch(title: "Alternate split direction", isOn: alternate, defaultValue: true,
                              help: "A group within a row becomes a column and vice versa.")
                HStack(spacing: 14) {
                    HStack(spacing: 3) {
                        tile(1)
                        let stack = alternate.wrappedValue ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 3))
                        stack { tile(0.65); tile(0.35) }
                    }.frame(width: 82, height: 52)
                    Text(alternate.wrappedValue ? "The group on the right stacks its windows vertically." : "A nested group can split the same way as its parent.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(.top, 16)
            }.padding(18).frame(width: 355)
        }
    }

    private func tile(_ opacity: Double) -> some View {
        RoundedRectangle(cornerRadius: 4).fill(.tint.opacity(opacity))
    }

    private func layoutChoice(_ title: String, value: String) -> some View {
        let selected = layout.wrappedValue == value
        let vertical = direction.wrappedValue == "vertical"
        let stack = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 4))
        let inset = max(0, min(CGFloat(reveal.wrappedValue) / (vertical ? 14 : 10), vertical ? 32 : 55))
        return Button { layout.wrappedValue = value } label: {
            VStack(spacing: 9) {
                ZStack {
                    if value == "tiles" {
                        stack { tile(0.92); tile(0.48) }
                    } else {
                        tile(0.28)
                        tile(0.92).padding(vertical ? .vertical : .horizontal, inset)
                    }
                }
                .padding(5).frame(width: 136, height: 78)
                .background(.tint.opacity(0.13), in: .rect(cornerRadius: 7))
                .tint(selected ? Color.accentColor : .secondary)
                .animation(.easeOut(duration: 0.18), value: vertical)
                HStack(spacing: 6) {
                    Text(title).fontWeight(.medium)
                    if selected { Image(systemName: "checkmark").foregroundStyle(.tint).font(.callout.bold()) }
                }
            }
            .padding(.vertical, 12).frame(maxWidth: .infinity)
            .background(.tint.opacity(selected ? 0.085 : 0), in: .rect(cornerRadius: 10))
            .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(selected ? Color.accentColor : .primary.opacity(0.14)) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var focus: some View {
        SettingHeading("Pointer")
        SettingSwitch(title: "Focus follows pointer", isOn: model.binding(
            { $0.get(["focus-follows-mouse", "enabled"])?.asBoolOrNil ?? false },
            { $0.set(["focus-follows-mouse", "enabled"], $1 ? .bool(true) : nil) },
        ), help: "Focus a window when you move the pointer over it.")
        SettingSwitch(title: "Move pointer to the focused display", isOn: model.binding(
            { $0.movesPointerToDisplay }, { $0.movesPointerToDisplay = $1 },
        ), help: "Center the pointer only if it’s on a different display. This is the same action shown in Automations.")
        SettingHeading("Hiding windows")
        SettingSwitch(title: "Keep regular apps visible after ⌘H", isOn: model.boolBinding("automatically-unhide-macos-hidden-apps", default: false),
                      help: "Immediately show regular apps again after hiding them. Pop-ups can still hide.")
        Button {
            model.automationTab = .events
            model.section = .automations
        } label: {
            Label("Automate focus changes", systemImage: "bolt")
        }.buttonStyle(.link).padding(.top, 18)
    }
}

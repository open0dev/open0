// SPDX-License-Identifier: Apache-2.0
// "Setting up a Linux computer?" in the Add a Computer screens. A Linux computer has no Open0 menu to
// open, so this shows the two commands to run there. Keep them in step with site/install.sh and `open0 pair`.

#if os(macOS)
import AppKit
#endif
import SwiftUI

struct LinuxSetup: View {
    static let install = "curl -fsSL https://open0.dev/install.sh | sh"
    // The full path: the terminal that ran the installer doesn't have ~/.local/bin on its PATH yet.
    static let pair = "~/.local/bin/open0 pair"

    @State private var expanded: Bool
    #if os(macOS)
    @State private var copied = false
    #endif

    init(expanded: Bool = false) { _expanded = State(initialValue: expanded) }

    var body: some View {
        DisclosureGroup("Setting up a Linux computer?", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 12) {
                step(1, "In a terminal on the Linux computer, install Open0:") {
                    command(Self.install) { sendButton }
                }
                step(2, "When it finishes, run:") {
                    command(Self.pair) { EmptyView() }
                }
                #if os(macOS)
                step(3, "Copy the link it shows and paste it above. Then allow this device in that terminal.") { EmptyView() }
                #else
                step(3, "Scan the code it shows, or paste its link. Then allow this device in that terminal.") { EmptyView() }
                #endif
                Text("Needs Ubuntu 22.04 or later, or a similar system, on a 64-bit Intel or AMD computer. Don't use sudo.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.top, 8)
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey, @ViewBuilder content: () -> some View) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: "\(number).").monospacedDigit().foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(text).fixedSize(horizontal: false, vertical: true)
                content()
            }
        }
    }

    private func command(_ text: String, @ViewBuilder button: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: text)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            button()
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    // From a phone the command has to get to another computer, so share it (Copy is in the share sheet too).
    @ViewBuilder private var sendButton: some View {
        #if os(macOS)
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(Self.install, forType: .string)
        } label: {
            Label(copied ? String(localized: "Copied") : String(localized: "Copy Command"), systemImage: copied ? "checkmark" : "doc.on.doc")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help("Copy Command")
        #else
        ShareLink(item: Self.install) {
            Label("Share Command", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        #endif
    }
}

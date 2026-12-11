// SPDX-License-Identifier: Apache-2.0

import PortholeCore
import SwiftUI

/// Shown over a session while the Mac is locked.
struct UnlockBanner: View {
    @ObservedObject var model: SessionModel
    var refocus: () -> Void = {}
    @State private var saving = false
    @State private var hidden = false

    var body: some View {
        Group {
            if model.state == .connected, let text, !hidden {
                HStack(spacing: 10) {
                    if model.unlocking { ProgressView().controlSize(.small) } else { Image(systemName: "lock.fill").accessibilityHidden(true) }
                    Text(text).font(.footnote.weight(.medium)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if model.canLogIn {
                        Button("Log In") { model.logIn() }.buttonStyle(.borderedProminent).controlSize(.small)
                    } else if !model.unlocking, UnlockStore.available {
                        Button(UnlockStore.isSaved(model.host.id) ? String(localized: "Change Password…") : String(localized: "Save Password…")) { saving = true }
                            .buttonStyle(.bordered).controlSize(.small)
                    }
                    if !model.unlocking {
                        Button { hidden = true; refocus() } label: { Image(systemName: "xmark").padding(6).contentShape(Rectangle()) }
                            .buttonStyle(.plain).accessibilityLabel("Hide")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .background(Color.black.opacity(0.4), in: RoundedRectangle(cornerRadius: 14, style: .continuous))     // white text over any window
                .foregroundStyle(.white)
                .frame(maxWidth: 430)
                .padding(.horizontal, 12)
                .transition(.opacity)
            }
        }
        .onChange(of: model.macLocked) { hidden = false }
        .onChange(of: model.unlockMessage) { hidden = false }
        .sheet(isPresented: $saving, onDismiss: refocus) {
            SavePasswordSheet(host: model.host) { model.passwordSaved() }
        }
    }

    private var text: String? {
        if model.unlocking { return String(localized: "Logging in…") }
        if let m = model.unlockMessage { return m }
        guard model.macLocked, model.canUnlock else { return nil }
        // Without biometrics there is nothing to offer: type the password as before.
        return model.canLogIn || UnlockStore.available ? String(localized: "This computer is locked.") : nil
    }
}

struct SavePasswordSheet: View {
    let host: PairedHost
    var saved: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var problem: String?

    private var explanation: String {
        String(localized: "The password you use to log in to this computer. It stays on this device, protected by \(AppLock.methodName), and isn't synced. When you connect and the computer is locked, Open0 asks for \(AppLock.methodName) and logs in. Anyone who can pass \(AppLock.methodName) here can then unlock that computer. It can't log in after the computer restarts.")
    }

    private func save() {
        do {
            try UnlockStore.save(password, for: host.id)
            password = ""
            saved()
            dismiss()
        } catch { problem = SessionModel.describe(error) }
    }

    var body: some View {
        #if os(iOS)
        NavigationStack {
            Form {
                Section {
                    SecureField("Computer password", text: $password).textContentType(.password).submitLabel(.done).onSubmit(save)
                    if let problem { Text(problem).foregroundStyle(.orange) }
                } footer: { Text(explanation) }
            }
            .navigationTitle("Log in to \(host.name)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save", action: save).disabled(password.isEmpty) }
            }
        }
        .presentationDetents([.medium, .large])
        #else
        VStack(alignment: .leading, spacing: 12) {
            Text("Log in to \(host.name)").font(.title3.weight(.semibold))
            SecureField("Computer password", text: $password).textFieldStyle(.roundedBorder)
            Text(explanation).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let problem { Text(problem).foregroundStyle(.orange) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction).disabled(password.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 400)
        #endif
    }
}

/// In a Mac's menu.
struct UnlockMenuItems: View {
    let host: PairedHost
    let edit: () -> Void

    var body: some View {
        if UnlockStore.isSaved(host.id) {
            Button { edit() } label: { Label("Change Saved Password…", systemImage: "key") }
            Button { UnlockStore.remove(host.id) } label: { Label("Remove Saved Password", systemImage: "key.slash") }
        } else if UnlockStore.available, !host.needsPairing {
            Button { edit() } label: { Label("Log In Automatically…", systemImage: "key") }
        }
    }
}

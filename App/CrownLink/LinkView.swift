import CrownLinkKit
import SwiftUI

/// Clipboard sharing, the iPhone as a camera and microphone, and pairing with a computer.
struct LinkView: View {
    @Environment(LinkModel.self) private var model
    @State private var scanning = false
    @State private var pairingLink = ""

    var body: some View {
        NavigationStack {
            List {
                clipboard
                if !model.live.isEmpty { live }
                computers
                pair
                if let error = model.lastError {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
                Section {
                    Text(model.status)
                    if !model.deviceId.isEmpty { Text("This iPhone: \(model.deviceId.prefix(16))…").font(.footnote.monospaced()) }
                    if let notice = model.notice { Text(notice).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Link")
            .sheet(isPresented: $scanning) {
                QRScannerView { code in
                    scanning = false
                    model.pair(with: code)
                }
                .ignoresSafeArea()
            }
            .alert("Pair with \(model.pairing?.name ?? "this computer")?",
                   isPresented: Binding(get: { model.pairing != nil }, set: { if !$0 { model.answerPairing(false) } }),
                   presenting: model.pairing) { _ in
                Button("The codes match") { model.answerPairing(true) }
                Button("Cancel", role: .cancel) { model.answerPairing(false) }
            } message: { question in
                Text("Pair only if the computer shows \(question.code).")
            }
        }
    }

    private var clipboard: some View {
        Section {
            PasteButton(payloadType: String.self) { texts in
                guard let text = texts.first else { return }
                Task { @MainActor in model.sendClipboard(text) }
            }
            .labelStyle(.titleAndIcon)
        } header: {
            Text("Clipboard")
        } footer: {
            Text("Paste sends this iPhone's clipboard to your computer. While CrownLink is open, what you copy on the computer comes to this iPhone.")
        }
    }

    private var live: some View {
        Section {
            ForEach(model.live, id: \.self) { Label($0, systemImage: "dot.radiowaves.left.and.right") }
            Button("Stop", role: .destructive) { model.stopStreams() }
        } header: {
            Text("Live")
        } footer: {
            Text("Keep CrownLink open on the screen. iOS stops the camera when the app goes to the background.")
        }
    }

    private var computers: some View {
        Section("Computers") {
            if model.devices.isEmpty {
                Text("No paired computer yet").foregroundStyle(.secondary)
            }
            ForEach(model.devices) { device in
                DeviceRow(device: device)
                    .swipeActions { Button("Forget", role: .destructive) { model.forget(device) } }
            }
        }
    }

    private var pair: some View {
        Section {
            Button { scanning = true } label: { Label("Scan the pairing QR code", systemImage: "qrcode.viewfinder") }
            TextField("Or paste the pairing link", text: $pairingLink)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Pair") {
                model.pair(with: pairingLink)
                pairingLink = ""
            }
            .disabled(pairingLink.isEmpty)
        } header: {
            Text("Pair a computer")
        } footer: {
            Text("On the computer, open Settings › Cross-device and start pairing to show the QR code. The iPhone and the computer must be on the same Wi-Fi or USB link.")
        }
    }
}

private struct DeviceRow: View {
    @Environment(LinkModel.self) private var model
    let device: LLTSDevice

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Circle().fill(device.connected ? Color.green : Color.gray).frame(width: 8, height: 8)
                Text(device.name).font(.headline)
            }
            ForEach(LinkModel.sharedFeatures, id: \.self) { feature in
                Toggle(Self.title(feature), isOn: Binding(
                    get: { device.enabled.contains(feature) },
                    set: { model.setFeature(feature, of: device, enabled: $0) }))
            }
        }
    }

    private static func title(_ feature: String) -> String {
        switch feature {
        case "Mic": "Microphone"
        default: feature
        }
    }
}

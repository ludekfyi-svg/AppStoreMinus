import SwiftUI
import UniformTypeIdentifiers
internal import Combine

private enum ActiveImporter: Identifiable {
    case pairing
    case ipa

    var id: Self { self }
}

struct ContentView: View {
    @StateObject private var vm = InstallViewModel()
    @State private var activeImporter: ActiveImporter?

    private var allowedContentTypes: [UTType] {
        switch activeImporter {
        case .pairing:
            return [.propertyList, .data]
        case .ipa:
            return [UTType(filenameExtension: "ipa") ?? .data]
        case nil:
            return [.data]
        }
    }

    var body: some View {
        Group {
            if #available(iOS 16, *) {
                NavigationStack {
                    mainContent
                }
            } else {
                NavigationView {
                    mainContent
                }
                .navigationViewStyle(.stack)
            }
        }
        .fileImporter(
            isPresented: Binding(
                get: { activeImporter != nil },
                set: { if !$0 { activeImporter = nil } }
            ),
            allowedContentTypes: allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            let current = activeImporter
            activeImporter = nil
            switch current {
            case .pairing:
                vm.handlePairingImport(result)
            case .ipa:
                vm.handleIpaImport(result)
            case nil:
                break
            }
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        VStack(spacing: 20) {
            // Pairing status
            HStack {
                Image(systemName: vm.hasPairing ? "checkmark.seal.fill" : "xmark.seal")
                    .foregroundStyle(vm.hasPairing ? .green : .red)
                Text(vm.hasPairing ? "Pairing file loaded" : "No pairing file")
                    .font(.subheadline)
                Spacer()
                Button("Import…") {
                    activeImporter = .pairing
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal)

            // VPN reminder
            Label(
                "LocalDevVPN (or SideStore VPN) must be active before installing.",
                systemImage: "network"
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            // IPA selection
            Button {
                activeImporter = .ipa
            } label: {
                Label(
                    vm.ipaURL.map { $0.lastPathComponent } ?? "Select .ipa File",
                    systemImage: "doc.badge.plus"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal)

            // Install button
            Button {
                Task { await vm.install() }
            } label: {
                if vm.isInstalling {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Text("Install IPA")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!vm.canInstall || vm.isInstalling)
            .padding(.horizontal)

            // Progress
            if vm.isInstalling || vm.progress > 0 {
                ProgressView(value: Double(vm.progress), total: 100)
                    .padding(.horizontal)
                Text("\(vm.progress)%")
                    .font(.caption.monospacedDigit())
            }

            // Log
            ScrollView {
                Text(vm.log)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 220)
            .padding(8)
            .background(.regularMaterial)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal)

            Spacer()
        }
        .padding(.vertical)
        .navigationTitle("AppStoreMinus")
    }
}

@MainActor
final class InstallViewModel: ObservableObject {
    @Published var hasPairing = false
    @Published var ipaURL: URL?
    @Published var isInstalling = false
    @Published var progress: Int32 = 0
    @Published var log = "Ready.\n"
    @Published var showPairingImporter = false
    @Published var showIpaImporter = false

    private var pairingURL: URL?

    var canInstall: Bool {
        hasPairing && ipaURL != nil
    }

    init() {
        // Try to load previously persisted pairing file
        if let url = Self.persistedPairingURL(), FileManager.default.fileExists(atPath: url.path) {
            pairingURL = url
            hasPairing = true
            appendLog("Loaded saved pairing file.")
        }
    }

    func handlePairingImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let src = urls.first else { return }
            do {
                let dest = try Self.copyToAppSupport(src, name: "device.mobiledevicepairing")
                pairingURL = dest
                hasPairing = true
                appendLog("Pairing file imported.")
            } catch {
                appendLog("Failed to import pairing: \(error.localizedDescription)")
            }
        case .failure(let err):
            appendLog("Import cancelled or failed: \(err.localizedDescription)")
        }
    }

    func handleIpaImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let src = urls.first else { return }
            // Keep security-scoped access for the duration of the install
            guard src.startAccessingSecurityScopedResource() else {
                appendLog("Cannot access selected IPA.")
                return
            }
            ipaURL = src
            appendLog("Selected IPA: \(src.lastPathComponent)")
        case .failure(let err):
            appendLog("IPA select failed: \(err.localizedDescription)")
        }
    }

    func install() async {
        guard let pairing = pairingURL, let ipa = ipaURL else { return }
        isInstalling = true
        progress = 0
        appendLog("Starting install…")

        let pairingPath = pairing.path
        let ipaPath = ipa.path

        // Strong ref for the duration of the install only.
        // Using a local `let` (not `[weak self]`) avoids:
        //  - the weak-vs-strong capture disagreement, and
        //  - the Swift 6 "captured var 'self' in concurrently-executing code" error.
        let viewModel = self

        let code: Int32 = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = RustBridge.install(
                    pairingPath: pairingPath,
                    ipaPath: ipaPath
                ) { pct, msg in
                    Task { @MainActor in
                        viewModel.progress = pct
                        if let msg, !msg.isEmpty {
                            viewModel.appendLog(msg)
                        }
                    }
                }
                cont.resume(returning: result)
            }
        }

        isInstalling = false
        if code == 0 {
            appendLog("Success.")
        } else {
            appendLog("Failed with code \(code).")
        }
        ipaURL?.stopAccessingSecurityScopedResource()
    }

    private func appendLog(_ line: String) {
        log += line + "\n"
    }

    private static func appSupportDir() throws -> URL {
        let fm = FileManager.default
        let url = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = url.appendingPathComponent("AppStoreMinus", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func persistedPairingURL() -> URL? {
        try? appSupportDir().appendingPathComponent("device.mobiledevicepairing")
    }

    private static func copyToAppSupport(_ src: URL, name: String) throws -> URL {
        let dest = try appSupportDir().appendingPathComponent(name)
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        guard src.startAccessingSecurityScopedResource() else {
            throw NSError(domain: "AppStoreMinus", code: 1, userInfo: [NSLocalizedDescriptionKey: "No access"])
        }
        defer { src.stopAccessingSecurityScopedResource() }
        try fm.copyItem(at: src, to: dest)
        return dest
    }
}

import SwiftUI
import UniformTypeIdentifiers
internal import Combine

private enum ActiveImporter: String, Identifiable {
    case pairing
    case ipa

    var id: Self { self }
}

struct ContentView: View {
    @StateObject private var vm = InstallViewModel()
    @State private var activeImporter: ActiveImporter?
    @State private var showImporter = false

    private var allowedContentTypes: [UTType] {
        switch activeImporter {
        case .pairing:
            return [.propertyList, .xmlPropertyList, .data, .item]
        case .ipa:
            return [UTType(filenameExtension: "ipa") ?? .data, .data, .item]
        case nil:
            return [.data, .item]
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
        .onChange(of: showImporter) { newValue in
            vm.logEvent("showImporter -> \(newValue) (active: \(activeImporter?.rawValue ?? "nil"))")
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            let current = activeImporter
            vm.logEvent(".fileImporter returned (active was: \(current?.rawValue ?? "nil"))")
            showImporter = false
            activeImporter = nil
            switch current {
            case .pairing:
                vm.handlePairingImport(result)
            case .ipa:
                vm.handleIpaImport(result)
            case nil:
                vm.logEvent("WARNING: callback ran with activeImporter == nil")
            }
        }
    }

    private func openImporter(_ type: ActiveImporter) {
        vm.logEvent("Tap '\(type.rawValue)' -> setting activeImporter=\(type.rawValue), showImporter=true")
        activeImporter = type
        showImporter = true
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
                    openImporter(.pairing)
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
                openImporter(.ipa)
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
        if let url = Self.persistedPairingURL(), FileManager.default.fileExists(atPath: url.path) {
            pairingURL = url
            hasPairing = true
            appendLog("Loaded saved pairing file: \(url.path)")
        } else {
            appendLog("No saved pairing file on launch.")
        }
    }

    func logEvent(_ line: String) {
        appendLog("[LOG] \(line)")
    }

    func handlePairingImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            logEvent("Pairing URLs count: \(urls.count)")
            for (idx, u) in urls.enumerated() {
                logEvent("  [\(idx)] name=\(u.lastPathComponent) scheme=\(u.scheme ?? "nil") path=\(u.path)")
            }
            guard let src = urls.first else {
                logEvent("Pairing urls.first is nil")
                return
            }
            do {
                let dest = try Self.copyToAppSupport(src, name: "device.mobiledevicepairing") { [weak self] msg in
                    Task { @MainActor in self?.logEvent(msg) }
                }
                pairingURL = dest
                hasPairing = true
                appendLog("Pairing file imported to: \(dest.path)")
            } catch {
                let nsErr = error as NSError
                appendLog("Failed to import pairing: \(nsErr.localizedDescription) (domain=\(nsErr.domain) code=\(nsErr.code))")
            }
        case .failure(let err):
            let nsErr = err as NSError
            appendLog("Pairing import failed/cancelled: \(nsErr.localizedDescription) (domain=\(nsErr.domain) code=\(nsErr.code))")
        }
    }

    func handleIpaImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            logEvent("IPA URLs count: \(urls.count)")
            for (idx, u) in urls.enumerated() {
                logEvent("  [\(idx)] name=\(u.lastPathComponent) scheme=\(u.scheme ?? "nil") path=\(u.path)")
            }
            guard let src = urls.first else {
                logEvent("IPA urls.first is nil")
                return
            }
            let scoped = src.startAccessingSecurityScopedResource()
            logEvent("IPA startAccessingSecurityScopedResource -> \(scoped)")
            let exists = FileManager.default.fileExists(atPath: src.path)
            logEvent("IPA fileExists at path -> \(exists)")
            if !scoped && !exists {
                appendLog("Cannot access selected IPA (scoped=false, exists=false).")
                return
            }
            ipaURL = src
            appendLog("Selected IPA: \(src.lastPathComponent)")
        case .failure(let err):
            let nsErr = err as NSError
            appendLog("IPA import failed/cancelled: \(nsErr.localizedDescription) (domain=\(nsErr.domain) code=\(nsErr.code))")
        }
    }

    func install() async {
        guard let pairing = pairingURL, let ipa = ipaURL else {
            logEvent("Install guard failed: pairing=\(pairingURL?.path ?? "nil"), ipa=\(ipaURL?.path ?? "nil")")
            return
        }
        isInstalling = true
        progress = 0
        appendLog("Starting install…")

        let pairingPath = pairing.path
        let ipaPath = ipa.path
        logEvent("pairingPath=\(pairingPath)")
        logEvent("ipaPath=\(ipaPath)")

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

    private static func copyToAppSupport(
        _ src: URL,
        name: String,
        log: (String) -> Void
    ) throws -> URL {
        let dest = try appSupportDir().appendingPathComponent(name)
        log("copyToAppSupport dest=\(dest.path)")
        let fm = FileManager.default
        if fm.fileExists(atPath: dest.path) {
            log("Removing existing file at dest")
            try fm.removeItem(at: dest)
        }
        let scoped = src.startAccessingSecurityScopedResource()
        log("startAccessingSecurityScopedResource -> \(scoped)")
        defer {
            if scoped {
                src.stopAccessingSecurityScopedResource()
                log("stopAccessingSecurityScopedResource called")
            }
        }
        log("src fileExists before copy -> \(fm.fileExists(atPath: src.path))")
        try fm.copyItem(at: src, to: dest)
        log("copyItem succeeded")
        return dest
    }
}

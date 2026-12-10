import Foundation

/// Thin Swift wrapper around the Rust C-ABI.
enum RustBridge {
    typealias ProgressCallback = @convention(c) (Int32, UnsafePointer<CChar>?) -> Void

    /// Install an IPA. The callback may be invoked from a background thread.
    static func install(
        pairingPath: String,
        ipaPath: String,
        onProgress: @Sendable @escaping (Int32, String?) -> Void
    ) -> Int32 {
        // Keep the closure alive for the duration of the call.
        let box = CallbackBox(onProgress)
        let cb: ProgressCallback = { pct, msgPtr in
            let msg = msgPtr.map { String(cString: $0) }
            CallbackBox.current?.handler(pct, msg)
        }

        return pairingPath.withCString { pairingC in
            ipaPath.withCString { ipaC in
                CallbackBox.current = box
                defer { CallbackBox.current = nil }
                return install_encrypted_ipa(pairingC, ipaC, cb)
            }
        }
    }
}

/// Holds the Swift closure so the C callback can reach it.
private final class CallbackBox {
    static var current: CallbackBox?
    let handler: (Int32, String?) -> Void
    init(_ handler: @escaping (Int32, String?) -> Void) {
        self.handler = handler
    }
}

// MARK: - C declarations (generated header is preferred; this is a fallback)

@_silgen_name("install_encrypted_ipa")
func install_encrypted_ipa(
    _ pairing_path: UnsafePointer<CChar>?,
    _ ipa_path: UnsafePointer<CChar>?,
    _ progress_cb: (@convention(c) (Int32, UnsafePointer<CChar>?) -> Void)?
) -> Int32

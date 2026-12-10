//! AppStoreMinus FFI bridge.
//!
//! Exposes a single C-ABI entry point that uploads an untouched FairPlay IPA
//! over AFC to PublicStaging and installs it via installation_proxy so
//! installd can verify the embedded sinf / DRM.

use std::ffi::{CStr, CString};
use std::os::raw::c_char;
use std::path::Path;
use std::sync::OnceLock;

use idevice::pairing_file::PairingFile;
use idevice::provider::{IdeviceProvider, TcpProvider};
use idevice::services::afc::opcode::AfcFopenMode;
use idevice::services::afc::AfcClient;
use idevice::services::installation_proxy::InstallationProxyClient;
use idevice::services::lockdown::LockdownClient;
use idevice::IdeviceService;
use log::{error, info};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// Progress callback type: (percent 0-100, null-terminated UTF-8 status message)
pub type ProgressCb = Option<extern "C" fn(i32, *const c_char)>;

static RUNTIME: OnceLock<tokio::runtime::Runtime> = OnceLock::new();

fn runtime() -> &'static tokio::runtime::Runtime {
    RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .thread_name("appstore-minus")
            .build()
            .expect("failed to create tokio runtime")
    })
}

fn report(cb: ProgressCb, percent: i32, msg: &str) {
    if let Some(f) = cb {
        if let Ok(c) = CString::new(msg) {
            f(percent, c.as_ptr());
        }
    }
}

/// Install an untouched FairPlay-encrypted IPA.
///
/// # Safety
/// - `pairing_path` and `ipa_path` must be valid null-terminated C strings.
/// - `progress_cb` may be null; if non-null it is called from a background thread.
///
/// Returns 0 on success, negative error code on failure.
#[no_mangle]
pub unsafe extern "C" fn install_encrypted_ipa(
    pairing_path: *const c_char,
    ipa_path: *const c_char,
    progress_cb: ProgressCb,
) -> i32 {
    if pairing_path.is_null() || ipa_path.is_null() {
        report(progress_cb, -1, "null path argument");
        return -1;
    }

    let pairing = match CStr::from_ptr(pairing_path).to_str() {
        Ok(s) => s.to_owned(),
        Err(_) => {
            report(progress_cb, -1, "invalid pairing path encoding");
            return -2;
        }
    };
    let ipa = match CStr::from_ptr(ipa_path).to_str() {
        Ok(s) => s.to_owned(),
        Err(_) => {
            report(progress_cb, -1, "invalid IPA path encoding");
            return -3;
        }
    };

    let result = runtime().block_on(async {
        install_async(&pairing, &ipa, progress_cb).await
    });

    match result {
        Ok(()) => 0,
        Err(code) => code,
    }
}

async fn install_async(pairing_path: &str, ipa_path: &str, cb: ProgressCb) -> Result<(), i32> {
    report(cb, 0, "Reading pairing file…");
    let pairing = PairingFile::read_from_file(Path::new(pairing_path)).map_err(|e| {
        error!("pairing file: {e}");
        report(cb, -1, &format!("Failed to read pairing file: {e}"));
        -10
    })?;

    report(cb, 5, "Connecting to lockdownd at 10.7.0.1…");
    let provider = TcpProvider {
        addr: "10.7.0.1".parse().unwrap(),
        scope_id: None,
        pairing_file: pairing,
        label: "AppStoreMinus".to_string(),
    };

    // Start lockdown session so services can be started.
        let mut lockdown = LockdownClient::connect(&provider).await.map_err(|e| {
        error!("lockdown connect: {e:?}");
        report(cb, -1, &format!("Lockdown connect failed: {e} | {e:?}"));
        -11
    })?;

    if let Ok(val) = lockdown.get_value(Some("ProductVersion"), None).await {
        report(cb, 7, &format!("lockdownd reachable (ProductVersion: {val:?})"));
    } else {
        report(cb, 7, "lockdownd connected; skipping/failing ProductVersion probe");
    }

    let pairing_file = provider.get_pairing_file().await.map_err(|e| {
        report(cb, -1, &format!("pairing file from provider: {e} | {e:?}"));
        -12
    })?;

    lockdown.start_session(&pairing_file).await.map_err(|e| {
        error!("start_session: {e:?}");
        report(cb, -1, &format!("Lockdown session failed: {e} | {e:?}"));
        -13
    })?;

    report(cb, 10, "Starting AFC service…");
    let (afc_port, _ssl) = lockdown
        .start_service("com.apple.afc")
        .await
        .map_err(|e| {
            error!("start afc: {e}");
            report(cb, -1, &format!("Failed to start AFC: {e}"));
            -14
        })?;

    // Re-connect for the service port (provider handles TLS + pairing).
    let afc_device = provider.connect(afc_port).await.map_err(|e| {
        report(cb, -1, &format!("AFC TCP connect failed: {e}"));
        -15
    })?;
    let mut afc = AfcClient::new(afc_device);

    // Ensure PublicStaging exists
    report(cb, 15, "Preparing PublicStaging…");
    let _ = afc.mk_dir("PublicStaging").await; // ignore if already exists

    let remote_path = "PublicStaging/temp_restore.ipa";
    report(cb, 20, "Uploading IPA…");

    // Stream the IPA
    let mut local = tokio::fs::File::open(ipa_path).await.map_err(|e| {
        report(cb, -1, &format!("Cannot open IPA: {e}"));
        -20
    })?;
    let meta = local.metadata().await.map_err(|_| -21)?;
    let total = meta.len() as f64;

    let mut remote = afc
        .open(remote_path, AfcFopenMode::WrOnly)
        .await
        .map_err(|e| {
            report(cb, -1, &format!("AFC open for write failed: {e}"));
            -22
        })?;

    let mut buf = vec![0u8; 64 * 1024]; // matches idevice MAX_TRANSFER
    let mut written: u64 = 0;
    loop {
        let n = local.read(&mut buf).await.map_err(|e| {
            report(cb, -1, &format!("Read error: {e}"));
            -23
        })?;
        if n == 0 {
            break;
        }
        remote.write_all(&buf[..n]).await.map_err(|e| {
            report(cb, -1, &format!("AFC write error: {e}"));
            -24
        })?;
        written += n as u64;
        let pct = 20 + ((written as f64 / total) * 50.0) as i32; // 20-70 %
        report(cb, pct.min(70), &format!("Uploaded {} / {} bytes", written, total as u64));
    }
    // Close the remote file so we can use `afc` again later
    drop(remote);

    report(cb, 75, "Starting installation_proxy…");
    // New lockdown connection for the second service
    let mut lockdown2 = LockdownClient::connect(&provider).await.map_err(|e| {
        report(cb, -1, &format!("Second lockdown connect failed: {e}"));
        -30
    })?;
    lockdown2.start_session(&pairing_file).await.map_err(|e| {
        report(cb, -1, &format!("Second session failed: {e}"));
        -31
    })?;
    let (inst_port, _ssl) = lockdown2
        .start_service("com.apple.mobile.installation_proxy")
        .await
        .map_err(|e| {
            report(cb, -1, &format!("Failed to start installation_proxy: {e}"));
            -32
        })?;

    let inst_device = provider.connect(inst_port).await.map_err(|e| {
        report(cb, -1, &format!("installation_proxy TCP connect failed: {e}"));
        -33
    })?;
    let mut inst = InstallationProxyClient::new(inst_device);

    report(cb, 80, "Calling Install (PackagePath = PublicStaging/temp_restore.ipa)…");
    // No custom options – let installd handle FairPlay / sinf verification
    inst.install(remote_path, None).await.map_err(|e| {
        error!("install: {e}");
        report(cb, -1, &format!("Installation failed: {e}"));
        -40
    })?;

    report(cb, 95, "Cleaning up temporary IPA…");
    let _ = afc.remove(remote_path).await;

    report(cb, 100, "Install finished successfully");
    info!("IPA installed successfully");
    Ok(())
}

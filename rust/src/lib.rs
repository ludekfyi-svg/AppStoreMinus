//! AppStoreMinus FFI bridge.
//!
//! Exposes a single C-ABI entry point that uploads an untouched FairPlay IPA
//! over AFC to PublicStaging and installs it via installation_proxy so
//! installd can verify the embedded sinf / DRM.

use std::ffi::{CStr, CString};
use std::future::Future;
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::os::raw::c_char;
use std::path::Path;
use std::pin::Pin;
use std::sync::OnceLock;

use idevice::remote_pairing::tunnel::connect_tls_psk_tunnel_native;
use idevice::remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket};
use idevice::rsd::RsdHandshake;
use idevice::services::afc::opcode::AfcFopenMode;
use idevice::services::afc::AfcClient;
use idevice::services::installation_proxy::InstallationProxyClient;
use idevice::tcp::adapter::Adapter;
use idevice::RsdService;
use log::{error, info};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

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

fn pin_callback() -> Pin<Box<dyn Future<Output = String> + Send>> {
    Box::pin(async { String::new() })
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
    report(cb, 0, "Reading remote pairing file…");
    let mut pairing = RpPairingFile::read_from_file(Path::new(pairing_path)).await.map_err(|e| {
        error!("remote pairing file: {e:?}");
        report(cb, -1, &format!("Failed to read remote pairing file: {e} | {e:?}"));
        -10
    })?;

    report(cb, 5, "Connecting via remote pairing…");
    let device_ip = IpAddr::V4(Ipv4Addr::new(10, 7, 0, 1));
    let rp_addr = SocketAddr::new(device_ip, 49152);
    let stream = TcpStream::connect(rp_addr).await.map_err(|e| {
        error!("remote pairing tcp connect: {e:?}");
        report(cb, -1, &format!("Remote pairing TCP connect failed: {e} | {e:?}"));
        -11
    })?;

    let mut rp_client = RemotePairingClient::new(RpPairingSocket::new(stream), "AppStoreMinus");
    rp_client.connect(&mut pairing, pin_callback).await.map_err(|e| {
        error!("remote pairing connect: {e:?}");
        report(cb, -1, &format!("Remote pairing session failed: {e} | {e:?}"));
        -12
    })?;

    let tunnel_port = rp_client.create_tcp_listener().await.map_err(|e| {
        error!("create_tcp_listener: {e:?}");
        report(cb, -1, &format!("create_tcp_listener failed: {e} | {e:?}"));
        -12
    })?;
    let encryption_key = rp_client.encryption_key().to_vec();

    report(cb, 8, &format!("Connecting TLS-PSK tunnel on port {tunnel_port}…"));
    let tunnel_tcp = TcpStream::connect(SocketAddr::new(device_ip, tunnel_port))
        .await
        .map_err(|e| {
            error!("tunnel tcp connect: {e:?}");
            report(cb, -1, &format!("Tunnel TCP connect failed: {e} | {e:?}"));
            -13
        })?;

    let tunnel = connect_tls_psk_tunnel_native(tunnel_tcp, &encryption_key)
        .await
        .map_err(|e| {
            error!("tls psk tunnel: {e:?}");
            report(cb, -1, &format!("TLS-PSK tunnel handshake failed: {e} | {e:?}"));
            -13
        })?;

    let rsd_port = tunnel.info.server_rsd_port;
    let our_ip: IpAddr = tunnel.info.client_address.parse().map_err(|e| {
        error!("parse client_address: {e:?}");
        report(cb, -1, &format!("Invalid tunnel client IP: {e}"));
        -13
    })?;
    let their_ip: IpAddr = tunnel.info.server_address.parse().map_err(|e| {
        error!("parse server_address: {e:?}");
        report(cb, -1, &format!("Invalid tunnel server IP: {e}"));
        -13
    })?;
    let mtu = tunnel.info.mtu as usize;
    let inner = tunnel.into_inner();

    let mut adapter = Adapter::new(Box::new(inner), our_ip, their_ip);
    adapter.set_mss(mtu.saturating_sub(60));
    let mut adapter_handle = adapter.to_async_handle();

    let rsd_stream = adapter_handle.connect(rsd_port).await.map_err(|e| {
        error!("adapter connect rsd_port {rsd_port}: {e:?}");
        report(cb, -1, &format!("Tunnel RSD port {rsd_port} connect failed: {e} | {e:?}"));
        -13
    })?;

    report(cb, 10, "Starting RSD handshake…");
    let mut rsd = RsdHandshake::new(rsd_stream).await.map_err(|e| {
        error!("rsd handshake: {e:?}");
        report(cb, -1, &format!("RSD handshake failed: {e} | {e:?}"));
        -13
    })?;

    let mut afc = AfcClient::connect_rsd(&mut adapter_handle, &mut rsd)
        .await
        .map_err(|e| {
            error!("afc connect_rsd: {e:?}");
            report(cb, -1, &format!("Failed to connect AFC over RSD: {e} | {e:?}"));
            -14
        })?;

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

    report(cb, 75, "Connecting installation_proxy over RSD…");
    let mut inst = InstallationProxyClient::connect_rsd(&mut adapter_handle, &mut rsd)
        .await
        .map_err(|e| {
            error!("instproxy connect_rsd: {e:?}");
            report(cb, -1, &format!("Failed to connect installation_proxy over RSD: {e} | {e:?}"));
            -32
        })?;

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

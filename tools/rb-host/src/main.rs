//! `rb-host`: the RemoteBridge host for Windows 11.
//!
//! ```text
//! rb-host enroll <8-digit code> [--name <name>]   register this PC (once)
//! rb-host run                                     stay online and serve sessions
//! rb-host invite                                  print a 12-digit support code
//! rb-host autostart on|off|status                 start at login (per-user Run key)
//! rb-host is-enrolled                             exit code 0 when this PC is registered
//! rb-host forget                                  wipe the key and local state (uninstall)
//! rb-host --open-window                           what the browser extension's shim
//!                                                 calls: start if not already running
//! ```
//!
//! Only one host runs per user session: `run` holds a named mutex and a second
//! `run` refuses, while `--open-window` just exits quietly.
//!
//! The exe is a windowed program, so starting it at login opens no console.
//! Run from a terminal, it attaches to that terminal for its output; the
//! prompt comes back at once and the host keeps running in the tray. Without
//! a terminal, logs go to `%LOCALAPPDATA%\RemoteBridge\logs\rb-host.log`.
//!
//! Everything here is wiring. The rules (consent, permissions, timers, the
//! shortcuts) live in `rb-core` and `rb-host` and are tested there.

// `state` is only called on Windows; elsewhere the binary just says so.
#![cfg_attr(not(windows), allow(dead_code))]
#![cfg_attr(windows, windows_subsystem = "windows")]

mod autostart;
mod state;

use std::process::ExitCode;

const HOST_VERSION: &str = concat!(env!("CARGO_PKG_VERSION"), "-windows");

fn main() -> ExitCode {
    let console = platform::attach_console();
    init_logging(console);
    let args: Vec<String> = std::env::args().skip(1).collect();
    match platform::main(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(message) => {
            // Both: the terminal when there is one, the log file when there is not.
            log::error!("{message}");
            eprintln!("rb-host: {message}");
            ExitCode::FAILURE
        }
    }
}

/// To the terminal when attached to one, otherwise to the log file.
fn init_logging(console: bool) {
    let mut builder =
        env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info"));
    if !console && let Ok(file) = state::open_log_file() {
        builder.target(env_logger::Target::Pipe(Box::new(file)));
    }
    builder.init();
}

#[cfg(windows)]
mod platform {
    use std::sync::Arc;

    use rb_core::PlatformError;
    use rb_core::indicators::{IndicatorController, MemoryIndicatorStore};
    use rb_core::protocol::types::HostPlatform;
    use rb_core::protocol::{ClientConfig, HostClient, OsNonceSource, ReqwestTransport};
    use rb_core::session::{HostSettings, SessionManager};
    use rb_core::traits::{Capture, Clock, KeyStore, SystemClock};
    use rb_host::{
        HostRuntime, SharedClipboard, SharedInjector, SupervisorConfig, spawn_supervisor,
    };
    use rb_media::HostIdentity;
    use rb_media::opus_encoder::OpusAudioEncoder;
    use rb_media::video::OpenH264Encoder;
    use rb_platform_windows::{
        DxgiCapture, KeyScope, Microphone, SystemAudio, WindowsClipboard, WindowsConsent,
        WindowsHotkeys, WindowsInput, WindowsKeyStore, WindowsUi, primary_display,
    };

    use windows::Win32::Foundation::{CloseHandle, ERROR_ALREADY_EXISTS, GetLastError, HANDLE};
    use windows::Win32::System::Console::{ATTACH_PARENT_PROCESS, AttachConsole};
    use windows::Win32::System::Threading::CreateMutexW;
    use windows::Win32::UI::WindowsAndMessaging::{MB_ICONINFORMATION, MB_OK, MessageBoxW};
    use windows::core::w;

    use crate::{HOST_VERSION, autostart, state};

    /// Key name in the Windows key store. One key per PC.
    const KEY_NAME: &str = "RemoteBridge device key";

    /// A windowed exe has no console of its own. Started from a terminal, it
    /// attaches to that one so `enroll` and `invite` can print. Started at
    /// login or from Explorer there is none, and this returns false.
    pub fn attach_console() -> bool {
        // SAFETY: attaching to the parent's console has no preconditions.
        unsafe { AttachConsole(ATTACH_PARENT_PROCESS) }.is_ok()
    }

    pub fn main(args: &[String]) -> Result<(), String> {
        let path = state::default_path();
        match args {
            [cmd, code] if cmd == "enroll" => enroll(&path, code, &default_name()),
            [cmd, code, flag, name] if cmd == "enroll" && flag == "--name" => {
                enroll(&path, code, name)
            }
            [cmd] if cmd == "run" => run(&path, false),
            [cmd] if cmd == "--open-window" => run(&path, true),
            [cmd] if cmd == "invite" => invite(&path),
            [cmd] if cmd == "is-enrolled" => registered(&path).map(|_| ()),
            [cmd] if cmd == "forget" => forget(&path),
            [cmd, which] if cmd == "autostart" => autostart_cmd(which),
            _ => Err(usage()),
        }
    }

    fn usage() -> String {
        "usage: rb-host enroll <8-digit code> [--name <name>] | rb-host run | rb-host invite | rb-host autostart on|off|status | rb-host is-enrolled | rb-host forget | rb-host --open-window".into()
    }

    fn default_name() -> String {
        std::env::var("COMPUTERNAME").unwrap_or_else(|_| "Windows PC".into())
    }

    fn keys() -> Arc<dyn KeyStore> {
        Arc::new(WindowsKeyStore::new(KEY_NAME, KeyScope::User))
    }

    fn client(device_id: Option<String>) -> Result<HostClient<ReqwestTransport>, String> {
        let transport = ReqwestTransport::new().map_err(|e| format!("network: {e:?}"))?;
        let clock: Arc<dyn Clock> = Arc::new(SystemClock::new());
        let client = HostClient::new(
            transport,
            ClientConfig::new(HOST_VERSION),
            keys(),
            clock,
            Arc::new(OsNonceSource),
        );
        Ok(match device_id {
            Some(id) => client.with_device_id(id),
            None => client,
        })
    }

    /// The device id, if this PC is registered. When the owner removes the
    /// device on the website the host wipes its key, so a saved id without a
    /// key means "not registered" and must not block a new registration.
    fn registration(path: &std::path::Path) -> Result<Option<String>, String> {
        let id = state::load(path).map_err(|e| e.to_string())?;
        let has_key = keys()
            .public_key()
            .map_err(|e| platform_error("device key", e))?
            .is_some();
        Ok(state::registered_id(id, has_key))
    }

    fn registered(path: &std::path::Path) -> Result<String, String> {
        registration(path)?.ok_or_else(|| {
            "this PC is not enrolled yet; run `rb-host enroll <code>` first".to_owned()
        })
    }

    /// For the uninstaller: delete the device key and what was saved about
    /// this PC. The device stays listed on the website until its owner
    /// removes it there, but nothing can sign in as it any more.
    fn forget(path: &std::path::Path) -> Result<(), String> {
        let _instance =
            claim_instance().ok_or("RemoteBridge is running; quit it from the tray icon first")?;
        keys()
            .wipe()
            .map_err(|e| platform_error("could not delete the device key", e))?;
        for file in [path, &state::unattended_path()] {
            state::remove(file).map_err(|e| format!("{}: {e}", file.display()))?;
        }
        println!("This PC's registration was deleted. Remove the device on the website too.");
        Ok(())
    }

    /// Started from the Start menu or the browser, there is no terminal to
    /// print to, so say it in a window instead of doing nothing.
    fn show_not_registered() {
        // SAFETY: a plain message box with static text and no owner window.
        unsafe {
            MessageBoxW(
                None,
                w!(
                    "This PC is not registered yet.\n\nGet an 8-digit code from My devices on remotebridge.floot.app, then run the RemoteBridge installer again and enter it."
                ),
                w!("RemoteBridge"),
                MB_OK | MB_ICONINFORMATION,
            );
        }
    }

    fn enroll(path: &std::path::Path, code: &str, name: &str) -> Result<(), String> {
        if let Some(id) = registration(path)? {
            return Err(format!(
                "this PC is already enrolled as {id}. Remove it on the website before enrolling again."
            ));
        }
        let runtime = tokio::runtime::Runtime::new().map_err(|e| e.to_string())?;
        runtime.block_on(async {
            let enrolled = client(None)?
                .enroll(code, name, HostPlatform::Windows)
                .await
                .map_err(|e| format!("enrollment failed: {e}"))?;
            state::save(path, &enrolled.device_id).map_err(|e| e.to_string())?;
            // A new registration needs a new local yes to unattended access.
            state::save_unattended(&state::unattended_path(), false).map_err(|e| e.to_string())?;
            println!("Enrolled device {}", enrolled.device_id);
            println!("Key fingerprint {}", enrolled.fingerprint);
            Ok(())
        })
    }

    /// A 12-digit support code for a viewer to enter on the website. Valid for
    /// 10 minutes and single use. The host keeps running separately; this only
    /// asks the server for a code.
    fn invite(path: &std::path::Path) -> Result<(), String> {
        let device_id = registered(path)?;
        let runtime = tokio::runtime::Runtime::new().map_err(|e| e.to_string())?;
        runtime.block_on(async {
            let response = client(Some(device_id))?
                .invite()
                .await
                .map_err(|e| format!("could not create a support code: {e}"))?;
            println!("Support code: {}", response.code);
            println!("Valid for 10 minutes, single use.");
            Ok(())
        })
    }

    /// Start at login, for the person using this PC only (no administrator
    /// rights). Needed for unattended access, which only works while the host
    /// is running.
    fn autostart_cmd(which: &str) -> Result<(), String> {
        match which {
            "on" => {
                let exe = std::env::current_exe().map_err(|e| e.to_string())?;
                let command = autostart::command_line(&exe);
                autostart::enable(autostart::VALUE_NAME, &command).map_err(|e| e.to_string())?;
                println!("RemoteBridge will start at login: {command}");
                Ok(())
            }
            "off" => {
                autostart::disable(autostart::VALUE_NAME).map_err(|e| e.to_string())?;
                println!("RemoteBridge will not start at login.");
                Ok(())
            }
            "status" => {
                match autostart::status(autostart::VALUE_NAME).map_err(|e| e.to_string())? {
                    Some(command) => println!("Starts at login: {command}"),
                    None => println!("Does not start at login."),
                }
                Ok(())
            }
            _ => Err(usage()),
        }
    }

    /// The one running host's claim on this user session, released when the
    /// process ends.
    pub(crate) struct SingleInstance(HANDLE);

    impl Drop for SingleInstance {
        fn drop(&mut self) {
            // SAFETY: a handle this process created.
            let _ = unsafe { CloseHandle(self.0) };
        }
    }

    /// `None` when another host already holds the claim.
    pub(crate) fn claim_instance() -> Option<SingleInstance> {
        // SAFETY: a named mutex in the per-session namespace; the handle is
        // closed in Drop. The error code is read before anything else can
        // overwrite it.
        let (created, already) = unsafe {
            let created = CreateMutexW(None, false, w!("Local\\RemoteBridgeHost"));
            (created, GetLastError() == ERROR_ALREADY_EXISTS)
        };
        let handle = created.ok()?;
        if already {
            // SAFETY: closing the handle we were just given.
            let _ = unsafe { CloseHandle(handle) };
            return None;
        }
        Some(SingleInstance(handle))
    }

    /// `from_open` is the shim's `--open-window`: an already running host is
    /// then the wanted state, not an error.
    fn run(path: &std::path::Path, from_open: bool) -> Result<(), String> {
        let Some(_instance) = claim_instance() else {
            log::info!("RemoteBridge is already running");
            if from_open {
                return Ok(());
            }
            return Err("RemoteBridge is already running; quit it from the tray icon first".into());
        };
        if let Err(e) = state::write_version_marker(env!("CARGO_PKG_VERSION")) {
            log::warn!("could not write rb-host.version beside the exe: {e}");
        }
        let Some(device_id) = registration(path)? else {
            if from_open {
                show_not_registered();
            }
            return Err("this PC is not enrolled yet; run `rb-host enroll <code>` first".into());
        };
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .map_err(|e| e.to_string())?;
        runtime.block_on(serve(device_id))
    }

    fn platform_error(what: &str, e: PlatformError) -> String {
        format!("{what}: {e}")
    }

    async fn serve(device_id: String) -> Result<(), String> {
        let clock: Arc<dyn Clock> = Arc::new(SystemClock::new());
        let identity = HostIdentity::generate().map_err(|e| format!("media identity: {e}"))?;

        // Adapters. The UI owns its own thread; the rest are plain objects.
        let ui = WindowsUi::start().map_err(|e| platform_error("user interface", e))?;
        let capture = DxgiCapture::new().map_err(|e| platform_error("screen capture", e))?;
        let display = capture
            .displays()
            .map_err(|e| platform_error("displays", e))?
            .first()
            .map(|d| d.id)
            .ok_or("no display found")?;
        let input = SharedInjector::new(Box::new(WindowsInput::new(primary_display())));
        let clipboard = SharedClipboard::new(Box::new(WindowsClipboard::new()));

        let (effects, events, _supervisor) = spawn_supervisor(SupervisorConfig {
            identity: identity.clone(),
            input,
            clipboard,
            capture: Box::new(capture),
            system_audio: Some(Box::new(SystemAudio::new())),
            microphone: Some(Box::new(Microphone::new())),
            display,
            udp_ip: "0.0.0.0".into(),
            video_encoder: Arc::new(|| Box::new(OpenH264Encoder::default())),
            audio_encoder: Arc::new(|| Box::new(OpusAudioEncoder::new())),
            credential_attempts: 3,
            credential_retry: std::time::Duration::from_secs(2),
        });

        // The local half of unattended access, chosen from the tray menu.
        let unattended_path = state::unattended_path();
        let unattended = state::load_unattended(&unattended_path).unwrap_or_else(|e| {
            log::warn!("could not read the unattended setting: {e}; treating it as off");
            false
        });

        let manager = SessionManager::new(
            client(Some(device_id))?,
            clock.clone(),
            Box::new(WindowsConsent::new()),
            Box::new(effects),
            keys(),
            HostSettings {
                unattended_opt_in: unattended,
                host_fingerprint: Some(identity.fingerprint().to_owned()),
            },
        );
        let indicators = IndicatorController::new(Box::new(MemoryIndicatorStore::new()), clock);
        let mut runtime = HostRuntime::new(
            manager,
            indicators,
            Box::new(ui.banner()),
            Box::new(ui.tray()),
            Box::new(WindowsHotkeys::new()),
            events,
        )
        .on_settings_changed(Box::new(move |s| {
            if let Err(e) = state::save_unattended(&unattended_path, s.unattended_opt_in) {
                log::warn!("could not save the unattended setting: {e}");
            }
        }));

        log::info!(
            "rb-host {HOST_VERSION} running; quit from the tray icon (or Ctrl+C in a terminal)"
        );
        runtime.startup().await;
        runtime
            .run_until(async {
                let _ = tokio::signal::ctrl_c().await;
            })
            .await;
        log::info!("stopped");
        Ok(())
    }
}

#[cfg(all(test, windows))]
mod instance_tests {
    use super::platform::claim_instance;

    #[test]
    fn only_one_claim_at_a_time() {
        let first = claim_instance().expect("first claim");
        assert!(claim_instance().is_none(), "a second host must be refused");
        drop(first);
        assert!(
            claim_instance().is_some(),
            "free again once the first is gone"
        );
    }
}

#[cfg(not(windows))]
mod platform {
    pub fn attach_console() -> bool {
        true
    }

    pub fn main(_args: &[String]) -> Result<(), String> {
        Err("rb-host runs on Windows 11 only".into())
    }
}

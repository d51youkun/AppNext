//! バックエンド処理（Apple IDログイン・証明書・署名・インストール）。
//! 中核は isideload (https://github.com/nab138/isideload, MIT License)。

use std::path::{Path, PathBuf};
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use futures::FutureExt;
use isideload::anisette::remote_v3::RemoteV3AnisetteProvider;
use isideload::auth::apple_account::{
    AppleAccount, TwoFactorCallbackParams, TwoFactorCallbackResponse,
};
use isideload::dev::certificates::{CertificatesApi, DevelopmentCertificate};
use isideload::dev::developer_session::DeveloperSession;
use isideload::dev::teams::{DeveloperTeam, TeamsApi};
use isideload::sideload::builder::{ExtensionsBehavior, ExtensionsBehaviorSelection, MaxCertsBehavior};
use isideload::sideload::cert_identity::CertificateIdentity;
use isideload::sideload::sideloader::Sideloader;
use isideload::sideload::{SideloaderBuilder, TeamSelection};
use isideload::util::callbacks::{ExtensionsBehaviorCallbackBox, MaxCertsCallbackBox};
use isideload::util::storage::SideloadingStorage;

use crate::extcert;
use crate::library::{self, InstallMethod, LibraryItem};
use crate::pairing::{self, DeviceInfo, InstalledApp};


/// macOSではキーチェーン、それ以外ではファイル保存を使う。
fn make_storage() -> Box<dyn SideloadingStorage> {
    #[cfg(target_os = "macos")]
    {
        Box::new(isideload::util::keyring_storage::KeyringStorage::new(
            "appnext-loader".to_string(),
        ))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Box::new(isideload::util::fs_storage::FsStorage::new(
            crate::library::app_support_dir(),
        ))
    }
}

pub type SideloaderT = Sideloader<MaxCertsCallbackBox, ExtensionsBehaviorCallbackBox>;

#[derive(Debug, Clone)]
pub struct TeamInfo {
    pub name: String,
    pub team_id: String,
}

#[derive(Debug, Clone)]
pub struct CertInfo {
    pub name: String,
    pub machine_name: String,
    pub serial_number: String,
    pub expiration: String,
}

pub enum TwoFactorChoice {
    Submit(String),
    Resend,
    SendToDevices,
    SendSms(u32),
    Cancel,
}

pub enum Event {
    Log(String),
    Progress(f32),
    Busy(bool),
    LoggedIn(String),
    Teams(Vec<TeamInfo>),
    Certs(Vec<CertInfo>),
    Devices(Vec<DeviceInfo>),
    InstalledApps(Vec<InstalledApp>),
    LibraryChanged,
    JitProcesses(Vec<crate::jit::JitProcess>),
    JitState(String),
    TwoFactor {
        message: String,
        numbers: Vec<(u32, String)>,
        reply: Sender<TwoFactorChoice>,
    },
    MaxCerts {
        certs: Vec<CertInfo>,
        reply: Sender<Option<Vec<String>>>,
    },
}

pub struct Shared {
    pub sideloader: Mutex<Option<SideloaderT>>,
    pub tx: Sender<Event>,
    /// JIT スクリプト実行の中止フラグ（UIの中止ボタンから立てる）
    pub jit_cancel: Arc<std::sync::atomic::AtomicBool>,
}

impl Shared {
    pub fn log(&self, message: impl Into<String>) {
        let _ = self.tx.send(Event::Log(message.into()));
    }
    pub fn progress(&self, value: f32) {
        let _ = self.tx.send(Event::Progress(value.clamp(0.0, 1.0)));
    }
    fn take_sideloader(&self) -> Result<SideloaderT, String> {
        self.sideloader
            .lock()
            .unwrap()
            .take()
            .ok_or_else(|| "Apple IDでログインしていません".to_string())
    }
    fn put_sideloader(&self, sideloader: SideloaderT) {
        *self.sideloader.lock().unwrap() = Some(sideloader);
    }
}

/// TeamSelection::PromptOnce は関数ポインタのため、選択チームはグローバルに置く。
static SELECTED_TEAM: OnceLock<Mutex<Option<String>>> = OnceLock::new();

pub fn set_selected_team(team_id: Option<String>) {
    let cell = SELECTED_TEAM.get_or_init(|| Mutex::new(None));
    *cell.lock().unwrap() = team_id;
}

fn team_selection_prompt(teams: &Vec<DeveloperTeam>) -> Option<String> {
    if let Some(cell) = SELECTED_TEAM.get() {
        if let Some(selected) = cell.lock().unwrap().clone() {
            if teams.iter().any(|t| t.team_id == selected) {
                return Some(selected);
            }
        }
    }
    teams.first().map(|t| t.team_id.clone())
}

fn cert_info(cert: &DevelopmentCertificate) -> CertInfo {
    CertInfo {
        name: cert.name.clone().unwrap_or_default(),
        machine_name: cert.machine_name.clone().unwrap_or_default(),
        serial_number: cert.serial_number.clone().unwrap_or_default(),
        expiration: cert
            .expiration_date
            .as_ref()
            .map(|d| format!("{d:?}"))
            .unwrap_or_default(),
    }
}

fn make_max_certs_callback(tx: Sender<Event>) -> MaxCertsCallbackBox {
    Box::new(move |certs: Vec<DevelopmentCertificate>| {
        let tx = tx.clone();
        Box::pin(async move {
            let (reply_tx, reply_rx) = std::sync::mpsc::channel::<Option<Vec<String>>>();
            let infos: Vec<CertInfo> = certs.iter().map(cert_info).collect();
            if tx
                .send(Event::MaxCerts {
                    certs: infos,
                    reply: reply_tx,
                })
                .is_err()
            {
                return Ok(None);
            }
            // GUI側の選択を待つ（最大5分）
            let result = reply_rx.recv_timeout(Duration::from_secs(300));
            Ok(result.unwrap_or(None))
        })
    })
}

pub fn spawn<F>(shared: Arc<Shared>, task: F)
where
    F: std::future::Future<Output = Result<(), String>> + Send + 'static,
{
    std::thread::spawn(move || {
        let _ = shared.tx.send(Event::Busy(true));
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build();
        let result = match runtime {
            Ok(rt) => rt.block_on(task),
            Err(e) => Err(format!("ランタイムを作れません: {e}")),
        };
        match result {
            Ok(()) => {}
            Err(message) => shared.log(format!("エラー: {message}")),
        }
        shared.progress(0.0);
        let _ = shared.tx.send(Event::Busy(false));
    });
}

pub async fn login(
    shared: Arc<Shared>,
    email: String,
    password: String,
    anisette_url: String,
    save_password: bool,
) -> Result<(), String> {
    let email = email.trim().to_lowercase();
    if email.is_empty() || password.is_empty() {
        return Err("Apple IDとパスワードを入力してください".to_string());
    }
    let url = if anisette_url.starts_with("http") {
        anisette_url.clone()
    } else {
        format!("https://{anisette_url}")
    };
    shared.log(format!("Apple IDでログイン中… (anisette: {url})"));

    let tx = shared.tx.clone();
    let two_factor = move |params: TwoFactorCallbackParams| {
        let tx = tx.clone();
        async move {
            let (reply_tx, reply_rx) = std::sync::mpsc::channel::<TwoFactorChoice>();
            let message = if params.unknown {
                "前回の2要素認証に失敗しました。別の方法を選んでください。".to_string()
            } else if params.sms {
                "SMSで送られた確認コードを入力してください。".to_string()
            } else {
                "iPad/iPhoneに表示された確認コードを入力してください。".to_string()
            };
            let numbers: Vec<(u32, String)> = params
                .numbers
                .iter()
                .map(|n| (n.id, n.number_with_dial_code.clone()))
                .collect();
            if tx
                .send(Event::TwoFactor {
                    message,
                    numbers,
                    reply: reply_tx,
                })
                .is_err()
            {
                return Ok(TwoFactorCallbackResponse::SubmitCode(String::new()));
            }
            let choice = reply_rx
                .recv_timeout(Duration::from_secs(300))
                .unwrap_or(TwoFactorChoice::Cancel);
            Ok(match choice {
                TwoFactorChoice::Submit(code) => TwoFactorCallbackResponse::SubmitCode(code),
                TwoFactorChoice::Resend => TwoFactorCallbackResponse::ResendCode,
                TwoFactorChoice::SendToDevices => TwoFactorCallbackResponse::SendToDevices,
                TwoFactorChoice::SendSms(id) => TwoFactorCallbackResponse::SendSms(id),
                TwoFactorChoice::Cancel => TwoFactorCallbackResponse::SubmitCode(String::new()),
            })
        }
        .boxed()
    };

    let provider = RemoteV3AnisetteProvider::default_provider()
        .map_err(|e| format!("anisetteプロバイダを作れません: {e}"))?
        .set_serial_number("0".to_string())
        .set_storage(make_storage())
        .set_url(&url);

    let mut account = AppleAccount::builder(&email)
        .anisette_provider(provider)
        .login(&password, Box::new(two_factor))
        .await
        .map_err(|e| format!("ログインに失敗しました: {e}"))?;
    shared.log("ログイン成功。開発者セッションを作成中…");

    let dev_session = DeveloperSession::from_account(&mut account)
        .await
        .map_err(|e| format!("開発者セッションを作れません: {e}"))?;

    let sideloader = SideloaderBuilder::new(dev_session, email.clone())
        .machine_name("AppNext Loader".to_string())
        .storage(make_storage())
        .team_selection(TeamSelection::PromptOnce(team_selection_prompt))
        .extensions_behavior(ExtensionsBehaviorSelection::Fixed(
            ExtensionsBehavior::ReuseMain,
        ))
        .max_certs_behavior(MaxCertsBehavior::Prompt(make_max_certs_callback(
            shared.tx.clone(),
        )))
        .build();
    shared.put_sideloader(sideloader);

    if save_password {
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        match keyring::Entry::new("appnext-loader", &email) {
            Ok(entry) => {
                if entry.set_password(&password).is_ok() {
                    shared.log("パスワードをキーチェーンに保存しました");
                }
            }
            Err(e) => shared.log(format!("パスワードを保存できませんでした: {e}")),
        }
    }
    let _ = shared.tx.send(Event::LoggedIn(email));
    refresh_teams_and_certs(shared).await
}

pub fn saved_password(email: &str) -> Option<String> {
    #[cfg(any(target_os = "macos", target_os = "windows"))]
    {
        keyring::Entry::new("appnext-loader", &email.trim().to_lowercase())
            .ok()
            .and_then(|entry| entry.get_password().ok())
    }
    #[cfg(not(any(target_os = "macos", target_os = "windows")))]
    {
        let _ = email;
        None
    }
}

pub async fn refresh_teams_and_certs(shared: Arc<Shared>) -> Result<(), String> {
    let mut sideloader = shared.take_sideloader()?;
    let result = async {
        let teams = sideloader
            .get_dev_session()
            .list_teams()
            .await
            .map_err(|e| format!("チーム一覧を取得できません: {e}"))?;
        let team_infos: Vec<TeamInfo> = teams
            .iter()
            .map(|t| TeamInfo {
                name: t.name.clone().unwrap_or_default(),
                team_id: t.team_id.clone(),
            })
            .collect();
        let _ = shared.tx.send(Event::Teams(team_infos));
        let team = sideloader
            .get_team()
            .await
            .map_err(|e| format!("チームを選べません: {e}"))?;
        shared.log(format!(
            "チーム: {} ({})",
            team.name.as_deref().unwrap_or(""),
            team.team_id
        ));
        let certs = sideloader
            .get_dev_session()
            .list_ios_certs(&team)
            .await
            .map_err(|e| format!("証明書一覧を取得できません: {e}"))?;
        let _ = shared
            .tx
            .send(Event::Certs(certs.iter().map(cert_info).collect()));
        Ok::<(), String>(())
    }
    .await;
    shared.put_sideloader(sideloader);
    result
}

/// 証明書を取り出して .p12 として書き出す（無ければ新規作成）。
pub async fn export_certificate(
    shared: Arc<Shared>,
    save_path: PathBuf,
    p12_password: String,
) -> Result<(), String> {
    let mut sideloader = shared.take_sideloader()?;
    let result = async {
        let team = sideloader
            .get_team()
            .await
            .map_err(|e| format!("チームを選べません: {e}"))?;
        let email = sideloader.get_email().to_string();
        let storage = make_storage();
        let behavior = MaxCertsBehavior::Prompt(make_max_certs_callback(shared.tx.clone()));
        shared.log("証明書を取得／作成中…");
        let identity = CertificateIdentity::retrieve(
            "AppNext Loader",
            &email,
            sideloader.get_dev_session(),
            &team,
            storage.as_ref(),
            &behavior,
        )
        .await
        .map_err(|e| format!("証明書を取得できません: {e}"))?;
        // AltStore/SideStoreへ取り込む場合は machine_id がパスワードになる慣習がある
        let password = if p12_password.is_empty() {
            identity.machine_id.clone()
        } else {
            p12_password.clone()
        };
        let p12 = identity
            .as_p12(&password)
            .await
            .map_err(|e| format!(".p12を作れません: {e}"))?;
        std::fs::write(&save_path, &p12).map_err(|e| format!(".p12を書けません: {e}"))?;
        shared.log(format!(
            "証明書を書き出しました: {}（シリアル {}, パスワードは{}）",
            save_path.display(),
            identity.get_serial_number(),
            if p12_password.is_empty() {
                "machine ID（AltStore取り込み用）"
            } else {
                "入力したもの"
            }
        ));
        Ok::<(), String>(())
    }
    .await;
    shared.put_sideloader(sideloader);
    if result.is_ok() {
        let _ = refresh_teams_and_certs(shared.clone()).await;
    }
    result
}

pub async fn revoke_certificate(shared: Arc<Shared>, serial_number: String) -> Result<(), String> {
    let mut sideloader = shared.take_sideloader()?;
    let result = async {
        let team = sideloader
            .get_team()
            .await
            .map_err(|e| format!("チームを選べません: {e}"))?;
        sideloader
            .get_dev_session()
            .revoke_development_cert(&team, &serial_number, None)
            .await
            .map_err(|e| format!("証明書を取り消せません: {e}"))?;
        shared.log(format!("証明書を取り消しました: {serial_number}"));
        Ok::<(), String>(())
    }
    .await;
    shared.put_sideloader(sideloader);
    if result.is_ok() {
        let _ = refresh_teams_and_certs(shared.clone()).await;
    }
    result
}

pub async fn refresh_devices(shared: Arc<Shared>) -> Result<(), String> {
    let devices = pairing::list_devices().await?;
    if devices.is_empty() {
        shared.log(format!("デバイスが見つかりません。iPadをUSB接続し、「信頼」を押してください。{}", pairing::TRUST_GUIDANCE));
    } else {
        shared.log(format!("デバイス {} 台が見つかりました", devices.len()));
    }
    let _ = shared.tx.send(Event::Devices(devices));
    Ok(())
}

pub async fn refresh_installed_apps(shared: Arc<Shared>, udid: String) -> Result<(), String> {
    let apps = pairing::list_installed_apps(&udid).await?;
    let _ = shared.tx.send(Event::InstalledApps(apps));
    Ok(())
}

/// Apple ID署名でIPAをインストール（リフレッシュも同じ経路）。
pub async fn install_with_apple_id(
    shared: Arc<Shared>,
    device: DeviceInfo,
    ipa_path: PathBuf,
    place_pairing: bool,
) -> Result<(), String> {
    let info = library::read_ipa_info(&ipa_path)?;
    shared.log(format!(
        "インストール開始: {} {} ({}) → {}",
        info.name, info.version, info.bundle_id, device.name
    ));
    let pairing_bytes = if place_pairing {
        match pairing::generate_pairing_file(&device).await {
            Ok(bytes) => {
                shared.log("ペアリングファイルを生成しました");
                Some(bytes)
            }
            Err(e) => {
                shared.log(format!("ペアリングファイル生成をスキップ: {e}"));
                None
            }
        }
    } else {
        None
    };

    let provider = pairing::provider_for(&device.udid).await?;
    let mut sideloader = shared.take_sideloader()?;
    let tx = shared.tx.clone();
    let result = sideloader
        .install_app(
            &provider,
            ipa_path.clone(),
            true,
            Some(move |progress: f32| {
                let tx = tx.clone();
                async move {
                    let _ = tx.send(Event::Progress(progress));
                }
            }),
            pairing_bytes.as_deref(),
        )
        .await
        .map_err(|e| format!("インストールに失敗しました: {e}"));
    shared.put_sideloader(sideloader);
    result?;
    shared.progress(1.0);
    shared.log(format!("インストール完了: {}", info.name));

    if let Err(e) = library::store_in_library(&ipa_path, &info, InstallMethod::AppleId, &device.udid)
    {
        shared.log(format!("ライブラリ保存をスキップ: {e}"));
    } else {
        let _ = shared.tx.send(Event::LibraryChanged);
    }

    if let Some(bytes) = pairing_bytes {
        place_pairing_into_known_apps(&shared, &device, &bytes).await;
    }
    let _ = refresh_installed_apps(shared.clone(), device.udid.clone()).await;
    Ok(())
}

async fn place_pairing_into_known_apps(shared: &Arc<Shared>, device: &DeviceInfo, bytes: &[u8]) {
    match pairing::list_installed_apps(&device.udid).await {
        Ok(apps) => {
            let targets = pairing::pairing_targets(&apps);
            if targets.is_empty() {
                shared.log("ペアリング配置先（AppNext等）が見つかりませんでした");
            }
            for (name, bundle_id, path) in targets {
                match pairing::place_pairing_file(&device.udid, &bundle_id, &path, bytes).await {
                    Ok(()) => shared.log(format!("ペアリングファイルを {name} に配置しました")),
                    Err(e) => shared.log(format!("{name} へのペアリング配置に失敗: {e}")),
                }
            }
        }
        Err(e) => shared.log(format!("インストール済みアプリ確認に失敗: {e}")),
    }
}

/// AppNext最新版をソースから取得してインストールする。
pub async fn install_latest_appnext(
    shared: Arc<Shared>,
    device: DeviceInfo,
) -> Result<(), String> {
    shared.log("AppNextソースから最新版を確認中…");
    let source_url = "https://raw.githubusercontent.com/d51youkun/AppNext/main/source/apps.json";
    let (version, download_url) = tokio::task::spawn_blocking(move || {
        let mut response = ureq::get(source_url)
            .call()
            .map_err(|e| format!("ソースを取得できません: {e}"))?;
        let json: serde_json::Value = response
            .body_mut()
            .read_json()
            .map_err(|e| format!("ソースJSONを解析できません: {e}"))?;
        let apps = json
            .get("apps")
            .and_then(|v| v.as_array())
            .ok_or_else(|| "ソースに apps がありません".to_string())?;
        for app in apps {
            let bundle = app
                .get("bundleIdentifier")
                .and_then(|v| v.as_str())
                .unwrap_or("");
            let name = app.get("name").and_then(|v| v.as_str()).unwrap_or("");
            if bundle == "com.kdt.livecontainer" || name == "AppNext" {
                let versions = app
                    .get("versions")
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| "AppNextの versions がありません".to_string())?;
                let first = versions
                    .first()
                    .ok_or_else(|| "AppNextのバージョンがありません".to_string())?;
                let version = first
                    .get("version")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let url = first
                    .get("downloadURL")
                    .and_then(|v| v.as_str())
                    .ok_or_else(|| "downloadURL がありません".to_string())?
                    .to_string();
                return Ok::<(String, String), String>((version, url));
            }
        }
        Err("ソースにAppNextが見つかりません".to_string())
    })
    .await
    .map_err(|e| e.to_string())??;

    shared.log(format!("AppNext {version} をダウンロード中…"));
    let cache_dir = library::app_support_dir().join("cache");
    std::fs::create_dir_all(&cache_dir).map_err(|e| e.to_string())?;
    let ipa_path = cache_dir.join(format!("AppNext-{version}.ipa"));
    let download_path = ipa_path.clone();
    tokio::task::spawn_blocking(move || {
        let mut response = ureq::get(&download_url)
            .call()
            .map_err(|e| format!("IPAをダウンロードできません: {e}"))?;
        let mut reader = response.body_mut().as_reader();
        let mut file = std::fs::File::create(&download_path)
            .map_err(|e| format!("IPAを保存できません: {e}"))?;
        std::io::copy(&mut reader, &mut file)
            .map_err(|e| format!("IPAを保存できません: {e}"))?;
        Ok::<(), String>(())
    })
    .await
    .map_err(|e| e.to_string())??;

    install_with_apple_id(shared, device, ipa_path, true).await
}

/// 外部証明書パッケージで署名してインストール（Apple IDログイン不要）。
pub async fn install_with_external_cert(
    shared: Arc<Shared>,
    device: DeviceInfo,
    ipa_path: PathBuf,
    package: extcert::ExternalCertPackage,
) -> Result<(), String> {
    let info = library::read_ipa_info(&ipa_path)?;
    shared.log(format!(
        "外部証明書でインストール開始: {} {} ({}) → {}",
        info.name, info.version, info.bundle_id, device.name
    ));
    let log_tx = shared.tx.clone();
    let signed_app = {
        let ipa_path = ipa_path.clone();
        let package = package.clone();
        tokio::task::spawn_blocking(move || {
            extcert::sign_ipa_with_external_cert(&ipa_path, &package, &|message| {
                let _ = log_tx.send(Event::Log(message));
            })
        })
        .await
        .map_err(|e| e.to_string())??
    };
    shared.progress(0.5);
    let provider = pairing::provider_for(&device.udid).await?;
    let tx = shared.tx.clone();
    isideload::sideload::install::install_app(&provider, &signed_app, move |pct| {
        let _ = tx.send(Event::Progress(0.5 + (pct as f32 / 100.0) * 0.5));
    })
    .await
    .map_err(|e| format!("インストールに失敗しました: {e}"))?;
    shared.progress(1.0);
    shared.log(format!("インストール完了: {}", info.name));

    // リフレッシュ用にIPAと証明書パッケージを控える
    match library::store_in_library(&ipa_path, &info, InstallMethod::ExternalCert, &device.udid) {
        Ok(item) => {
            let dir = library::external_cert_dir(&item.bundle_id);
            if let Err(e) = extcert::save_package(&dir, &package) {
                shared.log(format!("証明書パッケージの保存をスキップ: {e}"));
            }
            let _ = shared.tx.send(Event::LibraryChanged);
        }
        Err(e) => shared.log(format!("ライブラリ保存をスキップ: {e}")),
    }
    let _ = refresh_installed_apps(shared.clone(), device.udid.clone()).await;
    Ok(())
}

/// ライブラリ項目のリフレッシュ（再署名＋再インストール）。
pub async fn refresh_library_item(
    shared: Arc<Shared>,
    device: DeviceInfo,
    item: LibraryItem,
) -> Result<(), String> {
    let ipa_path = library::library_ipa_path(&item);
    if !ipa_path.exists() {
        return Err(format!("ライブラリのIPAが見つかりません: {}", ipa_path.display()));
    }
    shared.log(format!("リフレッシュ開始: {}", item.name));
    match item.method {
        InstallMethod::AppleId => {
            install_with_apple_id(shared, device, ipa_path, false).await
        }
        InstallMethod::ExternalCert => {
            let package = extcert::load_saved_package(&library::external_cert_dir(&item.bundle_id))?;
            install_with_external_cert(shared, device, ipa_path, package).await
        }
    }
}

pub async fn export_pairing_file(
    shared: Arc<Shared>,
    device: DeviceInfo,
    save_path: PathBuf,
) -> Result<(), String> {
    let bytes = pairing::generate_pairing_file(&device).await?;
    std::fs::write(&save_path, &bytes).map_err(|e| format!("ペアリングファイルを書けません: {e}"))?;
    shared.log(format!(
        "ペアリングファイルを書き出しました: {}",
        save_path.display()
    ));
    Ok(())
}

pub async fn place_pairing(
    shared: Arc<Shared>,
    device: DeviceInfo,
    bundle_id: String,
    path: String,
    name: String,
) -> Result<(), String> {
    let bytes = pairing::generate_pairing_file(&device).await?;
    pairing::place_pairing_file(&device.udid, &bundle_id, &path, &bytes).await?;
    shared.log(format!("ペアリングファイルを {name} に配置しました"));
    Ok(())
}

pub fn file_name(path: &Path) -> String {
    path.file_name()
        .map(|n| n.to_string_lossy().to_string())
        .unwrap_or_else(|| path.display().to_string())
}

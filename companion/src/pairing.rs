//! ペアリングファイル生成と配置。
//! 方式は iLoader (https://github.com/nab138/iloader, MIT License) の
//! pairing.rs を参考に、本アプリ用に書き直したもの。

use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;

use idevice::{
    IdeviceService,
    afc::AfcClient,
    house_arrest::HouseArrestClient,
    installation_proxy::InstallationProxyClient,
    lockdown::LockdownClient,
    provider::IdeviceProvider,
    remote_pairing::{RemotePairingLockdownService, RpPairingFile},
    usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection},
};
use plist_macro::{plist, plist_to_xml_bytes};

use crate::library::app_support_dir;

#[derive(Debug, Clone)]
pub struct DeviceInfo {
    pub name: String,
    pub udid: String,
    pub connection_type: String,
    pub version: String,
}

#[derive(Debug, Clone)]
pub struct InstalledApp {
    pub name: String,
    pub bundle_id: String,
    pub version: String,
    /// CFBundleExecutable（実行中プロセス名との照合用）
    pub executable: String,
    /// get-task-allow=true（＝署名して入れた、JIT可能なアプリ）
    pub get_task_allow: bool,
    /// Entitlements辞書自体を取得できたか（判定可否の区別用）
    pub entitlements_known: bool,
}

/// 「信頼」の通知が来ない場合の案内（JIT画面・接続エラーで共用）。
pub const TRUST_GUIDANCE: &str = "信頼の通知が来ないとき: ①すでに信頼済みなら通知は出ないのが正常です。そのまま進めてください。②出ていない場合は、USBで接続し、iPadのロックを解除して、MacのFinderでiPadを選ぶと信頼ダイアログが出ます。③「信頼しない」を押した場合や出ない場合は、iPadの「設定 > 一般 > 転送またはiPadをリセット > リセット > 位置情報とプライバシーをリセット」→USBを抜き差しして再接続してください。④MacでLoaderが開けない場合は、アプリを右クリック→「開く」、または「設定 > プライバシーとセキュリティ > このまま開く」を押してください。";

/// ペアリングファイル配置先（表示名 → Documents配下の相対パス、;区切りで複数可）
pub const PAIRING_TARGETS: &[(&str, &str)] = &[
    ("AppNext", "SideStore/Documents/ALTPairingFile.mobiledevicepairing"),
    ("LiveContainer", "SideStore/Documents/ALTPairingFile.mobiledevicepairing"),
    (
        "SideStore",
        "ALTPairingFile.mobiledevicepairing;PairingFile_RemoteRP.plist;PairingFile_Lockdown.plist",
    ),
    ("StikDebug", "pairingFile.plist"),
    ("Feather", "pairingFile.plist"),
];

pub async fn list_devices() -> Result<Vec<DeviceInfo>, String> {
    let mut usbmuxd = UsbmuxdConnection::default()
        .await
        .map_err(|e| format!("usbmuxdに接続できません（iPadをUSB接続し、Finderで信頼済みにしてください）: {e:?}。{TRUST_GUIDANCE}"))?;
    let devs = usbmuxd
        .get_devices()
        .await
        .map_err(|e| format!("デバイス一覧を取得できません: {e:?}"))?;
    let addr = UsbmuxdAddr::from_env_var().map_err(|e| format!("usbmuxdアドレスが不正です: {e:?}"))?;
    let mut result = Vec::new();
    for d in &devs {
        let provider = d.to_provider(addr.clone(), "appnext-loader");
        let connection_type = match d.connection_type {
            Connection::Usb => "USB",
            Connection::Network(_) => "Wi-Fi",
            Connection::Unknown(_) => "不明",
        }
        .to_string();
        let (mut name, mut version) = (String::new(), String::new());
        if let Ok(mut lc) = LockdownClient::connect(&provider).await {
            if let Ok(v) = lc.get_value(Some("DeviceName"), None).await {
                name = v.as_string().unwrap_or("").to_string();
            }
            if let Ok(v) = lc.get_value(Some("ProductVersion"), None).await {
                version = v.as_string().unwrap_or("").to_string();
            }
        }
        if name.is_empty() {
            name = d.udid.clone();
        }
        result.push(DeviceInfo {
            name,
            udid: d.udid.clone(),
            connection_type,
            version,
        });
    }
    Ok(result)
}

pub async fn provider_for(
    udid: &str,
) -> Result<idevice::provider::UsbmuxdProvider, String> {
    let mut usbmuxd = UsbmuxdConnection::default()
        .await
        .map_err(|e| format!("usbmuxdに接続できません: {e:?}"))?;
    let device = usbmuxd
        .get_device(udid)
        .await
        .map_err(|e| format!("デバイスが見つかりません（接続を確認してください）: {e:?}"))?;
    let addr = UsbmuxdAddr::from_env_var().map_err(|e| format!("usbmuxdアドレスが不正です: {e:?}"))?;
    Ok(device.to_provider(addr, "appnext-loader"))
}

fn pairing_cache_dir() -> PathBuf {
    app_support_dir().join("pairing")
}

fn host_label(udid: &str) -> String {
    let dir = pairing_cache_dir();
    let _ = fs::create_dir_all(&dir);
    let path = dir.join(format!("host_label_{udid}.txt"));
    if let Ok(existing) = fs::read_to_string(&path) {
        let trimmed = existing.trim().to_string();
        if !trimmed.is_empty() {
            return trimmed;
        }
    }
    let id = uuid::Uuid::new_v4().simple().to_string();
    let label = format!("appnext-loader-{}", &id[..6]);
    let _ = fs::write(&path, &label);
    label
}

async fn generate_lockdown_plist(
    device: &DeviceInfo,
    provider: &dyn IdeviceProvider,
    usbmuxd: &mut UsbmuxdConnection,
) -> Result<plist::Value, String> {
    let mut pairing_file = usbmuxd
        .get_pair_record(&device.udid)
        .await
        .map_err(|e| format!("ペアリングレコードを取得できません（iPadで「信頼」を押してください）: {e:?}"))?;
    pairing_file.udid = Some(device.udid.clone());

    let mut lc = LockdownClient::connect(provider)
        .await
        .map_err(|e| format!("lockdownに接続できません: {e:?}"))?;
    lc.start_session(&pairing_file)
        .await
        .map_err(|e| format!("lockdownセッションを開始できません: {e:?}"))?;

    let is_apple_tv = lc
        .get_value(Some("ProductType"), None)
        .await
        .ok()
        .and_then(|v| v.as_string().map(str::to_string))
        .is_some_and(|p| p.starts_with("AppleTV"));
    if !is_apple_tv {
        let _ = lc
            .set_value(
                "EnableWifiDebugging",
                true.into(),
                Some("com.apple.mobile.wireless_lockdown"),
            )
            .await;
    }

    let bytes = pairing_file
        .serialize()
        .map_err(|e| format!("ペアリングファイルを直列化できません: {e:?}"))?;
    plist::Value::from_reader_xml(std::io::Cursor::new(bytes))
        .map_err(|e| format!("ペアリングplistを解析できません: {e}"))
}

async fn generate_rppairing(
    provider: &dyn IdeviceProvider,
    hostname: &str,
) -> Result<Vec<u8>, String> {
    let service = RemotePairingLockdownService::connect(provider)
        .await
        .map_err(|e| format!("RemotePairingサービスに接続できません: {e:?}"))?;
    let mut client = service
        .into_client(hostname)
        .map_err(|e| format!("RemotePairingクライアントを作れません: {e:?}"))?;
    let mut pairing_file = RpPairingFile::generate(hostname);
    client
        .connect(&mut pairing_file, async || "000000".to_string())
        .await
        .map_err(|e| format!("RemotePairingに失敗しました: {e:?}"))?;
    Ok(pairing_file.to_bytes())
}

fn version_below(version: &str, major: u32, minor: u32) -> bool {
    let mut parts = version.split('.');
    let parse = |s: Option<&str>| {
        s.and_then(|x| {
            let digits: String = x.chars().take_while(|c| c.is_ascii_digit()).collect();
            digits.parse::<u32>().ok()
        })
        .unwrap_or(0)
    };
    (parse(parts.next()), parse(parts.next())) < (major, minor)
}

/// lockdown + RemotePairing を統合したペアリングファイル（plist XML）を生成する。
/// RemotePairing分はキャッシュし、再生成のたびに端末側の確認が出ないようにする。
pub async fn generate_pairing_file(device: &DeviceInfo) -> Result<Vec<u8>, String> {
    let provider = provider_for(&device.udid).await?;
    let mut usbmuxd = UsbmuxdConnection::default()
        .await
        .map_err(|e| format!("usbmuxdに接続できません: {e:?}"))?;
    let lockdown_plist = generate_lockdown_plist(device, &provider, &mut usbmuxd).await?;

    if version_below(&device.version, 17, 4) {
        let dict = lockdown_plist
            .as_dictionary()
            .cloned()
            .ok_or_else(|| "lockdown plistが辞書形式ではありません".to_string())?;
        return Ok(plist_to_xml_bytes(&dict));
    }

    let dir = pairing_cache_dir();
    let _ = fs::create_dir_all(&dir);
    let cache_path = dir.join(format!("rppairing_{}.plist", device.udid));
    let rp_bytes = if let Ok(cached) = fs::read(&cache_path) {
        if plist::Value::from_reader_xml(std::io::Cursor::new(&cached)).is_ok() {
            cached
        } else {
            let generated = generate_rppairing(&provider, &host_label(&device.udid)).await?;
            let _ = fs::write(&cache_path, &generated);
            generated
        }
    } else {
        let generated = generate_rppairing(&provider, &host_label(&device.udid)).await?;
        let _ = fs::write(&cache_path, &generated);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&cache_path, fs::Permissions::from_mode(0o600));
        }
        generated
    };
    let rp_plist = plist::Value::from_reader_xml(std::io::Cursor::new(&rp_bytes))
        .map_err(|e| format!("RemotePairing plistを解析できません: {e}"))?;

    let merged = plist!(dict {
        :< lockdown_plist,
        :< rp_plist,
    });
    Ok(plist_to_xml_bytes(&merged))
}

pub async fn list_installed_apps(udid: &str) -> Result<Vec<InstalledApp>, String> {
    let provider = provider_for(udid).await?;
    let mut client = InstallationProxyClient::connect(&provider)
        .await
        .map_err(|e| format!("installation_proxyに接続できません: {e:?}"))?;
    let apps = client
        .get_apps(Some("User"), None)
        .await
        .map_err(|e| format!("インストール済みアプリを取得できません: {e:?}"))?;
    let mut result = Vec::new();
    for (bundle_id, app) in apps {
        let dict = app.as_dictionary();
        let name = dict
            .and_then(|d| {
                d.get("CFBundleDisplayName")
                    .and_then(|v| v.as_string())
                    .or_else(|| d.get("CFBundleName").and_then(|v| v.as_string()))
            })
            .unwrap_or("")
            .to_string();
        let version = dict
            .and_then(|d| d.get("CFBundleShortVersionString"))
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_string();
        let executable = dict
            .and_then(|d| d.get("CFBundleExecutable"))
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_string();
        // installation_proxy Lookup の Entitlements で
        // get-task-allow を判定する（署名して入れたアプリだけがJIT可能）。
        let entitlements = dict.and_then(|d| d.get("Entitlements"));
        let entitlements_known = entitlements.is_some();
        let get_task_allow = entitlements
            .and_then(|v| v.as_dictionary())
            .and_then(|d| d.get("get-task-allow"))
            .and_then(|v| v.as_boolean())
            .unwrap_or(false);
        result.push(InstalledApp {
            name: if name.is_empty() { bundle_id.clone() } else { name },
            bundle_id,
            version,
            executable,
            get_task_allow,
            entitlements_known,
        });
    }
    result.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(result)
}

/// ペアリングファイルを対象アプリのDocumentsへ配置する。
pub async fn place_pairing_file(
    udid: &str,
    bundle_id: &str,
    relative_paths: &str,
    pairing: &[u8],
) -> Result<(), String> {
    let provider = provider_for(udid).await?;
    let house_arrest = HouseArrestClient::connect(&provider)
        .await
        .map_err(|e| format!("house_arrestに接続できません: {e:?}"))?;
    let mut afc = house_arrest
        .vend_documents(bundle_id.to_string())
        .await
        .map_err(|e| format!("対象アプリのDocumentsを開けません（ファイル共有が有効なアプリのみ）: {e:?}"))?;
    for path in relative_paths.split(';').map(|s| s.trim()).filter(|s| !s.is_empty()) {
        place_one(&mut afc, path, pairing).await?;
    }
    Ok(())
}

async fn place_one(afc: &mut AfcClient, path: &str, pairing: &[u8]) -> Result<(), String> {
    if let Some((dir, _)) = path.rsplit_once('/') {
        let _ = afc.mk_dir(format!("/Documents/{dir}")).await;
    }
    let mut file = afc
        .open(
            format!("/Documents/{path}"),
            idevice::afc::opcode::AfcFopenMode::Wr,
        )
        .await
        .map_err(|e| format!("配置先ファイルを開けません ({path}): {e:?}"))?;
    file.write_entire(pairing)
        .await
        .map_err(|e| format!("ペアリングファイルを書けません: {e:?}"))?;
    file.close()
        .await
        .map_err(|e| format!("ファイルを閉じられません: {e:?}"))?;
    Ok(())
}

/// インストール済みアプリからペアリング配置対象を探す。
pub fn pairing_targets(installed: &[InstalledApp]) -> Vec<(String, String, String)> {
    let mut by_name: HashMap<String, String> = HashMap::new();
    for app in installed {
        by_name.entry(app.name.clone()).or_insert_with(|| app.bundle_id.clone());
    }
    let mut result = Vec::new();
    for (name, path) in PAIRING_TARGETS {
        if let Some(bundle_id) = by_name.get(*name) {
            // Display names use AppNext branding even when the
            // installed app still carries an older display name.
            let display = match *name {
                "LiveContainer" => "AppNext",
                "SideStore" => "AppNextStore",
                other => other,
            };
            result.push((display.to_string(), bundle_id.clone(), path.to_string()));
        }
    }
    result
}

//! ローカルライブラリ（インストール済みIPAの控えとメタデータ）。
//! リフレッシュはここに保存したIPAを再署名・再インストールすることで行う。

use serde::{Deserialize, Serialize};
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

pub fn app_support_dir() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        PathBuf::from(home)
            .join("Library")
            .join("Application Support")
            .join("AppNextLoader")
    } else {
        std::env::temp_dir().join("AppNextLoader")
    }
}

pub fn library_dir() -> PathBuf {
    app_support_dir().join("library")
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub enum InstallMethod {
    AppleId,
    ExternalCert,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LibraryItem {
    pub name: String,
    pub bundle_id: String,
    pub version: String,
    pub ipa_file: String,
    pub method: InstallMethod,
    pub installed_at: String,
    pub device_udid: String,
}

#[derive(Debug, Clone, Default)]
pub struct IpaInfo {
    pub name: String,
    pub bundle_id: String,
    pub version: String,
}

/// IPA (zip) 内の Payload/*.app/Info.plist から表示名・バンドルID・版数を読む。
pub fn read_ipa_info(path: &Path) -> Result<IpaInfo, String> {
    let file = fs::File::open(path).map_err(|e| format!("IPAを開けません: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("IPA(zip)として読めません: {e}"))?;
    let mut info_plist: Option<Vec<u8>> = None;
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("IPAのエントリを読めません: {e}"))?;
        let name = entry.name().to_string();
        // Payload/<App>.app/Info.plist のみ対象（拡張機能やフレームワークは除外）
        let parts: Vec<&str> = name.split('/').collect();
        if parts.len() == 3
            && parts[0] == "Payload"
            && parts[1].ends_with(".app")
            && parts[2] == "Info.plist"
        {
            let mut buf = Vec::new();
            entry
                .read_to_end(&mut buf)
                .map_err(|e| format!("Info.plistを読めません: {e}"))?;
            info_plist = Some(buf);
            break;
        }
    }
    let bytes = info_plist.ok_or_else(|| "IPA内に Payload/*.app/Info.plist が見つかりません".to_string())?;
    let value = plist::Value::from_reader(std::io::Cursor::new(bytes))
        .map_err(|e| format!("Info.plistを解析できません: {e}"))?;
    let dict = value
        .as_dictionary()
        .ok_or_else(|| "Info.plistが辞書形式ではありません".to_string())?;
    let get = |key: &str| {
        dict.get(key)
            .and_then(|v| v.as_string())
            .unwrap_or("")
            .to_string()
    };
    let name = {
        let display = get("CFBundleDisplayName");
        if display.is_empty() {
            get("CFBundleName")
        } else {
            display
        }
    };
    Ok(IpaInfo {
        name,
        bundle_id: get("CFBundleIdentifier"),
        version: get("CFBundleShortVersionString"),
    })
}

fn index_path() -> PathBuf {
    library_dir().join("index.json")
}

pub fn load_library() -> Vec<LibraryItem> {
    let path = index_path();
    let Ok(bytes) = fs::read(&path) else {
        return Vec::new();
    };
    serde_json::from_slice(&bytes).unwrap_or_default()
}

fn save_library(items: &[LibraryItem]) -> Result<(), String> {
    let dir = library_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("ライブラリフォルダを作れません: {e}"))?;
    let bytes = serde_json::to_vec_pretty(items).map_err(|e| e.to_string())?;
    fs::write(index_path(), bytes).map_err(|e| format!("ライブラリ索引を書けません: {e}"))
}

fn sanitize(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '.' || c == '-' || c == '_' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

/// インストールしたIPAをライブラリへ控える（同バンドルIDは上書き）。
pub fn store_in_library(
    ipa_path: &Path,
    info: &IpaInfo,
    method: InstallMethod,
    device_udid: &str,
) -> Result<LibraryItem, String> {
    let dir = library_dir();
    fs::create_dir_all(&dir).map_err(|e| format!("ライブラリフォルダを作れません: {e}"))?;
    let file_name = format!("{}.ipa", sanitize(&info.bundle_id));
    let dest = dir.join(&file_name);
    if ipa_path != dest {
        fs::copy(ipa_path, &dest).map_err(|e| format!("IPAをライブラリへ保存できません: {e}"))?;
    }
    let item = LibraryItem {
        name: if info.name.is_empty() {
            info.bundle_id.clone()
        } else {
            info.name.clone()
        },
        bundle_id: info.bundle_id.clone(),
        version: info.version.clone(),
        ipa_file: file_name,
        method,
        installed_at: now_string(),
        device_udid: device_udid.to_string(),
    };
    let mut items = load_library();
    items.retain(|i| i.bundle_id != item.bundle_id);
    items.push(item.clone());
    items.sort_by(|a, b| a.name.cmp(&b.name));
    save_library(&items)?;
    Ok(item)
}

pub fn remove_from_library(bundle_id: &str) -> Result<(), String> {
    let mut items = load_library();
    if let Some(item) = items.iter().find(|i| i.bundle_id == bundle_id) {
        let _ = fs::remove_file(library_dir().join(&item.ipa_file));
        let _ = fs::remove_dir_all(external_cert_dir(bundle_id));
    }
    items.retain(|i| i.bundle_id != bundle_id);
    save_library(&items)
}

pub fn library_ipa_path(item: &LibraryItem) -> PathBuf {
    library_dir().join(&item.ipa_file)
}

/// 外部証明書パッケージの保存先（リフレッシュ用）。
pub fn external_cert_dir(bundle_id: &str) -> PathBuf {
    library_dir().join(format!("{}.cert", sanitize(bundle_id)))
}

pub fn now_string() -> String {
    // 外部クレートなしでUTC日時をざっくり出す（表示用）。
    let secs = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let days = (secs / 86400) as i64;
    let (y, m, d) = civil_from_days(days);
    let tod = secs % 86400;
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02} UTC",
        y,
        m,
        d,
        tod / 3600,
        (tod % 3600) / 60
    )
}

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    // Howard Hinnant の civil_from_days
    let z = z + 719468;
    let era = if z >= 0 { z } else { z - 146096 } / 146097;
    let doe = (z - era * 146097) as u64;
    let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    let y = yoe as i64 + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (if m <= 2 { y + 1 } else { y }, m, d)
}

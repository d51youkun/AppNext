//! AppNext Loader 自身のアップデート。
//! GitHub Release（companion-v<版> タグ）から最新版を確認し、
//! zip をダウンロード → SHA-256 照合 → 展開 → 現在の .app と置き換える。

use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::mpsc::Sender;

const RELEASES_API: &str =
    "https://api.github.com/repos/d51youkun/AppNext/releases?per_page=30";
const USER_AGENT: &str = concat!("AppNext-Loader/", env!("CARGO_PKG_VERSION"));

#[derive(Clone, Debug)]
pub struct ReleaseInfo {
    pub version: String,
    pub zip_url: String,
    pub zip_name: String,
    pub zip_size: u64,
    pub sha256_url: Option<String>,
    pub notes: String,
    pub published_at: String,
}

pub enum UpdateEvent {
    Log(String),
    Checked(Result<ReleaseInfo, String>),
    Progress(f32, String),
    Done(Result<PathBuf, String>),
}

/// "0.3.0" 形式を比較可能なタプルにする。解析できない場合は None。
pub fn parse_version(text: &str) -> Option<(u64, u64, u64)> {
    let mut parts = text.trim().trim_start_matches('v').split('.');
    let major: u64 = parts.next()?.parse().ok()?;
    let minor: u64 = parts.next().unwrap_or("0").parse().ok()?;
    let patch_text = parts.next().unwrap_or("0");
    let patch_digits: String = patch_text
        .chars()
        .take_while(|c| c.is_ascii_digit())
        .collect();
    let patch: u64 = patch_digits.parse().ok()?;
    Some((major, minor, patch))
}

pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(c), Some(cur)) => c > cur,
        _ => false,
    }
}

/// GitHub Releases JSON から companion-v* の最新（版数が最大）のものを選ぶ。
pub fn pick_latest_companion(releases: &serde_json::Value) -> Result<ReleaseInfo, String> {
    let list = releases
        .as_array()
        .ok_or_else(|| "リリース一覧の形式が想定と違います".to_string())?;
    let mut best: Option<ReleaseInfo> = None;
    for release in list {
        if release
            .get("draft")
            .and_then(|v| v.as_bool())
            .unwrap_or(false)
        {
            continue;
        }
        let tag = release
            .get("tag_name")
            .and_then(|v| v.as_str())
            .unwrap_or("");
        let Some(version) = tag.strip_prefix("companion-v") else {
            continue;
        };
        if parse_version(version).is_none() {
            continue;
        }
        let assets = release
            .get("assets")
            .and_then(|v| v.as_array())
            .cloned()
            .unwrap_or_default();
        let zip_name = format!("AppNext-Loader-{version}-macOS.zip");
        let Some(zip_asset) = assets.iter().find(|a| {
            a.get("name").and_then(|v| v.as_str()) == Some(zip_name.as_str())
        }) else {
            continue;
        };
        let zip_url = zip_asset
            .get("browser_download_url")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        if zip_url.is_empty() {
            continue;
        }
        let sha_name = format!("{zip_name}.sha256");
        let sha256_url = assets
            .iter()
            .find(|a| a.get("name").and_then(|v| v.as_str()) == Some(sha_name.as_str()))
            .and_then(|a| a.get("browser_download_url"))
            .and_then(|v| v.as_str())
            .map(|s| s.to_string());
        let info = ReleaseInfo {
            version: version.to_string(),
            zip_url,
            zip_name,
            zip_size: zip_asset.get("size").and_then(|v| v.as_u64()).unwrap_or(0),
            sha256_url,
            notes: release
                .get("body")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            published_at: release
                .get("published_at")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .chars()
                .take(10)
                .collect(),
        };
        let replace = match &best {
            None => true,
            Some(current) => is_newer(&info.version, &current.version),
        };
        if replace {
            best = Some(info);
        }
    }
    best.ok_or_else(|| "Loaderのリリースが見つかりませんでした".to_string())
}

pub fn check_latest(tx: Sender<UpdateEvent>) {
    std::thread::spawn(move || {
        let result = (|| -> Result<ReleaseInfo, String> {
            let mut response = ureq::get(RELEASES_API)
                .header("User-Agent", USER_AGENT)
                .header("Accept", "application/vnd.github+json")
                .call()
                .map_err(|e| format!("最新版を確認できません（通信エラー）: {e}"))?;
            let json: serde_json::Value = response
                .body_mut()
                .read_json()
                .map_err(|e| format!("リリース情報を読み取れません: {e}"))?;
            pick_latest_companion(&json)
        })();
        let _ = tx.send(UpdateEvent::Checked(result));
    });
}

/// 現在実行中の .app バンドルのパス。バンドル外（開発実行など）なら None。
pub fn current_app_bundle() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    bundle_from_exe(&exe)
}

pub fn bundle_from_exe(exe: &Path) -> Option<PathBuf> {
    // .../AppNext Loader.app/Contents/MacOS/AppNextLoader
    let macos_dir = exe.parent()?;
    if macos_dir.file_name()? != "MacOS" {
        return None;
    }
    let contents = macos_dir.parent()?;
    if contents.file_name()? != "Contents" {
        return None;
    }
    let bundle = contents.parent()?;
    if bundle.extension()? != "app" {
        return None;
    }
    Some(bundle.to_path_buf())
}

fn download(
    url: &str,
    dest: &Path,
    tx: &Sender<UpdateEvent>,
    label: &str,
) -> Result<(), String> {
    let mut response = ureq::get(url)
        .header("User-Agent", USER_AGENT)
        .call()
        .map_err(|e| format!("{label}をダウンロードできません（通信エラー）: {e}"))?;
    let total = response
        .headers()
        .get("content-length")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.parse::<u64>().ok())
        .unwrap_or(0);
    let mut reader = response.body_mut().as_reader();
    let mut file =
        std::fs::File::create(dest).map_err(|e| format!("{label}を保存できません: {e}"))?;
    let mut buf = [0u8; 64 * 1024];
    let mut done: u64 = 0;
    loop {
        let n = reader
            .read(&mut buf)
            .map_err(|e| format!("{label}のダウンロードが途中で切れました: {e}"))?;
        if n == 0 {
            break;
        }
        file.write_all(&buf[..n])
            .map_err(|e| format!("{label}を保存できません: {e}"))?;
        done += n as u64;
        if total > 0 {
            let _ = tx.send(UpdateEvent::Progress(
                done as f32 / total as f32,
                format!(
                    "{label}をダウンロード中… {:.1} / {:.1} MB",
                    done as f64 / 1_000_000.0,
                    total as f64 / 1_000_000.0
                ),
            ));
        }
    }
    Ok(())
}

fn extract_app(zip_path: &Path, dest_dir: &Path) -> Result<PathBuf, String> {
    let file = std::fs::File::open(zip_path)
        .map_err(|e| format!("ダウンロードしたzipを開けません: {e}"))?;
    let mut archive =
        zip::ZipArchive::new(file).map_err(|e| format!("zipとして読めません: {e}"))?;
    let mut app_root: Option<PathBuf> = None;
    for i in 0..archive.len() {
        let mut entry = archive
            .by_index(i)
            .map_err(|e| format!("zipの中身を読めません: {e}"))?;
        let Some(rel) = entry.enclosed_name() else {
            continue;
        };
        let out = dest_dir.join(&rel);
        if app_root.is_none() {
            if let Some(first) = rel.components().next() {
                let name = first.as_os_str().to_string_lossy().to_string();
                if name.ends_with(".app") {
                    app_root = Some(dest_dir.join(name));
                }
            }
        }
        if entry.is_dir() {
            std::fs::create_dir_all(&out)
                .map_err(|e| format!("展開先を作れません: {e}"))?;
            continue;
        }
        if let Some(parent) = out.parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("展開先を作れません: {e}"))?;
        }
        let mut out_file =
            std::fs::File::create(&out).map_err(|e| format!("展開できません: {e}"))?;
        std::io::copy(&mut entry, &mut out_file)
            .map_err(|e| format!("展開できません: {e}"))?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            if let Some(mode) = entry.unix_mode() {
                let _ =
                    std::fs::set_permissions(&out, std::fs::Permissions::from_mode(mode));
            }
        }
    }
    let app = app_root.ok_or_else(|| "zipの中にアプリが見つかりませんでした".to_string())?;
    let exe = app.join("Contents/MacOS/AppNextLoader");
    if !exe.exists() {
        return Err("展開したアプリが壊れています（実行ファイルがありません）".to_string());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = std::fs::set_permissions(&exe, std::fs::Permissions::from_mode(0o755));
    }
    Ok(app)
}

/// 旧バンドルを退避してから新バンドルを同じ場所へ置く。失敗したら元に戻す。
fn replace_bundle(new_app: &Path, target: &Path) -> Result<(), String> {
    let parent = target
        .parent()
        .ok_or_else(|| "アプリの場所が分かりません".to_string())?;
    let backup = parent.join(".AppNext Loader (旧版).app");
    let _ = std::fs::remove_dir_all(&backup);
    std::fs::rename(target, &backup).map_err(|e| {
        format!(
            "今のアプリを置き換えられません（{e}）。アプリをダウンロードフォルダなど書き込める場所へ移してから、もう一度お試しください"
        )
    })?;
    // 展開先が同じボリュームなら rename、だめならコピー
    let moved = std::fs::rename(new_app, target).or_else(|_| copy_dir(new_app, target));
    match moved {
        Ok(()) => {
            let _ = std::fs::remove_dir_all(&backup);
            Ok(())
        }
        Err(e) => {
            let _ = std::fs::remove_dir_all(target);
            let _ = std::fs::rename(&backup, target);
            Err(format!("新しいアプリを配置できませんでした（{e}）。元のアプリに戻しました"))
        }
    }
}

fn copy_dir(from: &Path, to: &Path) -> Result<(), std::io::Error> {
    std::fs::create_dir_all(to)?;
    for entry in std::fs::read_dir(from)? {
        let entry = entry?;
        let dest = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir(&entry.path(), &dest)?;
        } else {
            std::fs::copy(entry.path(), &dest)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                if let Ok(meta) = entry.metadata() {
                    let _ = std::fs::set_permissions(
                        &dest,
                        std::fs::Permissions::from_mode(meta.permissions().mode()),
                    );
                }
            }
        }
    }
    Ok(())
}

pub fn perform_update(info: ReleaseInfo, tx: Sender<UpdateEvent>) {
    std::thread::spawn(move || {
        let result = (|| -> Result<PathBuf, String> {
            let bundle = current_app_bundle().ok_or_else(|| {
                "アプリ（.app）から起動していないため自動更新できません。AppNext Loader.app から起動してください"
                    .to_string()
            })?;
            let parent = bundle
                .parent()
                .ok_or_else(|| "アプリの場所が分かりません".to_string())?
                .to_path_buf();
            let work = parent.join(".appnext-loader-update");
            let _ = std::fs::remove_dir_all(&work);
            std::fs::create_dir_all(&work).map_err(|e| {
                format!(
                    "作業フォルダを作れません（{e}）。アプリをダウンロードフォルダなど書き込める場所へ移してから、もう一度お試しください"
                )
            })?;
            let cleanup = |work: &Path| {
                let _ = std::fs::remove_dir_all(work);
            };

            let zip_path = work.join(&info.zip_name);
            let _ = tx.send(UpdateEvent::Log(format!(
                "AppNext Loader {} をダウンロード中…",
                info.version
            )));
            if let Err(e) = download(&info.zip_url, &zip_path, &tx, "新しいLoader") {
                cleanup(&work);
                return Err(e);
            }

            if let Some(sha_url) = &info.sha256_url {
                let _ = tx.send(UpdateEvent::Progress(1.0, "ダウンロード内容を確認中…".into()));
                let sha_path = work.join("expected.sha256");
                if download(sha_url, &sha_path, &tx, "確認用ファイル").is_ok() {
                    if let Ok(text) = std::fs::read_to_string(&sha_path) {
                        let expected = text
                            .split_whitespace()
                            .next()
                            .unwrap_or("")
                            .to_lowercase();
                        let actual = sha256_file(&zip_path)?;
                        if !expected.is_empty() && expected != actual {
                            cleanup(&work);
                            return Err(
                                "ダウンロードしたファイルが壊れています（照合不一致）。もう一度お試しください"
                                    .to_string(),
                            );
                        }
                    }
                }
            }

            let _ = tx.send(UpdateEvent::Progress(1.0, "展開中…".into()));
            let new_app = match extract_app(&zip_path, &work) {
                Ok(app) => app,
                Err(e) => {
                    cleanup(&work);
                    return Err(e);
                }
            };

            let _ = tx.send(UpdateEvent::Progress(1.0, "置き換え中…".into()));
            if let Err(e) = replace_bundle(&new_app, &bundle) {
                cleanup(&work);
                return Err(e);
            }
            cleanup(&work);
            Ok(bundle)
        })();
        let _ = tx.send(UpdateEvent::Done(result));
    });
}

/// 新しい版を起動して、このプロセスを終了する。
pub fn restart_with(bundle: &Path) {
    #[cfg(not(target_os = "macos"))]
    let _ = bundle;
    #[cfg(target_os = "macos")]
    {
        let path = bundle.to_string_lossy().replace('\'', "'\\''");
        let _ = std::process::Command::new("/bin/sh")
            .args(["-c", &format!("sleep 1; open -n '{path}'")])
            .spawn();
    }
    std::process::exit(0);
}

fn sha256_file(path: &Path) -> Result<String, String> {
    let mut file =
        std::fs::File::open(path).map_err(|e| format!("確認用にファイルを開けません: {e}"))?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 64 * 1024];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|e| format!("確認用にファイルを読めません: {e}"))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize_hex())
}

/// 依存を増やさないための最小 SHA-256 実装。
struct Sha256 {
    state: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_len: u64,
}

const K: [u32; 64] = [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
    0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
    0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
    0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
    0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
    0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
    0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
    0xc67178f2,
];

impl Sha256 {
    fn new() -> Self {
        Self {
            state: [
                0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c,
                0x1f83d9ab, 0x5be0cd19,
            ],
            buf: [0u8; 64],
            buf_len: 0,
            total_len: 0,
        }
    }

    fn update(&mut self, mut data: &[u8]) {
        self.total_len = self.total_len.wrapping_add(data.len() as u64);
        if self.buf_len > 0 {
            let take = (64 - self.buf_len).min(data.len());
            self.buf[self.buf_len..self.buf_len + take].copy_from_slice(&data[..take]);
            self.buf_len += take;
            data = &data[take..];
            if self.buf_len == 64 {
                let block = self.buf;
                self.compress(&block);
                self.buf_len = 0;
            }
        }
        while data.len() >= 64 {
            let mut block = [0u8; 64];
            block.copy_from_slice(&data[..64]);
            self.compress(&block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    fn compress(&mut self, block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[i * 4],
                block[i * 4 + 1],
                block[i * 4 + 2],
                block[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h) = (
            self.state[0],
            self.state[1],
            self.state[2],
            self.state[3],
            self.state[4],
            self.state[5],
            self.state[6],
            self.state[7],
        );
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);
            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        self.state[0] = self.state[0].wrapping_add(a);
        self.state[1] = self.state[1].wrapping_add(b);
        self.state[2] = self.state[2].wrapping_add(c);
        self.state[3] = self.state[3].wrapping_add(d);
        self.state[4] = self.state[4].wrapping_add(e);
        self.state[5] = self.state[5].wrapping_add(f);
        self.state[6] = self.state[6].wrapping_add(g);
        self.state[7] = self.state[7].wrapping_add(h);
    }

    fn finalize_hex(mut self) -> String {
        let bit_len = self.total_len.wrapping_mul(8);
        self.update(&[0x80]);
        while self.buf_len != 56 {
            self.update(&[0]);
        }
        // 長さは total_len に影響させず直接詰める
        self.buf[56..64].copy_from_slice(&bit_len.to_be_bytes());
        let block = self.buf;
        self.compress(&block);
        self.state
            .iter()
            .map(|word| format!("{word:08x}"))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_compare() {
        assert!(is_newer("0.3.0", "0.2.1"));
        assert!(is_newer("0.2.10", "0.2.9"));
        assert!(!is_newer("0.2.1", "0.2.1"));
        assert!(!is_newer("0.2.0", "0.2.1"));
        assert_eq!(parse_version("v1.2.3"), Some((1, 2, 3)));
    }

    #[test]
    fn pick_companion_release() {
        let json = serde_json::json!([
            {"tag_name": "appnext-1.4.15", "assets": []},
            {"tag_name": "companion-v0.2.1", "published_at": "2026-12-13T00:00:00Z",
             "body": "old",
             "assets": [{"name": "AppNext-Loader-0.2.1-macOS.zip",
                         "browser_download_url": "https://example.invalid/old.zip",
                         "size": 10}]},
            {"tag_name": "companion-v0.3.0", "published_at": "2026-12-14T00:00:00Z",
             "body": "new",
             "assets": [
                {"name": "AppNext-Loader-0.3.0-macOS.zip",
                 "browser_download_url": "https://example.invalid/new.zip", "size": 20},
                {"name": "AppNext-Loader-0.3.0-macOS.zip.sha256",
                 "browser_download_url": "https://example.invalid/new.zip.sha256",
                 "size": 1}]}
        ]);
        let info = pick_latest_companion(&json).unwrap();
        assert_eq!(info.version, "0.3.0");
        assert_eq!(info.zip_size, 20);
        assert!(info.sha256_url.is_some());
    }

    #[test]
    fn sha256_known_vectors() {
        let mut h = Sha256::new();
        h.update(b"abc");
        assert_eq!(
            h.finalize_hex(),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        );
        let mut h = Sha256::new();
        for _ in 0..1000 {
            h.update(&[b'a'; 1000]);
        }
        assert_eq!(
            h.finalize_hex(),
            "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0"
        );
    }

    #[test]
    fn bundle_path() {
        let exe = Path::new("/Users/x/Downloads/AppNext Loader.app/Contents/MacOS/AppNextLoader");
        assert_eq!(
            bundle_from_exe(exe),
            Some(PathBuf::from("/Users/x/Downloads/AppNext Loader.app"))
        );
        assert_eq!(bundle_from_exe(Path::new("/tmp/appnext-loader")), None);
    }
}

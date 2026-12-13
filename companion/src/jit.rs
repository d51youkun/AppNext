//! Mac から iPad 上のアプリへ JIT を有効化する機能。
//!
//! 方式（すべて自前実装。StikDebug 本体（AGPL-3.0）のコードは使わない）:
//! 1. Developer Mode 確認と Developer Disk Image（DDI）のマウント
//!    （Xcode 同梱分 → ローカルキャッシュ → doronz88/DeveloperDiskImage から取得）
//! 2. usbmuxd（USB / Wi-Fi）→ CoreDeviceProxy トンネル → RSD でサービス発見
//! 3. DVT（dtservicehub）でプロセス一覧・アプリ起動
//! 4. debugproxy（GDB Remote Serial Protocol）へ接続し、
//!    スクリプト（universal / カスタム）を QuickJS で実行する。
//!    スクリプト用 API は StikJIT（MPL-2.0）の universal.js が要求する
//!    `get_pid()` / `send_command(cmd)` / `log(...)` /
//!    `prepare_memory_region(addr, len)` / `hasTXM()` と互換にしている。
//!    TXM 機では、デバッガによる 16KiB ページごとの 1 バイト書き込みが
//!    そのページを実行可能にする（プロトコル上の事実として実装）。

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::debug_proxy::DebugProxyClient;
use idevice::dvt::device_info::DeviceInfoClient;
use idevice::dvt::process_control::ProcessControlClient;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::lockdown::LockdownClient;
use idevice::mobile_image_mounter::ImageMounter;
use idevice::provider::RsdProvider;
use idevice::rsd::RsdHandshake;
use idevice::{IdeviceService, ReadWrite};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::backend::{Event, Shared};
use crate::library::app_support_dir;
use crate::pairing::{self, DeviceInfo};

/// 同梱の universal スクリプト（リポジトリ Resources/universal.js。
/// StikJIT 2.0.1（MPL-2.0）由来。AppNext 本体と同一ファイル）。
pub const UNIVERSAL_SCRIPT: &str = include_str!("../../Resources/universal.js");

const DDI_BASE_URL: &str = "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Personalized";
const DDI_FILES: [&str; 3] = ["Image.dmg", "Image.dmg.trustcache", "BuildManifest.plist"];
const JIT_PAGE_SIZE: u64 = 0x4000;

#[derive(Debug, Clone)]
pub struct JitProcess {
    pub pid: u32,
    pub name: String,
    pub real_app_name: String,
    pub is_application: bool,
    /// 照合できた署名済みアプリのBundle ID（LiveProcessは空）
    pub bundle_id: String,
}

/// プロセス名照合用の正規化（英数字のみ小文字化）。
fn normalize_name(text: &str) -> String {
    text.chars()
        .filter(|c| c.is_alphanumeric())
        .flat_map(|c| c.to_lowercase())
        .collect()
}

/// 実行中プロセスを「署名して入れたアプリ（get-task-allow付き）」と
/// LiveProcess（署名済みホストの拡張）だけに絞る。
/// DVTのプロセスにはBundle IDが無いため、実行ファイル名・表示名・
/// Bundle ID末尾と照合する。
pub fn filter_signed_processes(
    processes: Vec<JitProcess>,
    signed_apps: &[pairing::InstalledApp],
) -> Vec<JitProcess> {
    let mut result = Vec::new();
    for mut process in processes {
        let proc_names = [
            normalize_name(&process.name),
            normalize_name(&process.real_app_name),
        ];
        if proc_names.iter().any(|n| n == "liveprocess") {
            result.push(process);
            continue;
        }
        let matched = signed_apps.iter().find(|app| {
            let bundle_tail = app.bundle_id.rsplit('.').next().unwrap_or("");
            [
                normalize_name(&app.executable),
                normalize_name(&app.name),
                normalize_name(&app.bundle_id),
                normalize_name(bundle_tail),
            ]
            .iter()
            .any(|candidate| {
                !candidate.is_empty() && proc_names.contains(candidate)
            })
        });
        if let Some(app) = matched {
            process.bundle_id = app.bundle_id.clone();
            if process.real_app_name.is_empty() {
                process.real_app_name = app.name.clone();
            }
            result.push(process);
        }
    }
    result
}

/// 署名済みアプリ一覧を取得する。Entitlementsが取れず判定できない
/// 場合は全件表示に戻さず、理由と対処を返す。
pub async fn signed_apps(udid: &str) -> Result<Vec<pairing::InstalledApp>, String> {
    let apps = pairing::list_installed_apps(udid).await.map_err(|e| {
        format!(
            "署名して入れたアプリの一覧を取得できません: {e}。iPadのロックを解除し、USBで再接続してください。{}",
            pairing::TRUST_GUIDANCE
        )
    })?;
    if !apps.is_empty() && !apps.iter().any(|a| a.entitlements_known) {
        return Err(format!(
            "署名情報（Entitlements）を取得できないため、署名して入れたアプリを判定できませんでした。全件表示には戻しません。iPadのロックを解除し、USBで再接続してからもう一度試してください。{}",
            pairing::TRUST_GUIDANCE
        ));
    }
    Ok(apps.into_iter().filter(|a| a.get_task_allow).collect())
}

#[derive(Debug, Clone)]
pub enum JitTarget {
    /// 実行中プロセスへアタッチ
    Pid { pid: u32, label: String },
    /// アプリを起動してからアタッチ
    Launch {
        bundle_id: String,
        label: String,
        kill_existing: bool,
    },
}

fn status(shared: &Arc<Shared>, message: impl Into<String>) {
    let message = message.into();
    shared.log(format!("[JIT] {message}"));
    let _ = shared.tx.send(Event::JitState(message));
}

fn version_at_least(version: &str, major: u32, minor: u32) -> bool {
    let mut parts = version.split('.');
    let parse = |s: Option<&str>| {
        s.and_then(|x| {
            let digits: String = x.chars().take_while(|c| c.is_ascii_digit()).collect();
            digits.parse::<u32>().ok()
        })
        .unwrap_or(0)
    };
    (parse(parts.next()), parse(parts.next())) >= (major, minor)
}

// ---------------------------------------------------------------------------
// DDI の用意とマウント
// ---------------------------------------------------------------------------

fn ddi_cache_dir() -> PathBuf {
    app_support_dir().join("ddi")
}

fn ddi_dir_complete(dir: &Path) -> bool {
    DDI_FILES.iter().all(|name| {
        let path = dir.join(name);
        path.is_file()
            && std::fs::metadata(&path)
                .map(|m| m.len() > 0)
                .unwrap_or(false)
    })
}

/// ディレクトリ配下（深さ制限あり）で DDI 3 点セットが揃った場所を探す。
fn find_ddi_under(root: &Path, depth: usize) -> Option<PathBuf> {
    if ddi_dir_complete(root) {
        return Some(root.to_path_buf());
    }
    if depth == 0 {
        return None;
    }
    let entries = std::fs::read_dir(root).ok()?;
    for entry in entries.flatten() {
        let path = entry.path();
        if path.is_dir() {
            if let Some(found) = find_ddi_under(&path, depth - 1) {
                return Some(found);
            }
        }
    }
    None
}

fn find_local_ddi(user_dir: Option<&Path>) -> Option<PathBuf> {
    if let Some(dir) = user_dir {
        if let Some(found) = find_ddi_under(dir, 2) {
            return Some(found);
        }
    }
    let cache = ddi_cache_dir();
    if ddi_dir_complete(&cache) {
        return Some(cache);
    }
    // Xcode が展開した DDI（存在すればダウンロード不要）
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let mut candidates = vec![
        PathBuf::from("/Library/Developer/DeveloperDiskImages/iOS_DDI"),
        PathBuf::from("/Library/Developer/CoreDevice/CandidateDDIs"),
    ];
    if let Some(home) = home {
        candidates.push(home.join("Library/Developer/DeveloperDiskImages/iOS_DDI"));
    }
    for candidate in candidates {
        if let Some(found) = find_ddi_under(&candidate, 3) {
            return Some(found);
        }
    }
    None
}

fn download_ddi(shared: &Arc<Shared>) -> Result<PathBuf, String> {
    let dir = ddi_cache_dir();
    std::fs::create_dir_all(&dir).map_err(|e| format!("DDI保存先を作れません: {e}"))?;
    for name in DDI_FILES {
        let url = format!("{DDI_BASE_URL}/{name}");
        status(shared, format!("DDIをダウンロード中: {name}"));
        let mut response = ureq::get(&url)
            .call()
            .map_err(|e| format!("DDI（{name}）をダウンロードできません: {e}"))?;
        let mut reader = response.body_mut().as_reader();
        let tmp = dir.join(format!("{name}.part"));
        {
            let mut file =
                std::fs::File::create(&tmp).map_err(|e| format!("DDIを保存できません: {e}"))?;
            std::io::copy(&mut reader, &mut file)
                .map_err(|e| format!("DDIを保存できません: {e}"))?;
        }
        std::fs::rename(&tmp, dir.join(name))
            .map_err(|e| format!("DDIを保存できません: {e}"))?;
    }
    if !ddi_dir_complete(&dir) {
        return Err("DDIのダウンロードが不完全です。ネットワークを確認して再試行してください".into());
    }
    Ok(dir)
}

async fn acquire_ddi(
    shared: &Arc<Shared>,
    user_dir: Option<PathBuf>,
    force_redownload: bool,
) -> Result<PathBuf, String> {
    if force_redownload {
        let cache = ddi_cache_dir();
        for name in DDI_FILES {
            let _ = std::fs::remove_file(cache.join(name));
        }
        status(shared, "DDIキャッシュを消して取り直します");
    } else if let Some(dir) = find_local_ddi(user_dir.as_deref()) {
        status(shared, format!("DDIを使用: {}", dir.display()));
        return Ok(dir);
    }
    let shared2 = shared.clone();
    tokio::task::spawn_blocking(move || download_ddi(&shared2))
        .await
        .map_err(|e| e.to_string())?
}

/// Developer Mode と DDI マウントを確認し、必要ならマウントする。
pub async fn prepare_device(
    shared: Arc<Shared>,
    device: DeviceInfo,
    user_ddi_dir: Option<PathBuf>,
    force_redownload: bool,
) -> Result<(), String> {
    if !version_at_least(&device.version, 17, 0) {
        return Err(format!(
            "iOS {} は対象外です。MacからのJIT有効化は iOS 17 以降（推奨 17.4 以降）で使ってください",
            device.version
        ));
    }
    status(
        &shared,
        format!(
            "{}（{} / iOS {}）の準備を確認中…",
            device.name, device.connection_type, device.version
        ),
    );
    let provider = pairing::provider_for(&device.udid).await?;
    let mut mounter = ImageMounter::connect(&provider)
        .await
        .map_err(|e| format!("イメージ・マンタに接続できません: {e:?}"))?;

    match mounter.query_developer_mode_status().await {
        Ok(true) => status(&shared, "デベロッパモード: 有効"),
        Ok(false) => {
            return Err(
                "デベロッパモードが無効です。iPadの「設定 > プライバシーとセキュリティ > デベロッパモード」を有効にして再起動し、もう一度試してください"
                    .into(),
            )
        }
        Err(e) => status(
            &shared,
            format!("デベロッパモード状態を取得できませんでした（続行します）: {e:?}"),
        ),
    }

    if mounter.lookup_image("Personalized").await.is_ok() {
        status(&shared, "DDIはマウント済みです。準備完了");
        return Ok(());
    }
    status(&shared, "DDIが未マウントのため用意します（再起動のたびに必要）");
    let ddi_dir = acquire_ddi(&shared, user_ddi_dir, force_redownload).await?;

    let image = std::fs::read(ddi_dir.join("Image.dmg"))
        .map_err(|e| format!("DDIイメージを読めません: {e}"))?;
    let trust_cache = std::fs::read(ddi_dir.join("Image.dmg.trustcache"))
        .map_err(|e| format!("DDI trustcacheを読めません: {e}"))?;
    let build_manifest = std::fs::read(ddi_dir.join("BuildManifest.plist"))
        .map_err(|e| format!("DDI BuildManifestを読めません: {e}"))?;
    if image.len() < 1024 * 1024 {
        return Err("DDIイメージが小さすぎます。壊れている可能性があるため「DDIを取り直す」で再取得してください".into());
    }
    plist::Value::from_reader_xml(std::io::Cursor::new(&build_manifest))
        .map_err(|e| format!("DDI BuildManifestが不正です: {e}"))?;

    // ImageMounter の注意書きに従い、マンタ接続後に lockdown を照会する
    let mut lockdown = LockdownClient::connect(&provider)
        .await
        .map_err(|e| format!("lockdownに接続できません: {e:?}"))?;
    let unique_chip_id = lockdown
        .get_value(Some("UniqueChipID"), None)
        .await
        .ok()
        .and_then(|v| v.as_unsigned_integer())
        .ok_or_else(|| format!("UniqueChipIDを取得できません。iPadのロックを解除して「信頼」済みか確認してください。{}", pairing::TRUST_GUIDANCE))?;

    status(
        &shared,
        format!("DDIをマウント中…（{:.1} MB）", image.len() as f64 / 1e6),
    );
    mounter
        .mount_personalized(
            &provider,
            image,
            trust_cache,
            &build_manifest,
            None,
            unique_chip_id,
        )
        .await
        .map_err(|e| {
            format!(
                "DDIをマウントできません: {e:?}。デベロッパモード有効化・ロック解除・USB接続を確認し、それでもだめなら「DDIを取り直す」を試してください"
            )
        })?;
    status(&shared, "DDIをマウントしました。準備完了");
    Ok(())
}

// ---------------------------------------------------------------------------
// RSD スタック（CoreDeviceProxy トンネル）
// ---------------------------------------------------------------------------

struct RsdStack {
    handle: idevice::tcp::handle::AdapterHandle,
    handshake: RsdHandshake,
}

async fn connect_rsd(shared: &Arc<Shared>, device: &DeviceInfo) -> Result<RsdStack, String> {
    let provider = pairing::provider_for(&device.udid).await?;
    status(shared, "CoreDeviceProxyトンネルを確立中…");
    let proxy = CoreDeviceProxy::connect(&provider).await.map_err(|e| {
        format!(
            "CoreDeviceProxyに接続できません: {e:?}。USB接続と「信頼」、デベロッパモードを確認してください（Wi-Fi接続の場合は一度USBで接続し直すと直ることがあります）。{}",
            pairing::TRUST_GUIDANCE
        )
    })?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let adapter = proxy
        .create_software_tunnel()
        .map_err(|e| format!("ソフトウェアトンネルを作れません: {e:?}"))?;
    let mut handle = adapter.to_async_handle();
    let rsd_stream = handle
        .connect_to_service_port(rsd_port)
        .await
        .map_err(|e| format!("RSDに接続できません: {e:?}"))?;
    let handshake = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSDハンドシェイクに失敗しました: {e:?}"))?;
    status(
        shared,
        format!("RSD接続完了（サービス {} 件）", handshake.services.len()),
    );
    Ok(RsdStack { handle, handshake })
}

async fn connect_rsd_service(
    stack: &mut RsdStack,
    service_name: &str,
) -> Result<Box<dyn ReadWrite + 'static>, String> {
    let port = stack
        .handshake
        .services
        .get(service_name)
        .map(|s| s.port)
        .ok_or_else(|| {
            format!(
                "RSDにサービス {service_name} がありません。DDIがマウントされていない可能性があります。「準備（DDI確認・マウント）」を実行してください"
            )
        })?;
    stack
        .handle
        .connect_to_service_port(port)
        .await
        .map_err(|e| format!("サービス {service_name}（ポート {port}）に接続できません: {e:?}"))
}

async fn connect_dvt(
    stack: &mut RsdStack,
) -> Result<RemoteServerClient<Box<dyn ReadWrite + 'static>>, String> {
    let stream = connect_rsd_service(stack, "com.apple.instruments.dtservicehub").await?;
    Ok(RemoteServerClient::new(stream))
}

pub async fn list_processes(shared: Arc<Shared>, device: DeviceInfo) -> Result<(), String> {
    // 先に署名済み（get-task-allow付き）アプリを判定する。
    // 判定できない場合はここで止め、全プロセス表示には戻さない。
    let signed = signed_apps(&device.udid).await?;
    status(
        &shared,
        format!("署名して入れたアプリ {} 件を判定しました", signed.len()),
    );
    let mut stack = connect_rsd(&shared, &device).await?;
    let mut dvt = connect_dvt(&mut stack).await?;
    let mut info = DeviceInfoClient::new(&mut dvt)
        .await
        .map_err(|e| format!("デバイス情報サービスに接続できません: {e:?}"))?;
    let processes = info
        .running_processes()
        .await
        .map_err(|e| format!("プロセス一覧を取得できません: {e:?}"))?;
    let result: Vec<JitProcess> = processes
        .into_iter()
        .filter(|p| p.pid > 0)
        .map(|p| JitProcess {
            pid: p.pid,
            name: p.name,
            real_app_name: p.real_app_name,
            is_application: p.is_application,
            bundle_id: String::new(),
        })
        .collect();
    let mut result = filter_signed_processes(result, &signed);
    // AppNext 関連を先頭へ、その後は名前順
    result.sort_by(|a, b| {
        let rank = |p: &JitProcess| {
            let text = format!("{} {}", p.name, p.real_app_name).to_lowercase();
            if text.contains("appnext") || text.contains("livecontainer") {
                0
            } else if text.contains("liveprocess") {
                1
            } else if p.is_application {
                2
            } else {
                3
            }
        };
        rank(a).cmp(&rank(b)).then_with(|| a.name.cmp(&b.name))
    });
    status(&shared, format!("署名して入れたアプリのプロセス {} 件を表示します", result.len()));
    let _ = shared.tx.send(Event::JitProcesses(result));
    Ok(())
}

// ---------------------------------------------------------------------------
// GDB Remote Serial Protocol クライアント（中止・待機ログ対応）
// ---------------------------------------------------------------------------

fn packet_bytes(command: &str) -> Vec<u8> {
    let checksum: u8 = command.bytes().fold(0u8, |acc, b| acc.wrapping_add(b));
    format!("${command}#{checksum:02x}").into_bytes()
}

struct GdbClient {
    writer: tokio::io::WriteHalf<Box<dyn ReadWrite + 'static>>,
    rx: tokio::sync::mpsc::Receiver<Vec<u8>>,
    reader_task: tokio::task::JoinHandle<()>,
    buffer: Vec<u8>,
    noack: bool,
    cancel: Arc<AtomicBool>,
    log: Arc<Shared>,
}

impl Drop for GdbClient {
    fn drop(&mut self) {
        self.reader_task.abort();
    }
}

impl GdbClient {
    fn new(stream: Box<dyn ReadWrite + 'static>, cancel: Arc<AtomicBool>, log: Arc<Shared>) -> Self {
        let (mut read_half, write_half) = tokio::io::split(stream);
        let (tx, rx) = tokio::sync::mpsc::channel::<Vec<u8>>(64);
        let reader_task = tokio::spawn(async move {
            let mut chunk = [0u8; 8192];
            loop {
                match read_half.read(&mut chunk).await {
                    Ok(0) | Err(_) => break,
                    Ok(n) => {
                        if tx.send(chunk[..n].to_vec()).await.is_err() {
                            break;
                        }
                    }
                }
            }
        });
        Self {
            writer: write_half,
            rx,
            reader_task,
            buffer: Vec::new(),
            noack: false,
            cancel,
            log,
        }
    }

    async fn write_raw(&mut self, bytes: &[u8]) -> Result<(), String> {
        self.writer
            .write_all(bytes)
            .await
            .map_err(|e| format!("debugserverへ送信できません: {e}"))?;
        self.writer
            .flush()
            .await
            .map_err(|e| format!("debugserverへ送信できません: {e}"))
    }

    /// バッファから 1 パケット取り出す。無ければ None。
    fn take_packet(&mut self) -> Option<String> {
        // ACK ('+') / NAK ('-') は読み飛ばす
        while matches!(self.buffer.first(), Some(b'+') | Some(b'-')) {
            self.buffer.remove(0);
        }
        if self.buffer.first() != Some(&b'$') {
            // 想定外のバイトは '$' まで捨てる
            match self.buffer.iter().position(|b| *b == b'$') {
                Some(pos) => {
                    self.buffer.drain(..pos);
                }
                None => {
                    self.buffer.clear();
                    return None;
                }
            }
        }
        let hash = self.buffer.iter().position(|b| *b == b'#')?;
        if self.buffer.len() < hash + 3 {
            return None;
        }
        let payload = String::from_utf8_lossy(&self.buffer[1..hash]).to_string();
        self.buffer.drain(..hash + 3);
        Some(payload)
    }

    async fn read_packet(&mut self, wait_hint: Option<&str>) -> Result<String, String> {
        let started = Instant::now();
        let mut last_hint = Instant::now();
        loop {
            if let Some(packet) = self.take_packet() {
                if !self.noack {
                    let _ = self.write_raw(b"+").await;
                }
                return Ok(packet);
            }
            if self.cancel.load(Ordering::SeqCst) {
                // 割り込み（Ctrl-C 相当）を送ってから中止する
                let _ = self.write_raw(&[0x03]).await;
                return Err("中止しました".into());
            }
            match tokio::time::timeout(Duration::from_millis(500), self.rx.recv()).await {
                Ok(Some(chunk)) => self.buffer.extend_from_slice(&chunk),
                Ok(None) => {
                    return Err(
                        "debugserverとの接続が切れました。対象アプリが終了したか、接続が不安定な可能性があります"
                            .into(),
                    )
                }
                Err(_) => {
                    if let Some(hint) = wait_hint {
                        if started.elapsed() > Duration::from_secs(10)
                            && last_hint.elapsed() > Duration::from_secs(15)
                        {
                            last_hint = Instant::now();
                            status(
                                &self.log,
                                format!("{hint}（{}秒経過、中止ボタンで止められます）", started.elapsed().as_secs()),
                            );
                        }
                    }
                }
            }
        }
    }

    async fn command(&mut self, command: &str) -> Result<String, String> {
        if self.cancel.load(Ordering::SeqCst) {
            return Err("中止しました".into());
        }
        self.write_raw(&packet_bytes(command)).await?;
        let hint = if command == "c" || command.starts_with("vCont") {
            Some("対象プロセスの応答待ちです。TXM機ではこの間にゲストアプリを起動してください")
        } else {
            None
        };
        self.read_packet(hint).await
    }

    /// TXM 向け: 領域の各 16KiB ページへデバッガ経由で 1 バイト書き込み、
    /// ページを実行可能としてマークさせる。パイプライン送信で高速化する。
    async fn prepare_memory_region(&mut self, addr: u64, len: u64) -> Result<String, String> {
        if len == 0 {
            return Ok("OK: 0 pages (empty region)".into());
        }
        if len > 2 * 1024 * 1024 * 1024 {
            return Err(format!("領域が大きすぎます: {len} bytes"));
        }
        let first_page = addr / JIT_PAGE_SIZE;
        let last_page = (addr + len - 1) / JIT_PAGE_SIZE;
        let pages = last_page - first_page + 1;
        status(
            &self.log,
            format!(
                "JIT領域を準備中: 0x{addr:x} + {len} bytes（{pages} ページ）"
            ),
        );
        let mut ok: u64 = 0;
        let mut errors: u64 = 0;
        let mut page = first_page;
        while page <= last_page {
            if self.cancel.load(Ordering::SeqCst) {
                return Err("中止しました".into());
            }
            let batch_end = (page + 511).min(last_page);
            let mut raw = Vec::new();
            for p in page..=batch_end {
                raw.extend_from_slice(&packet_bytes(&format!(
                    "M{:x},1:69",
                    p * JIT_PAGE_SIZE
                )));
            }
            self.write_raw(&raw).await?;
            for _ in page..=batch_end {
                let response = self.read_packet(None).await?;
                if response == "OK" {
                    ok += 1;
                } else {
                    errors += 1;
                }
            }
            page = batch_end + 1;
            if pages >= 4096 && (page - first_page) % 4096 < 512 {
                status(
                    &self.log,
                    format!("JIT領域の準備 {}/{} ページ", page - first_page, pages),
                );
            }
        }
        if errors > 0 {
            return Ok(format!(
                "partial: {ok}/{pages} pages OK, {errors} errors"
            ));
        }
        Ok(format!("OK: {ok} pages prepared"))
    }
}

// ---------------------------------------------------------------------------
// スクリプト実行ホスト（QuickJS）
// ---------------------------------------------------------------------------

struct ScriptHost {
    handle: tokio::runtime::Handle,
    client: Arc<tokio::sync::Mutex<GdbClient>>,
    pid: u32,
    has_txm: bool,
    shared: Arc<Shared>,
}

impl ScriptHost {
    fn send_command(&self, command: String) -> Result<String, String> {
        let client = self.client.clone();
        self.handle
            .block_on(async move { client.lock().await.command(&command).await })
    }
    fn prepare_memory_region(&self, addr: String, len: String) -> Result<String, String> {
        let parse = |s: &str| -> Result<u64, String> {
            let s = s.trim();
            if let Some(hex) = s.strip_prefix("0x") {
                u64::from_str_radix(hex, 16).map_err(|e| e.to_string())
            } else {
                s.parse::<u64>().map_err(|e| e.to_string())
            }
        };
        let addr = parse(&addr)?;
        let len = parse(&len)?;
        let client = self.client.clone();
        self.handle.block_on(async move {
            client
                .lock()
                .await
                .prepare_memory_region(addr, len)
                .await
        })
    }
}

fn run_script(host: Arc<ScriptHost>, script: &str) -> Result<(), String> {
    let runtime = rquickjs::Runtime::new().map_err(|e| format!("JSランタイムを作れません: {e}"))?;
    // 無限ループ対策ではなく暴走防止の上限（通常の universal は十分収まる）
    runtime.set_memory_limit(256 * 1024 * 1024);
    let context =
        rquickjs::Context::full(&runtime).map_err(|e| format!("JSコンテキストを作れません: {e}"))?;
    context.with(|ctx| {
        let globals = ctx.globals();

        let host_log = host.clone();
        globals
            .set(
                "__appnext_log",
                rquickjs::Function::new(ctx.clone(), move |message: String| {
                    host_log.shared.log(format!("[script] {message}"));
                }),
            )
            .map_err(|e| e.to_string())?;

        let host_cmd = host.clone();
        globals
            .set(
                "send_command",
                rquickjs::Function::new(ctx.clone(), move |command: String| {
                    host_cmd
                        .send_command(command)
                        .map_err(|e| rquickjs::Error::new_from_js_message("host", "js", e))
                }),
            )
            .map_err(|e| e.to_string())?;

        let host_prepare = host.clone();
        globals
            .set(
                "__appnext_prepare_memory_region",
                rquickjs::Function::new(
                    ctx.clone(),
                    move |addr: String, len: String| {
                        host_prepare
                            .prepare_memory_region(addr, len)
                            .map_err(|e| rquickjs::Error::new_from_js_message("host", "js", e))
                    },
                ),
            )
            .map_err(|e| e.to_string())?;

        let pid = host.pid;
        globals
            .set(
                "get_pid",
                rquickjs::Function::new(ctx.clone(), move || pid),
            )
            .map_err(|e| e.to_string())?;

        let has_txm = host.has_txm;
        globals
            .set(
                "hasTXM",
                rquickjs::Function::new(ctx.clone(), move || has_txm),
            )
            .map_err(|e| e.to_string())?;

        // BigInt / 可変長引数を吸収する薄いラッパ
        ctx.eval::<(), _>(
            "globalThis.log = (...args) => __appnext_log(args.map(a => String(a)).join(' '));\n\
             globalThis.prepare_memory_region = (addr, len) => __appnext_prepare_memory_region(String(addr), String(len));",
        )
        .map_err(|e| format!("スクリプト初期化に失敗: {e}"))?;

        ctx.eval::<(), _>(script).map_err(|e| {
            let detail = ctx
                .catch()
                .as_exception()
                .map(|ex| {
                    format!(
                        "{}: {}",
                        ex.message().unwrap_or_default(),
                        ex.stack().unwrap_or_default()
                    )
                })
                .unwrap_or_else(|| e.to_string());
            format!("スクリプト実行エラー: {detail}")
        })
    })
}

// ---------------------------------------------------------------------------
// JIT 有効化本体
// ---------------------------------------------------------------------------

pub async fn enable_jit(
    shared: Arc<Shared>,
    device: DeviceInfo,
    target: JitTarget,
    script: Option<(String, String)>, // (表示名, 本文)
    user_ddi_dir: Option<PathBuf>,
) -> Result<(), String> {
    shared.jit_cancel.store(false, Ordering::SeqCst);
    // まず DDI 準備（マウント済みなら即戻る）
    prepare_device(shared.clone(), device.clone(), user_ddi_dir, false).await?;

    let mut stack = connect_rsd(&shared, &device).await?;

    let (pid, label) = match &target {
        JitTarget::Pid { pid, label } => (*pid, label.clone()),
        JitTarget::Launch {
            bundle_id,
            label,
            kill_existing,
        } => {
            status(&shared, format!("アプリを起動中: {label}（{bundle_id}）"));
            let mut dvt = connect_dvt(&mut stack).await?;
            let mut control = ProcessControlClient::new(&mut dvt)
                .await
                .map_err(|e| format!("プロセス制御サービスに接続できません: {e:?}"))?;
            let pid = control
                .launch_app(bundle_id.clone(), None, None, false, *kill_existing)
                .await
                .map_err(|e| {
                    format!(
                        "アプリを起動できません: {e:?}。選んだアプリが署名して入れたアプリ（get-task-allow付き）か確認してください"
                    )
                })?;
            status(&shared, format!("起動しました: PID {pid}"));
            (pid as u32, label.clone())
        }
    };

    status(
        &shared,
        format!("debugserverへ接続中… 対象: {label}（PID {pid}）"),
    );
    let debug_stream =
        connect_rsd_service(&mut stack, "com.apple.internal.dt.remote.debugproxy").await?;
    let debug = DebugProxyClient::new(debug_stream);
    let client = Arc::new(tokio::sync::Mutex::new(GdbClient::new(
        debug.socket,
        shared.jit_cancel.clone(),
        shared.clone(),
    )));

    // GDB ハンドシェイク（対応していれば NoAck モードへ）
    {
        let mut guard = client.lock().await;
        match guard
            .command("qSupported:multiprocess+;swbreak+;hwbreak+")
            .await
        {
            Ok(response) => {
                status(&shared, format!("debugserver応答: {response}"));
                if response.contains("QStartNoAckMode+") {
                    match guard.command("QStartNoAckMode").await {
                        Ok(r) if r == "OK" => {
                            guard.noack = true;
                            status(&shared, "NoAckモードを有効化しました");
                        }
                        Ok(r) => status(&shared, format!("NoAckモード応答: {r}（ACKモードで続行）")),
                        Err(e) => status(&shared, format!("NoAckモードにできません（続行）: {e}")),
                    }
                }
            }
            Err(e) => status(&shared, format!("qSupportedに失敗（続行します）: {e}")),
        }
    }

    let result = match &script {
        None => {
            status(
                &shared,
                "スクリプトなし: アタッチしてすぐ切り離します（非TXM機向け）",
            );
            let mut guard = client.lock().await;
            let attach = guard.command(&format!("vAttach;{pid:x}")).await?;
            status(&shared, format!("アタッチ応答: {attach}"));
            if attach.starts_with('E') {
                return Err(format!(
                    "アタッチできませんでした（{attach}）。対象アプリが get-task-allow 付きで署名されているか、プロセスが生きているか確認してください"
                ));
            }
            let detach = guard.command("D").await.unwrap_or_default();
            status(&shared, format!("切り離し応答: {detach}"));
            Ok(())
        }
        Some((name, body)) => {
            status(
                &shared,
                format!("スクリプト実行開始: {name}（対象 PID {pid}）"),
            );
            if name.contains("universal") {
                status(
                    &shared,
                    "TXM機では、ゲストアプリを起動してJIT領域を要求するまでスクリプトは待機します。AppNext側でゲストを起動してください",
                );
            }
            let host = Arc::new(ScriptHost {
                handle: tokio::runtime::Handle::current(),
                client: client.clone(),
                pid,
                // iOS 26 以降は TXM 前提で true を返す（universal は未使用。
                // カスタムスクリプトの分岐用ヒント）
                has_txm: version_at_least(&device.version, 26, 0),
                shared: shared.clone(),
            });
            let body = body.clone();
            let script_result =
                tokio::task::spawn_blocking(move || run_script(host, &body)).await;
            match script_result {
                Ok(Ok(())) => Ok(()),
                Ok(Err(e)) => Err(e),
                Err(e) => Err(format!("スクリプト実行スレッドが落ちました: {e}")),
            }
        }
    };

    match &result {
        Ok(()) => status(
            &shared,
            format!("JIT有効化の手順が完了しました: {label}（PID {pid}）。アプリ側でJITが効いているか確認してください"),
        ),
        Err(message) => {
            // 途中失敗時は対象を止めたままにしないよう切り離しを試みる
            if !message.contains("中止しました") {
                let mut guard = client.lock().await;
                let _ = tokio::time::timeout(Duration::from_secs(3), guard.command("D")).await;
            }
            status(&shared, format!("JIT有効化に失敗: {message}"));
        }
    }
    result
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;

    fn test_shared() -> Arc<Shared> {
        let (tx, _rx) = std::sync::mpsc::channel();
        Arc::new(Shared {
            sideloader: std::sync::Mutex::new(None),
            tx,
            jit_cancel: Arc::new(AtomicBool::new(false)),
        })
    }

    fn signed_app(name: &str, bundle_id: &str, executable: &str) -> pairing::InstalledApp {
        pairing::InstalledApp {
            name: name.into(),
            bundle_id: bundle_id.into(),
            version: "1.0".into(),
            executable: executable.into(),
            get_task_allow: true,
            entitlements_known: true,
        }
    }

    fn proc(pid: u32, name: &str, real: &str) -> JitProcess {
        JitProcess {
            pid,
            name: name.into(),
            real_app_name: real.into(),
            is_application: true,
            bundle_id: String::new(),
        }
    }

    #[test]
    fn filter_keeps_only_signed_and_liveprocess() {
        let signed = vec![signed_app("AppNext", "com.example.appnext", "LiveContainer")];
        let processes = vec![
            proc(1, "LiveContainer", "AppNext"),
            proc(2, "LiveProcess", ""),
            proc(3, "LINE", "LINE"),
            proc(4, "SpringBoard", ""),
        ];
        let kept = filter_signed_processes(processes, &signed);
        let pids: Vec<u32> = kept.iter().map(|p| p.pid).collect();
        assert_eq!(pids, vec![1, 2]);
        assert_eq!(kept[0].bundle_id, "com.example.appnext");
    }

    #[test]
    fn packet_checksum() {
        assert_eq!(packet_bytes("D"), b"$D#44".to_vec());
        assert_eq!(packet_bytes("OK"), b"$OK#9a".to_vec());
    }

    /// モック debugserver 相手に universal.js を最後まで走らせる。
    /// attach → c（brk f00d, x16=1 prepare）→ M書き込み群 → P0 → c（detach要求）
    /// → D、の流れを再現する。
    #[tokio::test(flavor = "multi_thread")]
    async fn universal_script_against_mock_debugserver() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let server = std::thread::spawn(move || {
            let (mut sock, _) = listener.accept().unwrap();
            sock.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
            let mut buf = Vec::new();
            let mut state = 0;
            let mut m_writes = 0usize;
            // レジスタ応答: x0=0, x1=0x8000, x16=cmd, pc=0x100000000
            let stop_reply = |x16: u64| {
                let le = |v: u64| {
                    v.to_le_bytes()
                        .iter()
                        .map(|b| format!("{b:02x}"))
                        .collect::<String>()
                };
                format!(
                    "T05thread:1a2b;00:{};01:{};10:{};20:{};",
                    le(0),
                    le(0x8000),
                    le(x16),
                    le(0x1_0000_0000)
                )
            };
            loop {
                let mut chunk = [0u8; 4096];
                let n = match sock.read(&mut chunk) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => n,
                };
                buf.extend_from_slice(&chunk[..n]);
                // パケットを順に処理
                loop {
                    while matches!(buf.first(), Some(b'+') | Some(b'-')) {
                        buf.remove(0);
                    }
                    if buf.first() != Some(&b'$') {
                        buf.clear();
                        break;
                    }
                    let Some(hash) = buf.iter().position(|b| *b == b'#') else {
                        break;
                    };
                    if buf.len() < hash + 3 {
                        break;
                    }
                    let cmd = String::from_utf8_lossy(&buf[1..hash]).to_string();
                    buf.drain(..hash + 3);
                    let reply: Option<String> = if cmd.starts_with("vAttach") {
                        Some(stop_reply(0))
                    } else if cmd == "c" {
                        state += 1;
                        if state == 1 {
                            Some(stop_reply(1)) // CMD_PREPARE_REGION
                        } else {
                            Some(stop_reply(0)) // CMD_DETACH
                        }
                    } else if cmd.starts_with('m') {
                        // brk #0xf00d の命令語
                        let instr: u32 = 0xD420_0000 | (0xf00d << 5);
                        Some(
                            instr
                                .to_le_bytes()
                                .iter()
                                .map(|b| format!("{b:02x}"))
                                .collect(),
                        )
                    } else if cmd.starts_with("_M") {
                        Some("100200000".into()) // 確保したRX領域
                    } else if cmd.starts_with('M') {
                        m_writes += 1;
                        Some("OK".into())
                    } else if cmd.starts_with('P') {
                        Some("OK".into())
                    } else if cmd == "D" {
                        Some("OK".into())
                    } else {
                        Some("".into())
                    };
                    if let Some(reply) = reply {
                        let mut out = vec![b'+'];
                        out.extend_from_slice(&packet_bytes(&reply));
                        if sock.write_all(&out).is_err() {
                            return m_writes;
                        }
                    }
                    if cmd == "D" {
                        return m_writes;
                    }
                }
            }
            m_writes
        });

        let stream = tokio::net::TcpStream::connect(addr).await.unwrap();
        let shared = test_shared();
        let client = Arc::new(tokio::sync::Mutex::new(GdbClient::new(
            Box::new(stream),
            shared.jit_cancel.clone(),
            shared.clone(),
        )));
        let host = Arc::new(ScriptHost {
            handle: tokio::runtime::Handle::current(),
            client,
            pid: 4242,
            has_txm: true,
            shared,
        });
        let result = tokio::task::spawn_blocking(move || {
            run_script(host, UNIVERSAL_SCRIPT)
        })
        .await
        .unwrap();
        assert!(result.is_ok(), "script failed: {:?}", result.err());
        let m_writes = server.join().unwrap();
        // 0x8000 bytes / 0x4000 = 2 ページ
        assert_eq!(m_writes, 2);
    }
}

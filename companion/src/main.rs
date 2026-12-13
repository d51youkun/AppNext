//! AppNext Loader
//! AltServer / iLoader のような macOS 用コンパニオンアプリ。
//! Apple IDログイン・証明書管理・IPAインストール・リフレッシュ・
//! ペアリングファイル生成・外部証明書（E-Sign式）署名に対応する。

mod backend;
mod extcert;
mod jit;
mod library;
mod pairing;
mod update;

use std::path::PathBuf;
use std::sync::mpsc::{Receiver, Sender};
use std::sync::{Arc, Mutex};

use backend::{CertInfo, Event, Shared, TeamInfo, TwoFactorChoice};
use eframe::egui;
use library::{InstallMethod, LibraryItem};
use pairing::{DeviceInfo, InstalledApp};

const VERSION: &str = env!("CARGO_PKG_VERSION");

fn main() -> eframe::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--version" || a == "--self-check") {
        println!("AppNext Loader {VERSION}");
        println!("self-check: ok");
        return Ok(());
    }

    let _ = rustls::crypto::ring::default_provider().install_default();
    let _ = isideload::init();

    let options = eframe::NativeOptions {
        viewport: egui::ViewportBuilder::default()
            .with_inner_size([1020.0, 760.0])
            .with_min_inner_size([820.0, 560.0])
            .with_title("AppNext Loader"),
        ..Default::default()
    };
    eframe::run_native(
        "AppNext Loader",
        options,
        Box::new(|cc| {
            install_japanese_font(&cc.egui_ctx);
            Ok(Box::new(App::new()))
        }),
    )
}

/// macOS標準の日本語フォントを読み込む（無ければ既定フォントのまま）。
fn install_japanese_font(ctx: &egui::Context) {
    let candidates = [
        "/System/Library/Fonts/ヒラギノ角ゴシック W3.ttc",
        "/System/Library/Fonts/Hiragino Sans GB.ttc",
        "/System/Library/Fonts/Supplemental/Arial Unicode.ttf",
        "/Library/Fonts/Arial Unicode.ttf",
    ];
    for path in candidates {
        if let Ok(bytes) = std::fs::read(path) {
            let mut fonts = egui::FontDefinitions::default();
            fonts.font_data.insert(
                "japanese".to_string(),
                egui::FontData::from_owned(bytes).into(),
            );
            for family in [egui::FontFamily::Proportional, egui::FontFamily::Monospace] {
                fonts
                    .families
                    .entry(family)
                    .or_default()
                    .insert(0, "japanese".to_string());
            }
            ctx.set_fonts(fonts);
            return;
        }
    }
}

#[derive(PartialEq, Clone, Copy)]
enum Tab {
    Account,
    Device,
    Install,
    Library,
    Pairing,
    ExternalCert,
    Jit,
    Update,
}

#[derive(PartialEq, Clone, Copy)]
enum JitScriptChoice {
    Universal,
    CustomFile,
    CustomText,
    None,
}

struct PendingTwoFactor {
    message: String,
    numbers: Vec<(u32, String)>,
    code: String,
    reply: Sender<TwoFactorChoice>,
}

struct PendingMaxCerts {
    certs: Vec<CertInfo>,
    checked: Vec<bool>,
    reply: Sender<Option<Vec<String>>>,
}

struct App {
    shared: Arc<Shared>,
    rx: Receiver<Event>,
    tab: Tab,
    busy: bool,
    progress: f32,
    log: Vec<String>,

    email: String,
    password: String,
    anisette_url: String,
    save_password: bool,
    logged_in_as: Option<String>,
    teams: Vec<TeamInfo>,
    selected_team: Option<String>,
    certs: Vec<CertInfo>,
    export_password: String,

    devices: Vec<DeviceInfo>,
    selected_device: Option<usize>,
    installed_apps: Vec<InstalledApp>,

    selected_ipa: Option<PathBuf>,
    place_pairing_on_install: bool,

    library_items: Vec<LibraryItem>,

    ext_package_path: Option<PathBuf>,
    ext_password: String,
    ext_package: Option<extcert::ExternalCertPackage>,
    ext_ipa: Option<PathBuf>,

    pending_2fa: Option<PendingTwoFactor>,
    pending_max_certs: Option<PendingMaxCerts>,

    jit_processes: Vec<jit::JitProcess>,
    jit_selected_pid: Option<u32>,
    jit_search: String,
    jit_script_choice: JitScriptChoice,
    jit_custom_file: Option<PathBuf>,
    jit_custom_text: String,
    jit_ddi_dir: Option<PathBuf>,
    jit_launch_bundle: String,
    jit_kill_existing: bool,
    jit_state: String,

    update_tx: Sender<update::UpdateEvent>,
    update_rx: Receiver<update::UpdateEvent>,
    update_latest: Option<update::ReleaseInfo>,
    update_status: String,
    update_busy: bool,
    update_progress: f32,
    update_checked: bool,
    update_done_bundle: Option<PathBuf>,
}

impl App {
    fn new() -> Self {
        let (tx, rx) = std::sync::mpsc::channel::<Event>();
        let (update_tx, update_rx) = std::sync::mpsc::channel::<update::UpdateEvent>();
        let shared = Arc::new(Shared {
            sideloader: Mutex::new(None),
            tx,
            jit_cancel: Arc::new(std::sync::atomic::AtomicBool::new(false)),
        });
        let mut app = App {
            shared,
            rx,
            tab: Tab::Account,
            busy: false,
            progress: 0.0,
            log: vec![format!("AppNext Loader {VERSION} を起動しました")],
            email: String::new(),
            password: String::new(),
            anisette_url: "https://ani.sidestore.io".to_string(),
            save_password: true,
            logged_in_as: None,
            teams: Vec::new(),
            selected_team: None,
            certs: Vec::new(),
            export_password: String::new(),
            devices: Vec::new(),
            selected_device: None,
            installed_apps: Vec::new(),
            selected_ipa: None,
            place_pairing_on_install: true,
            library_items: library::load_library(),
            ext_package_path: None,
            ext_password: String::new(),
            ext_package: None,
            ext_ipa: None,
            pending_2fa: None,
            pending_max_certs: None,
            jit_processes: Vec::new(),
            jit_selected_pid: None,
            jit_search: String::new(),
            jit_script_choice: JitScriptChoice::Universal,
            jit_custom_file: None,
            jit_custom_text: String::new(),
            jit_ddi_dir: None,
            jit_launch_bundle: String::new(),
            jit_kill_existing: false,
            jit_state: "未実行".to_string(),
            update_tx,
            update_rx,
            update_latest: None,
            update_status: "まだ確認していません".to_string(),
            update_busy: false,
            update_progress: 0.0,
            update_checked: false,
            update_done_bundle: None,
        };
        app.refresh_devices();
        app
    }

    fn device(&self) -> Option<DeviceInfo> {
        self.selected_device
            .and_then(|i| self.devices.get(i).cloned())
    }

    fn refresh_devices(&mut self) {
        let shared = self.shared.clone();
        backend::spawn(shared.clone(), backend::refresh_devices(shared));
    }

    fn poll_events(&mut self) {
        while let Ok(event) = self.update_rx.try_recv() {
            match event {
                update::UpdateEvent::Log(message) => self.log.push(message),
                update::UpdateEvent::Checked(Ok(info)) => {
                    self.update_busy = false;
                    self.update_checked = true;
                    self.update_status = if update::is_newer(&info.version, VERSION) {
                        format!("新しい版 {} があります（現在 {}）", info.version, VERSION)
                    } else {
                        format!("最新版です（{}）", VERSION)
                    };
                    self.log.push(format!(
                        "アップデート確認: 最新版は {} です",
                        info.version
                    ));
                    self.update_latest = Some(info);
                }
                update::UpdateEvent::Checked(Err(message)) => {
                    self.update_busy = false;
                    self.update_checked = true;
                    self.update_status = message.clone();
                    self.log.push(message);
                }
                update::UpdateEvent::Progress(value, message) => {
                    self.update_progress = value;
                    self.update_status = message;
                }
                update::UpdateEvent::Done(Ok(bundle)) => {
                    self.update_busy = false;
                    self.update_progress = 1.0;
                    self.update_status =
                        "更新が終わりました。「新しい版で再起動」を押してください".to_string();
                    self.log
                        .push("アップデート完了。再起動すると新しい版になります".to_string());
                    self.update_done_bundle = Some(bundle);
                }
                update::UpdateEvent::Done(Err(message)) => {
                    self.update_busy = false;
                    self.update_progress = 0.0;
                    self.update_status = message.clone();
                    self.log.push(message);
                }
            }
        }
        while let Ok(event) = self.rx.try_recv() {
            match event {
                Event::Log(message) => {
                    self.log.push(message);
                    if self.log.len() > 400 {
                        self.log.drain(0..100);
                    }
                }
                Event::Progress(value) => self.progress = value,
                Event::Busy(busy) => self.busy = busy,
                Event::LoggedIn(email) => self.logged_in_as = Some(email),
                Event::Teams(teams) => {
                    if self.selected_team.is_none() {
                        self.selected_team = teams.first().map(|t| t.team_id.clone());
                        backend::set_selected_team(self.selected_team.clone());
                    }
                    self.teams = teams;
                }
                Event::Certs(certs) => self.certs = certs,
                Event::Devices(devices) => {
                    self.devices = devices;
                    if self.selected_device.is_none() && !self.devices.is_empty() {
                        self.selected_device = Some(0);
                        if let Some(device) = self.device() {
                            let shared = self.shared.clone();
                            backend::spawn(
                                shared.clone(),
                                backend::refresh_installed_apps(shared, device.udid),
                            );
                        }
                    }
                }
                Event::InstalledApps(apps) => self.installed_apps = apps,
                Event::JitProcesses(processes) => {
                    if let Some(pid) = self.jit_selected_pid {
                        if !processes.iter().any(|p| p.pid == pid) {
                            self.jit_selected_pid = None;
                        }
                    }
                    // AppNext / LiveContainer があれば自動で選ぶ
                    if self.jit_selected_pid.is_none() {
                        self.jit_selected_pid = processes
                            .iter()
                            .find(|p| {
                                let text =
                                    format!("{} {}", p.name, p.real_app_name).to_lowercase();
                                text.contains("appnext") || text.contains("livecontainer")
                            })
                            .map(|p| p.pid);
                    }
                    self.jit_processes = processes;
                }
                Event::JitState(state) => self.jit_state = state,
                Event::LibraryChanged => self.library_items = library::load_library(),
                Event::TwoFactor {
                    message,
                    numbers,
                    reply,
                } => {
                    self.pending_2fa = Some(PendingTwoFactor {
                        message,
                        numbers,
                        code: String::new(),
                        reply,
                    });
                }
                Event::MaxCerts { certs, reply } => {
                    let checked = vec![false; certs.len()];
                    self.pending_max_certs = Some(PendingMaxCerts {
                        certs,
                        checked,
                        reply,
                    });
                }
            }
        }
    }
}

impl eframe::App for App {
    fn update(&mut self, ctx: &egui::Context, _frame: &mut eframe::Frame) {
        self.poll_events();
        if self.busy || self.update_busy {
            ctx.request_repaint_after(std::time::Duration::from_millis(120));
        }

        egui::TopBottomPanel::top("header").show(ctx, |ui| {
            ui.horizontal(|ui| {
                ui.heading("AppNext Loader");
                ui.label(format!("v{VERSION}"));
                ui.separator();
                match &self.logged_in_as {
                    Some(email) => ui.label(format!("ログイン中: {email}")),
                    None => ui.label("未ログイン"),
                };
                ui.separator();
                match self.device() {
                    Some(device) => ui.label(format!(
                        "{}（{} / iOS {}）",
                        device.name, device.connection_type, device.version
                    )),
                    None => ui.label("デバイス未接続"),
                };
                if self.busy {
                    ui.spinner();
                }
            });
            ui.horizontal(|ui| {
                for (tab, label) in [
                    (Tab::Account, "ログイン／証明書"),
                    (Tab::Device, "デバイス"),
                    (Tab::Install, "インストール"),
                    (Tab::Library, "ライブラリ／リフレッシュ"),
                    (Tab::Pairing, "ペアリング"),
                    (Tab::ExternalCert, "外部証明書"),
                    (Tab::Jit, "JIT有効化"),
                    (
                        Tab::Update,
                        if self
                            .update_latest
                            .as_ref()
                            .is_some_and(|info| update::is_newer(&info.version, VERSION))
                        {
                            "アップデート ●"
                        } else {
                            "アップデート"
                        },
                    ),
                ] {
                    if ui.selectable_label(self.tab == tab, label).clicked() {
                        self.tab = tab;
                    }
                }
            });
            if self.busy || self.progress > 0.0 {
                ui.add(egui::ProgressBar::new(self.progress).show_percentage());
            }
        });

        egui::TopBottomPanel::bottom("log")
            .resizable(true)
            .default_height(150.0)
            .show(ctx, |ui| {
                ui.label("ログ");
                egui::ScrollArea::vertical()
                    .stick_to_bottom(true)
                    .show(ui, |ui| {
                        for line in &self.log {
                            ui.monospace(line);
                        }
                    });
            });

        egui::CentralPanel::default().show(ctx, |ui| {
            egui::ScrollArea::vertical().show(ui, |ui| match self.tab {
                Tab::Account => self.ui_account(ui),
                Tab::Device => self.ui_device(ui),
                Tab::Install => self.ui_install(ui),
                Tab::Library => self.ui_library(ui),
                Tab::Pairing => self.ui_pairing(ui),
                Tab::ExternalCert => self.ui_external_cert(ui),
                Tab::Jit => self.ui_jit(ui),
                Tab::Update => self.ui_update(ui),
            });
        });

        self.ui_dialogs(ctx);
    }
}

impl App {
    fn ui_account(&mut self, ui: &mut egui::Ui) {
        ui.heading("Apple ID ログイン");
        egui::Grid::new("login_grid")
            .num_columns(2)
            .spacing([8.0, 8.0])
            .show(ui, |ui| {
                ui.label("Apple ID");
                ui.text_edit_singleline(&mut self.email);
                ui.end_row();
                ui.label("パスワード");
                ui.add(egui::TextEdit::singleline(&mut self.password).password(true));
                ui.end_row();
                ui.label("anisetteサーバー");
                ui.text_edit_singleline(&mut self.anisette_url);
                ui.end_row();
            });
        ui.label("anisetteに繋がらない場合は https://ani.iloader.app に変えてみてください。");
        ui.checkbox(&mut self.save_password, "パスワードをキーチェーンに保存する");
        ui.horizontal(|ui| {
            if ui
                .add_enabled(!self.busy, egui::Button::new("ログイン"))
                .clicked()
            {
                let shared = self.shared.clone();
                let (email, password, url, save) = (
                    self.email.clone(),
                    self.password.clone(),
                    self.anisette_url.clone(),
                    self.save_password,
                );
                backend::spawn(
                    shared.clone(),
                    backend::login(shared, email, password, url, save),
                );
            }
            if ui.button("保存済みパスワードを使う").clicked() {
                match backend::saved_password(&self.email) {
                    Some(password) => {
                        self.password = password;
                        self.log.push("キーチェーンからパスワードを読み込みました".to_string());
                    }
                    None => self
                        .log
                        .push("保存済みパスワードが見つかりません".to_string()),
                }
            }
        });

        if !self.teams.is_empty() {
            ui.separator();
            ui.heading("チーム");
            for team in self.teams.clone() {
                let selected = self.selected_team.as_deref() == Some(team.team_id.as_str());
                if ui
                    .radio(selected, format!("{} ({})", team.name, team.team_id))
                    .clicked()
                {
                    self.selected_team = Some(team.team_id.clone());
                    backend::set_selected_team(self.selected_team.clone());
                }
            }
        }

        ui.separator();
        ui.heading("証明書");
        if self.logged_in_as.is_none() {
            ui.label("ログインすると証明書の一覧・取り出し・取り消しができます。");
        } else {
            if self.certs.is_empty() {
                ui.label("証明書はまだありません。「証明書を取り出す」で新規作成されます。");
            }
            for cert in self.certs.clone() {
                ui.horizontal(|ui| {
                    ui.label(format!(
                        "{} / {} / シリアル {} / 期限 {}",
                        cert.name, cert.machine_name, cert.serial_number, cert.expiration
                    ));
                    if ui
                        .add_enabled(!self.busy, egui::Button::new("取り消す"))
                        .clicked()
                    {
                        let shared = self.shared.clone();
                        let serial = cert.serial_number.clone();
                        backend::spawn(
                            shared.clone(),
                            backend::revoke_certificate(shared, serial),
                        );
                    }
                });
            }
            ui.horizontal(|ui| {
                ui.label(".p12パスワード（空欄ならmachine ID）");
                ui.add(egui::TextEdit::singleline(&mut self.export_password).password(true));
            });
            ui.horizontal(|ui| {
                if ui
                    .add_enabled(!self.busy, egui::Button::new("証明書を取り出す（.p12書き出し）"))
                    .clicked()
                {
                    if let Some(path) = rfd::FileDialog::new()
                        .add_filter("PKCS#12", &["p12"])
                        .set_file_name("AppNextLoader.p12")
                        .save_file()
                    {
                        let shared = self.shared.clone();
                        let password = self.export_password.clone();
                        backend::spawn(
                            shared.clone(),
                            backend::export_certificate(shared, path, password),
                        );
                    }
                }
                if ui
                    .add_enabled(!self.busy, egui::Button::new("一覧を更新"))
                    .clicked()
                {
                    let shared = self.shared.clone();
                    backend::spawn(shared.clone(), backend::refresh_teams_and_certs(shared));
                }
            });
        }
    }

    fn ui_device(&mut self, ui: &mut egui::Ui) {
        ui.heading("デバイス");
        ui.label("iPadをUSB接続し、iPad側で「信頼」を押してください。ペアリング済みならWi-Fi接続でも表示されます。");
        ui.label(pairing::TRUST_GUIDANCE);
        if ui
            .add_enabled(!self.busy, egui::Button::new("デバイスを再検索"))
            .clicked()
        {
            self.refresh_devices();
        }
        if self.devices.is_empty() {
            ui.label("デバイスが見つかりません。");
        }
        for (index, device) in self.devices.clone().iter().enumerate() {
            let selected = self.selected_device == Some(index);
            if ui
                .radio(
                    selected,
                    format!(
                        "{}（{} / iOS {} / UDID {}）",
                        device.name, device.connection_type, device.version, device.udid
                    ),
                )
                .clicked()
            {
                self.selected_device = Some(index);
                let shared = self.shared.clone();
                let udid = device.udid.clone();
                backend::spawn(
                    shared.clone(),
                    backend::refresh_installed_apps(shared, udid),
                );
            }
        }

        ui.separator();
        ui.heading("インストール済みアプリ");
        if ui
            .add_enabled(!self.busy && self.device().is_some(), egui::Button::new("一覧を更新"))
            .clicked()
        {
            if let Some(device) = self.device() {
                let shared = self.shared.clone();
                backend::spawn(
                    shared.clone(),
                    backend::refresh_installed_apps(shared, device.udid),
                );
            }
        }
        for app in &self.installed_apps {
            ui.label(format!("{} {}（{}）", app.name, app.version, app.bundle_id));
        }
    }

    fn ui_install(&mut self, ui: &mut egui::Ui) {
        ui.heading("IPAインストール（Apple ID署名）");
        if self.logged_in_as.is_none() {
            ui.label("先に「ログイン／証明書」タブでApple IDにログインしてください。");
        }
        if self.device().is_none() {
            ui.label("デバイスが未接続です。「デバイス」タブで確認してください。");
        }
        ui.horizontal(|ui| {
            if ui.button("IPAを選ぶ").clicked() {
                if let Some(path) = rfd::FileDialog::new()
                    .add_filter("iOSアプリ", &["ipa"])
                    .pick_file()
                {
                    self.selected_ipa = Some(path);
                }
            }
            match &self.selected_ipa {
                Some(path) => ui.label(backend::file_name(path)),
                None => ui.label("未選択"),
            };
        });
        ui.checkbox(
            &mut self.place_pairing_on_install,
            "インストール後にペアリングファイルを配置する（AppNext等）",
        );
        let can_install = !self.busy
            && self.logged_in_as.is_some()
            && self.device().is_some()
            && self.selected_ipa.is_some();
        if ui
            .add_enabled(can_install, egui::Button::new("署名してインストール"))
            .clicked()
        {
            if let (Some(device), Some(ipa)) = (self.device(), self.selected_ipa.clone()) {
                let shared = self.shared.clone();
                let place = self.place_pairing_on_install;
                backend::spawn(
                    shared.clone(),
                    backend::install_with_apple_id(shared, device, ipa, place),
                );
            }
        }

        ui.separator();
        ui.heading("AppNext本体");
        ui.label("AppNextソースの最新版を取得して、このiPadへ署名・インストールします。");
        let can_appnext = !self.busy && self.logged_in_as.is_some() && self.device().is_some();
        if ui
            .add_enabled(can_appnext, egui::Button::new("AppNext最新版をインストール"))
            .clicked()
        {
            if let Some(device) = self.device() {
                let shared = self.shared.clone();
                backend::spawn(
                    shared.clone(),
                    backend::install_latest_appnext(shared, device),
                );
            }
        }
    }

    fn ui_library(&mut self, ui: &mut egui::Ui) {
        ui.heading("ライブラリ／リフレッシュ");
        ui.label("このアプリでインストールしたIPAの控えです。リフレッシュは再署名＋再インストールを行います。");
        if self.device().is_none() {
            ui.label("デバイスが未接続です。");
        }
        if self.library_items.is_empty() {
            ui.label("まだ何もインストールしていません。");
        }
        let mut refresh_target: Option<LibraryItem> = None;
        let mut remove_target: Option<String> = None;
        for item in self.library_items.clone() {
            ui.horizontal(|ui| {
                let method = match item.method {
                    InstallMethod::AppleId => "Apple ID",
                    InstallMethod::ExternalCert => "外部証明書",
                };
                ui.label(format!(
                    "{} {}（{} / {} / {}）",
                    item.name, item.version, item.bundle_id, method, item.installed_at
                ));
                let can_refresh = !self.busy
                    && self.device().is_some()
                    && (item.method == InstallMethod::ExternalCert
                        || self.logged_in_as.is_some());
                if ui
                    .add_enabled(can_refresh, egui::Button::new("リフレッシュ"))
                    .clicked()
                {
                    refresh_target = Some(item.clone());
                }
                if ui.button("削除").clicked() {
                    remove_target = Some(item.bundle_id.clone());
                }
            });
        }
        if let Some(item) = refresh_target {
            if let Some(device) = self.device() {
                let shared = self.shared.clone();
                backend::spawn(
                    shared.clone(),
                    backend::refresh_library_item(shared, device, item),
                );
            }
        }
        if let Some(bundle_id) = remove_target {
            match library::remove_from_library(&bundle_id) {
                Ok(()) => {
                    self.library_items = library::load_library();
                    self.log.push(format!("ライブラリから削除しました: {bundle_id}"));
                }
                Err(e) => self.log.push(format!("削除できません: {e}")),
            }
        }
        ui.separator();
        if ui
            .add_enabled(!self.busy && self.device().is_some(), egui::Button::new("全部リフレッシュ"))
            .clicked()
        {
            if let Some(device) = self.device() {
                let shared = self.shared.clone();
                let items = self.library_items.clone();
                backend::spawn(shared.clone(), async move {
                    for item in items {
                        backend::refresh_library_item(shared.clone(), device.clone(), item)
                            .await?;
                    }
                    Ok(())
                });
            }
        }
    }

    fn ui_pairing(&mut self, ui: &mut egui::Ui) {
        ui.heading("ペアリングファイル");
        ui.label("LiveContainer／AppNextの端末内リフレッシュ用ペアリングファイルを生成します。");
        if self.device().is_none() {
            ui.label("デバイスが未接続です。");
            return;
        }
        if ui
            .add_enabled(!self.busy, egui::Button::new("ペアリングファイルを書き出す"))
            .clicked()
        {
            if let Some(path) = rfd::FileDialog::new()
                .add_filter("ペアリングファイル", &["plist", "mobiledevicepairing"])
                .set_file_name("pairingFile.plist")
                .save_file()
            {
                if let Some(device) = self.device() {
                    let shared = self.shared.clone();
                    backend::spawn(
                        shared.clone(),
                        backend::export_pairing_file(shared, device, path),
                    );
                }
            }
        }

        ui.separator();
        ui.heading("インストール済みアプリへ配置");
        let targets = pairing::pairing_targets(&self.installed_apps);
        if targets.is_empty() {
            ui.label("配置先（AppNext / LiveContainer / SideStore / StikDebug / Feather）が見つかりません。「デバイス」タブで一覧を更新してください。");
        }
        for (name, bundle_id, path) in targets {
            ui.horizontal(|ui| {
                ui.label(format!("{name}（{bundle_id}）"));
                if ui
                    .add_enabled(!self.busy, egui::Button::new("配置する"))
                    .clicked()
                {
                    if let Some(device) = self.device() {
                        let shared = self.shared.clone();
                        backend::spawn(
                            shared.clone(),
                            backend::place_pairing(shared, device, bundle_id.clone(), path.clone(), name.clone()),
                        );
                    }
                }
            });
        }
    }

    fn ui_external_cert(&mut self, ui: &mut egui::Ui) {
        ui.heading("外部証明書（E-Sign式）");
        ui.label("Apple IDログインなしで、取り込んだ証明書パッケージ（.zip、または .p12＋.mobileprovision）で署名してインストールします。");
        ui.horizontal(|ui| {
            if ui.button("証明書パッケージを選ぶ").clicked() {
                if let Some(path) = rfd::FileDialog::new()
                    .add_filter("証明書パッケージ", &["zip", "p12", "pfx"])
                    .pick_file()
                {
                    self.ext_package_path = Some(path);
                    self.ext_package = None;
                }
            }
            match &self.ext_package_path {
                Some(path) => ui.label(backend::file_name(path)),
                None => ui.label("未選択"),
            };
        });
        ui.horizontal(|ui| {
            ui.label(".p12パスワード（空欄ならパッケージ内txt→空）");
            ui.add(egui::TextEdit::singleline(&mut self.ext_password).password(true));
        });
        if ui
            .add_enabled(self.ext_package_path.is_some(), egui::Button::new("証明書を読み込む"))
            .clicked()
        {
            if let Some(path) = self.ext_package_path.clone() {
                match extcert::load_package(&path, &self.ext_password) {
                    Ok(package) => {
                        self.log.push(format!(
                            "外部証明書を読み込みました: チーム {} / App ID {} / {}",
                            package.team_id, package.app_id, package.profile_name
                        ));
                        self.ext_package = Some(package);
                    }
                    Err(e) => self.log.push(format!("エラー: {e}")),
                }
            }
        }
        if let Some(package) = &self.ext_package {
            ui.label(format!(
                "チーム: {} / App ID: {} / プロファイル: {} / 期限: {}",
                package.team_id, package.app_id, package.profile_name, package.expiration
            ));
        }

        ui.separator();
        ui.horizontal(|ui| {
            if ui.button("IPAを選ぶ").clicked() {
                if let Some(path) = rfd::FileDialog::new()
                    .add_filter("iOSアプリ", &["ipa"])
                    .pick_file()
                {
                    self.ext_ipa = Some(path);
                }
            }
            match &self.ext_ipa {
                Some(path) => ui.label(backend::file_name(path)),
                None => ui.label("未選択"),
            };
        });
        let can_install = !self.busy
            && self.device().is_some()
            && self.ext_package.is_some()
            && self.ext_ipa.is_some();
        if ui
            .add_enabled(can_install, egui::Button::new("外部証明書で署名してインストール"))
            .clicked()
        {
            if let (Some(device), Some(ipa), Some(package)) =
                (self.device(), self.ext_ipa.clone(), self.ext_package.clone())
            {
                let shared = self.shared.clone();
                backend::spawn(
                    shared.clone(),
                    backend::install_with_external_cert(shared, device, ipa, package),
                );
            }
        }
        ui.label("注意: インストール後はライブラリに控えられ、証明書パッケージもリフレッシュ用にこのMacへ保存されます。");
    }

    fn jit_script(&mut self) -> Option<Option<(String, String)>> {
        // None = 入力エラー（ログ済み）、Some(None) = スクリプトなし
        match self.jit_script_choice {
            JitScriptChoice::Universal => Some(Some((
                "universal.js（同梱）".to_string(),
                jit::UNIVERSAL_SCRIPT.to_string(),
            ))),
            JitScriptChoice::None => Some(None),
            JitScriptChoice::CustomText => {
                if self.jit_custom_text.trim().is_empty() {
                    self.log
                        .push("[JIT] カスタムスクリプトが空です".to_string());
                    None
                } else {
                    Some(Some((
                        "カスタム（貼り付け）".to_string(),
                        self.jit_custom_text.clone(),
                    )))
                }
            }
            JitScriptChoice::CustomFile => match &self.jit_custom_file {
                Some(path) => match std::fs::read_to_string(path) {
                    Ok(body) => Some(Some((backend::file_name(path), body))),
                    Err(e) => {
                        self.log
                            .push(format!("[JIT] スクリプトを読めません: {e}"));
                        None
                    }
                },
                None => {
                    self.log
                        .push("[JIT] カスタムスクリプトファイルを選んでください".to_string());
                    None
                }
            },
        }
    }

    fn ui_jit(&mut self, ui: &mut egui::Ui) {
        ui.heading("JIT有効化（Macから）");
        ui.label(
            "USB（ペアリング済みならWi-Fi）接続したiPad上のAppNext等へ、debugserver経由でJITを有効化します。Apple IDログインは不要です。",
        );
        ui.label(
            "手順: ①「準備」でDDIをマウント ②AppNextを起動してプロセス一覧を更新し対象を選ぶ（またはアプリを起動してJIT） ③「JITを有効化」。TXM機（iOS 26以降）では、実行中にAppNext側でゲストアプリを起動すると完了します。",
        );
        ui.label(
            "対象は署名して入れたアプリ（get-task-allow付き）だけです。インストール済みアプリ全件は表示しません。AppNext内で動くゲストはホスト（AppNext / LiveContainer）と同じプロセス、マルチタスクのゲストは LiveProcess プロセスが対象です。",
        );
        egui::CollapsingHeader::new("信頼の通知が来ないとき")
            .default_open(true)
            .show(ui, |ui| {
                ui.label(pairing::TRUST_GUIDANCE);
            });
        if self.device().is_none() {
            ui.label("デバイスが未接続です。「デバイス」タブで確認してください。");
        }
        ui.horizontal(|ui| {
            ui.label("状態:");
            ui.strong(&self.jit_state);
            if self.busy {
                ui.spinner();
                if ui.button("中止").clicked() {
                    self.shared
                        .jit_cancel
                        .store(true, std::sync::atomic::Ordering::SeqCst);
                    self.log.push("[JIT] 中止を要求しました".to_string());
                }
            }
        });

        ui.separator();
        ui.heading("1. 準備（デベロッパモード／DDI）");
        ui.horizontal(|ui| {
            if ui
                .add_enabled(
                    !self.busy && self.device().is_some(),
                    egui::Button::new("準備（DDI確認・マウント）"),
                )
                .clicked()
            {
                if let Some(device) = self.device() {
                    let shared = self.shared.clone();
                    let ddi_dir = self.jit_ddi_dir.clone();
                    backend::spawn(
                        shared.clone(),
                        jit::prepare_device(shared, device, ddi_dir, false),
                    );
                }
            }
            if ui
                .add_enabled(
                    !self.busy && self.device().is_some(),
                    egui::Button::new("DDIを取り直して準備"),
                )
                .clicked()
            {
                if let Some(device) = self.device() {
                    let shared = self.shared.clone();
                    let ddi_dir = self.jit_ddi_dir.clone();
                    backend::spawn(
                        shared.clone(),
                        jit::prepare_device(shared, device, ddi_dir, true),
                    );
                }
            }
            if ui.button("DDIフォルダを選ぶ（任意）").clicked() {
                if let Some(path) = rfd::FileDialog::new().pick_folder() {
                    self.jit_ddi_dir = Some(path);
                }
            }
            match &self.jit_ddi_dir {
                Some(path) => ui.label(path.display().to_string()),
                None => ui.label("DDI: Xcode同梱分→キャッシュ→自動ダウンロード"),
            };
        });

        ui.separator();
        ui.heading("2. スクリプト");
        ui.horizontal(|ui| {
            ui.radio_value(
                &mut self.jit_script_choice,
                JitScriptChoice::Universal,
                "universal（同梱・TXM対応）",
            );
            ui.radio_value(
                &mut self.jit_script_choice,
                JitScriptChoice::CustomFile,
                "カスタムファイル",
            );
            ui.radio_value(
                &mut self.jit_script_choice,
                JitScriptChoice::CustomText,
                "カスタム貼り付け",
            );
            ui.radio_value(
                &mut self.jit_script_choice,
                JitScriptChoice::None,
                "なし（attach→detachのみ）",
            );
        });
        match self.jit_script_choice {
            JitScriptChoice::CustomFile => {
                ui.horizontal(|ui| {
                    if ui.button("スクリプトファイルを選ぶ").clicked() {
                        if let Some(path) = rfd::FileDialog::new()
                            .add_filter("JavaScript", &["js"])
                            .pick_file()
                        {
                            self.jit_custom_file = Some(path);
                        }
                    }
                    match &self.jit_custom_file {
                        Some(path) => ui.label(backend::file_name(path)),
                        None => ui.label("未選択"),
                    };
                });
            }
            JitScriptChoice::CustomText => {
                ui.add(
                    egui::TextEdit::multiline(&mut self.jit_custom_text)
                        .desired_rows(8)
                        .code_editor()
                        .hint_text("get_pid() / send_command(cmd) / log(...) / prepare_memory_region(addr, len) / hasTXM() が使えます"),
                );
            }
            _ => {}
        }

        ui.separator();
        ui.heading("3-A. 署名して入れたアプリ（実行中）へJIT");
        ui.label("署名して入れたアプリ（get-task-allow付き）のプロセスとLiveProcessだけを表示します。");
        ui.horizontal(|ui| {
            if ui
                .add_enabled(
                    !self.busy && self.device().is_some(),
                    egui::Button::new("プロセス一覧を更新"),
                )
                .clicked()
            {
                if let Some(device) = self.device() {
                    let shared = self.shared.clone();
                    backend::spawn(shared.clone(), jit::list_processes(shared, device));
                }
            }
            ui.label("検索:");
            ui.text_edit_singleline(&mut self.jit_search);
        });
        let search = self.jit_search.to_lowercase();
        let mut shown = 0usize;
        egui::ScrollArea::vertical()
            .id_salt("jit_processes")
            .max_height(220.0)
            .show(ui, |ui| {
                for process in self.jit_processes.clone() {
                    let label = if process.real_app_name.is_empty()
                        || process.real_app_name == process.name
                    {
                        process.name.clone()
                    } else {
                        format!("{}（{}）", process.name, process.real_app_name)
                    };
                    if !search.is_empty()
                        && !label.to_lowercase().contains(&search)
                        && !process.pid.to_string().contains(&search)
                    {
                        continue;
                    }
                    shown += 1;
                    let selected = self.jit_selected_pid == Some(process.pid);
                    if ui
                        .radio(
                            selected,
                            format!(
                                "{label} — PID {}{}",
                                process.pid,
                                if process.bundle_id.is_empty() {
                                    " [LiveProcess]".to_string()
                                } else {
                                    format!(" [{}]", process.bundle_id)
                                }
                            ),
                        )
                        .clicked()
                    {
                        self.jit_selected_pid = Some(process.pid);
                    }
                }
                if shown == 0 {
                    ui.label("署名して入れたアプリのプロセスがありません。対象アプリ（AppNext等）を起動してから「プロセス一覧を更新」を押してください。判定できない場合は全件表示に戻さず、理由をログに出します。");
                }
            });
        let selected_process = self
            .jit_selected_pid
            .and_then(|pid| self.jit_processes.iter().find(|p| p.pid == pid).cloned());
        if ui
            .add_enabled(
                !self.busy && self.device().is_some() && selected_process.is_some(),
                egui::Button::new("選んだプロセスへJITを有効化"),
            )
            .clicked()
        {
            if let (Some(device), Some(process)) = (self.device(), selected_process.clone()) {
                if let Some(script) = self.jit_script() {
                    let shared = self.shared.clone();
                    let ddi_dir = self.jit_ddi_dir.clone();
                    let label = if process.real_app_name.is_empty() {
                        process.name.clone()
                    } else {
                        process.real_app_name.clone()
                    };
                    backend::spawn(
                        shared.clone(),
                        jit::enable_jit(
                            shared,
                            device,
                            jit::JitTarget::Pid {
                                pid: process.pid,
                                label,
                            },
                            script,
                            ddi_dir,
                        ),
                    );
                }
            }
        }

        ui.separator();
        ui.heading("3-B. 署名して入れたアプリを起動してJIT");
        ui.label("署名して入れたアプリ（get-task-allow付き）だけを表示します。Bundle IDの手入力はできません。");
        if ui
            .add_enabled(
                !self.busy && self.device().is_some(),
                egui::Button::new("署名済みアプリ一覧を更新"),
            )
            .clicked()
        {
            if let Some(device) = self.device() {
                let shared = self.shared.clone();
                backend::spawn(
                    shared.clone(),
                    backend::refresh_installed_apps(shared, device.udid),
                );
            }
        }
        egui::ScrollArea::vertical()
            .id_salt("jit_installed_apps")
            .max_height(140.0)
            .show(ui, |ui| {
                for app in self.installed_apps.iter().filter(|a| a.get_task_allow).cloned().collect::<Vec<_>>() {
                    let selected = self.jit_launch_bundle == app.bundle_id;
                    if ui
                        .radio(
                            selected,
                            format!("{} {}（{}）", app.name, app.version, app.bundle_id),
                        )
                        .clicked()
                    {
                        self.jit_launch_bundle = app.bundle_id.clone();
                    }
                }
                if self.installed_apps.iter().all(|a| !a.get_task_allow) {
                    if !self.installed_apps.is_empty()
                        && self.installed_apps.iter().all(|a| !a.entitlements_known)
                    {
                        ui.label("署名情報（Entitlements）を取得できないため、署名して入れたアプリを判定できません。全件表示には戻しません。iPadのロックを解除し、USBで再接続してから「署名済みアプリ一覧を更新」を押してください。");
                        ui.label(pairing::TRUST_GUIDANCE);
                    } else {
                        ui.label("署名して入れたアプリが見つかりません。「署名済みアプリ一覧を更新」を押してください。");
                    }
                }
            });
        ui.checkbox(&mut self.jit_kill_existing, "起動中の同じアプリを終了してから起動");
        if ui
            .add_enabled(
                !self.busy
                    && self.device().is_some()
                    && self
                        .installed_apps
                        .iter()
                        .any(|a| a.get_task_allow && a.bundle_id == self.jit_launch_bundle),
                egui::Button::new("アプリを起動してJITを有効化"),
            )
            .clicked()
        {
            if let Some(device) = self.device() {
                if let Some(script) = self.jit_script() {
                    let shared = self.shared.clone();
                    let ddi_dir = self.jit_ddi_dir.clone();
                    let bundle_id = self.jit_launch_bundle.trim().to_string();
                    let label = self
                        .installed_apps
                        .iter()
                        .find(|a| a.bundle_id == bundle_id)
                        .map(|a| a.name.clone())
                        .unwrap_or_else(|| bundle_id.clone());
                    let kill_existing = self.jit_kill_existing;
                    backend::spawn(
                        shared.clone(),
                        jit::enable_jit(
                            shared,
                            device,
                            jit::JitTarget::Launch {
                                bundle_id,
                                label,
                                kill_existing,
                            },
                            script,
                            ddi_dir,
                        ),
                    );
                }
            }
        }

        ui.separator();
        ui.label(
            "うまくいかないとき: ①iPadのロック解除と「信頼」 ②デベロッパモード有効化 ③USB接続で試す ④対象アプリを一度終了して起動し直す ⑤「DDIを取り直して準備」。ログ（下部）に理由が出ます。",
        );
        ui.label(pairing::TRUST_GUIDANCE);
    }

    fn ui_update(&mut self, ui: &mut egui::Ui) {
        ui.heading("アップデート");
        ui.label(format!("現在のバージョン: {VERSION}"));
        match update::current_app_bundle() {
            Some(bundle) => {
                ui.label(format!("アプリの場所: {}", bundle.display()));
            }
            None => {
                ui.colored_label(
                    egui::Color32::from_rgb(220, 160, 60),
                    "アプリ（.app）から起動していないため、自動更新はできません",
                );
            }
        }
        ui.add_space(6.0);
        ui.label(&self.update_status);
        if self.update_busy {
            ui.add(egui::ProgressBar::new(self.update_progress).show_percentage());
        }
        ui.add_space(6.0);
        ui.horizontal(|ui| {
            if ui
                .add_enabled(!self.update_busy, egui::Button::new("最新版を確認"))
                .clicked()
            {
                self.update_busy = true;
                self.update_status = "最新版を確認中…".to_string();
                update::check_latest(self.update_tx.clone());
            }
            if let Some(info) = self.update_latest.clone() {
                let newer = update::is_newer(&info.version, VERSION);
                let label = if newer {
                    format!("{} に更新する", info.version)
                } else {
                    format!("{} を入れ直す", info.version)
                };
                if ui
                    .add_enabled(!self.update_busy, egui::Button::new(label))
                    .clicked()
                {
                    self.update_busy = true;
                    self.update_progress = 0.0;
                    self.update_done_bundle = None;
                    self.update_status = "更新を開始します…".to_string();
                    update::perform_update(info, self.update_tx.clone());
                }
            }
            if let Some(bundle) = self.update_done_bundle.clone() {
                if ui.button("新しい版で再起動").clicked() {
                    update::restart_with(&bundle);
                }
            }
        });
        if let Some(info) = &self.update_latest {
            ui.add_space(10.0);
            ui.separator();
            ui.label(format!(
                "最新版: {}（{} 公開、約 {:.1} MB）",
                info.version,
                info.published_at,
                info.zip_size as f64 / 1_000_000.0
            ));
            if !info.notes.trim().is_empty() {
                ui.add_space(4.0);
                ui.label("更新内容:");
                ui.label(info.notes.trim());
            }
        }
        ui.add_space(10.0);
        ui.separator();
        ui.label("更新はこのアプリの中で完結します。ダウンロードしたzipを自分で展開する必要はありません。");
        ui.label("更新後は「新しい版で再起動」を押してください。開けない場合は、アプリを右クリック→「開く」をお試しください。");

        // タブを初めて開いたら自動で確認する
        if !self.update_checked && !self.update_busy {
            self.update_busy = true;
            self.update_status = "最新版を確認中…".to_string();
            update::check_latest(self.update_tx.clone());
        }
    }

    fn ui_dialogs(&mut self, ctx: &egui::Context) {
        if let Some(mut pending) = self.pending_2fa.take() {
            let mut keep_open = true;
            egui::Window::new("2要素認証")
                .collapsible(false)
                .resizable(false)
                .show(ctx, |ui| {
                    ui.label(&pending.message);
                    ui.horizontal(|ui| {
                        ui.label("確認コード");
                        ui.text_edit_singleline(&mut pending.code);
                    });
                    ui.horizontal(|ui| {
                        if ui.button("送信").clicked() {
                            let _ = pending
                                .reply
                                .send(TwoFactorChoice::Submit(pending.code.trim().to_string()));
                            keep_open = false;
                        }
                        if ui.button("再送").clicked() {
                            let _ = pending.reply.send(TwoFactorChoice::Resend);
                            keep_open = false;
                        }
                        if ui.button("デバイスへ送る").clicked() {
                            let _ = pending.reply.send(TwoFactorChoice::SendToDevices);
                            keep_open = false;
                        }
                        if ui.button("キャンセル").clicked() {
                            let _ = pending.reply.send(TwoFactorChoice::Cancel);
                            keep_open = false;
                        }
                    });
                    for (id, number) in pending.numbers.clone() {
                        if ui.button(format!("SMSを {number} へ送る")).clicked() {
                            let _ = pending.reply.send(TwoFactorChoice::SendSms(id));
                            keep_open = false;
                        }
                    }
                });
            if keep_open {
                self.pending_2fa = Some(pending);
            }
        }

        if let Some(mut pending) = self.pending_max_certs.take() {
            let mut keep_open = true;
            egui::Window::new("証明書の上限")
                .collapsible(false)
                .resizable(false)
                .show(ctx, |ui| {
                    ui.label("開発用証明書の上限に達しています。新規作成するには、取り消す証明書を選んでください。");
                    for (index, cert) in pending.certs.clone().iter().enumerate() {
                        ui.checkbox(
                            &mut pending.checked[index],
                            format!(
                                "{} / {} / シリアル {}",
                                cert.name, cert.machine_name, cert.serial_number
                            ),
                        );
                    }
                    ui.horizontal(|ui| {
                        if ui.button("選んだ証明書を取り消して続行").clicked() {
                            let serials: Vec<String> = pending
                                .certs
                                .iter()
                                .zip(pending.checked.iter())
                                .filter(|(_, checked)| **checked)
                                .map(|(cert, _)| cert.serial_number.clone())
                                .collect();
                            let _ = pending.reply.send(if serials.is_empty() {
                                None
                            } else {
                                Some(serials)
                            });
                            keep_open = false;
                        }
                        if ui.button("キャンセル").clicked() {
                            let _ = pending.reply.send(None);
                            keep_open = false;
                        }
                    });
                });
            if keep_open {
                self.pending_max_certs = Some(pending);
            }
        }
    }
}

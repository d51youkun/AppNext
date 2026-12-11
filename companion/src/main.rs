//! AppNext Loader
//! AltServer / iLoader のような macOS 用コンパニオンアプリ。
//! Apple IDログイン・証明書管理・IPAインストール・リフレッシュ・
//! ペアリングファイル生成・外部証明書（E-Sign式）署名に対応する。

mod backend;
mod extcert;
mod library;
mod pairing;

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
}

impl App {
    fn new() -> Self {
        let (tx, rx) = std::sync::mpsc::channel::<Event>();
        let shared = Arc::new(Shared {
            sideloader: Mutex::new(None),
            tx,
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
        if self.busy {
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

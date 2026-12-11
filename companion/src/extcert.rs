//! 外部証明書パッケージ（E-Sign式 .p12 + .mobileprovision、ZIP含む）での署名。
//! 署名エンジンは isideload と同じ apple-codesign-quick を使う。

use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use apple_codesign_quick::{BundleSigningSettings, ProvisioningProfile, RustCryptoCmsSigner, sign_bundle};
use isideload::sideload::cert_identity::CertificateIdentity;
use rsa::pkcs8::DecodePrivateKey;
use x509_cert::der::Decode;

#[derive(Debug, Clone)]
pub struct ExternalCertPackage {
    pub p12: Vec<u8>,
    pub mobileprovision: Vec<u8>,
    pub password: String,
    pub team_id: String,
    pub app_id: String,
    pub profile_name: String,
    pub expiration: String,
}

fn profile_info(mobileprovision: &[u8]) -> Result<(String, String, String, String), String> {
    let profile = ProvisioningProfile::parse(mobileprovision)
        .map_err(|e| format!("プロビジョニングプロファイルを解析できません: {e}"))?;
    let plist = profile.plist();
    let name = plist
        .get("Name")
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    let expiration = plist
        .get("ExpirationDate")
        .and_then(|v| v.as_date())
        .map(|d| format!("{:?}", d))
        .unwrap_or_default();
    let app_id = profile
        .entitlements()
        .get("application-identifier")
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    Ok((profile.team_id().to_string(), app_id, name, expiration))
}

/// ZIP または .p12 ファイルから証明書パッケージを読み込む。
/// - ZIP: 中の .p12 / .mobileprovision / パスワード .txt を自動で拾う
/// - .p12: 同フォルダの .mobileprovision と .txt も拾う
/// パスワード解決順: 明示入力 > パッケージ内txt > 空文字
pub fn load_package(path: &Path, password_input: &str) -> Result<ExternalCertPackage, String> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_lowercase();
    let (p12, mobileprovision, txt_password) = if ext == "zip" {
        load_from_zip(path)?
    } else if ext == "p12" || ext == "pfx" {
        load_from_p12(path)?
    } else {
        return Err("証明書パッケージは .zip か .p12 を選んでください".to_string());
    };
    let password = if !password_input.is_empty() {
        password_input.to_string()
    } else if let Some(txt) = txt_password {
        txt.trim().to_string()
    } else {
        String::new()
    };
    // p12 が開けるか先に確認する
    let _ = identity_from_p12(&p12, &password)?;
    let (team_id, app_id, profile_name, expiration) = profile_info(&mobileprovision)?;
    Ok(ExternalCertPackage {
        p12,
        mobileprovision,
        password,
        team_id,
        app_id,
        profile_name,
        expiration,
    })
}

fn load_from_zip(path: &Path) -> Result<(Vec<u8>, Vec<u8>, Option<String>), String> {
    let file = fs::File::open(path).map_err(|e| format!("ZIPを開けません: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("ZIPとして読めません: {e}"))?;
    let mut p12: Option<Vec<u8>> = None;
    let mut profile: Option<Vec<u8>> = None;
    let mut password: Option<String> = None;
    for i in 0..archive.len() {
        let mut entry = archive.by_index(i).map_err(|e| e.to_string())?;
        if !entry.is_file() {
            continue;
        }
        let name = entry.name().to_lowercase();
        let mut buf = Vec::new();
        entry.read_to_end(&mut buf).map_err(|e| e.to_string())?;
        if name.ends_with(".p12") || name.ends_with(".pfx") {
            p12 = Some(buf);
        } else if name.ends_with(".mobileprovision") {
            profile = Some(buf);
        } else if name.ends_with(".txt") {
            if let Ok(text) = String::from_utf8(buf) {
                let trimmed = text.trim().to_string();
                if !trimmed.is_empty() && password.is_none() {
                    password = Some(trimmed);
                }
            }
        }
    }
    match (p12, profile) {
        (Some(p), Some(m)) => Ok((p, m, password)),
        (None, _) => Err("ZIP内に .p12 が見つかりません".to_string()),
        (_, None) => Err("ZIP内に .mobileprovision が見つかりません".to_string()),
    }
}

fn load_from_p12(path: &Path) -> Result<(Vec<u8>, Vec<u8>, Option<String>), String> {
    let p12 = fs::read(path).map_err(|e| format!(".p12を読めません: {e}"))?;
    let dir = path.parent().unwrap_or(Path::new("."));
    let mut profile: Option<Vec<u8>> = None;
    let mut password: Option<String> = None;
    if let Ok(entries) = fs::read_dir(dir) {
        for entry in entries.flatten() {
            let p = entry.path();
            let ext = p
                .extension()
                .and_then(|e| e.to_str())
                .unwrap_or("")
                .to_lowercase();
            if ext == "mobileprovision" && profile.is_none() {
                profile = fs::read(&p).ok();
            } else if ext == "txt" && password.is_none() {
                if let Ok(text) = fs::read_to_string(&p) {
                    let trimmed = text.trim().to_string();
                    if !trimmed.is_empty() {
                        password = Some(trimmed);
                    }
                }
            }
        }
    }
    let profile = profile.ok_or_else(|| {
        "同じフォルダに .mobileprovision が見つかりません（ZIPパッケージでも可）".to_string()
    })?;
    Ok((p12, profile, password))
}

pub fn identity_from_p12(p12: &[u8], password: &str) -> Result<CertificateIdentity, String> {
    let keystore = p12_keystore::KeyStore::from_pkcs12(
        p12,
        password,
        p12_keystore::Pkcs12ImportPolicy::Strict,
    )
    .map_err(|e| format!(".p12を開けません（パスワード違いの可能性）: {e:?}"))?;
    let (_, chain) = keystore
        .private_key_chain()
        .ok_or_else(|| ".p12に秘密鍵が含まれていません".to_string())?;
    let private_key = rsa::RsaPrivateKey::from_pkcs8_der(chain.key().as_der())
        .map_err(|e| format!("秘密鍵を解析できません: {e}"))?;
    let cert_der = chain
        .certs()
        .first()
        .ok_or_else(|| ".p12に証明書が含まれていません".to_string())?
        .as_der()
        .to_vec();
    let certificate = x509_cert::Certificate::from_der(&cert_der)
        .map_err(|e| format!("証明書を解析できません: {e}"))?;
    Ok(CertificateIdentity {
        machine_id: String::new(),
        machine_name: "external".to_string(),
        private_key,
        certificate,
    })
}

/// IPAを展開して外部証明書で署名し、署名済み .app のパスを返す。
/// プロファイルのApp IDが明示指定でIPAのバンドルIDと違う場合は、
/// メインバンドルIDをプロファイル側に合わせて書き換える。
pub fn sign_ipa_with_external_cert(
    ipa_path: &Path,
    package: &ExternalCertPackage,
    log: &dyn Fn(String),
) -> Result<PathBuf, String> {
    let identity = identity_from_p12(&package.p12, &package.password)?;
    let profile = ProvisioningProfile::parse(&package.mobileprovision)
        .map_err(|e| format!("プロファイルを解析できません: {e}"))?;

    // IPA展開
    let work = std::env::temp_dir().join(format!("appnext-loader-ext-{}", uuid::Uuid::new_v4()));
    fs::create_dir_all(&work).map_err(|e| e.to_string())?;
    let file = fs::File::open(ipa_path).map_err(|e| format!("IPAを開けません: {e}"))?;
    let mut archive = zip::ZipArchive::new(file).map_err(|e| format!("IPA(zip)として読めません: {e}"))?;
    archive
        .extract(&work)
        .map_err(|e| format!("IPAを展開できません: {e}"))?;
    let payload = work.join("Payload");
    let mut app_dir: Option<PathBuf> = None;
    for entry in fs::read_dir(&payload).map_err(|e| format!("Payloadがありません: {e}"))? {
        let entry = entry.map_err(|e| e.to_string())?;
        if entry.path().extension().is_some_and(|x| x == "app") {
            app_dir = Some(entry.path());
            break;
        }
    }
    let app_dir = app_dir.ok_or_else(|| "Payload内に .app が見つかりません".to_string())?;

    // バンドルID調整
    let info_path = app_dir.join("Info.plist");
    let info_bytes = fs::read(&info_path).map_err(|e| e.to_string())?;
    let mut info = plist::Value::from_reader(std::io::Cursor::new(info_bytes))
        .map_err(|e| format!("Info.plistを解析できません: {e}"))?;
    let current_id = info
        .as_dictionary()
        .and_then(|d| d.get("CFBundleIdentifier"))
        .and_then(|v| v.as_string())
        .unwrap_or("")
        .to_string();
    // application-identifier は "TEAMID.bundle.id" 形式（ワイルドカード含む場合あり）
    let profile_bundle = package
        .app_id
        .split_once('.')
        .map(|(_, rest)| rest.to_string())
        .unwrap_or_default();
    if !profile_bundle.is_empty()
        && !profile_bundle.contains('*')
        && profile_bundle != current_id
    {
        log(format!(
            "バンドルIDをプロファイルに合わせて書き換えます: {current_id} → {profile_bundle}"
        ));
        if let Some(dict) = info.as_dictionary_mut() {
            dict.insert(
                "CFBundleIdentifier".to_string(),
                plist::Value::String(profile_bundle),
            );
        }
        let mut out = Vec::new();
        info.to_writer_xml(&mut out).map_err(|e| e.to_string())?;
        fs::write(&info_path, out).map_err(|e| e.to_string())?;
    }

    let chain = identity
        .profile_to_certificate_chain(&profile)
        .map_err(|e| format!("証明書チェーンを構築できません: {e}"))?;
    let signer = RustCryptoCmsSigner::new(
        identity.private_key.clone(),
        identity.certificate.clone(),
        chain,
    );
    let mut settings = BundleSigningSettings::new(
        &package.team_id,
        profile.entitlements().clone(),
        Some(&signer),
    );
    settings.embedded_mobileprovision = Some(&package.mobileprovision);
    sign_bundle(&app_dir, &settings).map_err(|e| format!("署名に失敗しました: {e}"))?;
    log("外部証明書で署名しました".to_string());
    Ok(app_dir)
}

/// リフレッシュ用に証明書パッケージを保存する。
pub fn save_package(dir: &Path, package: &ExternalCertPackage) -> Result<(), String> {
    fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    fs::write(dir.join("cert.p12"), &package.p12).map_err(|e| e.to_string())?;
    fs::write(dir.join("profile.mobileprovision"), &package.mobileprovision)
        .map_err(|e| e.to_string())?;
    fs::write(dir.join("password.txt"), &package.password).map_err(|e| e.to_string())?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        for name in ["cert.p12", "password.txt"] {
            let _ = fs::set_permissions(dir.join(name), fs::Permissions::from_mode(0o600));
        }
    }
    Ok(())
}

pub fn load_saved_package(dir: &Path) -> Result<ExternalCertPackage, String> {
    let p12 = fs::read(dir.join("cert.p12"))
        .map_err(|_| "保存済み外部証明書が見つかりません".to_string())?;
    let mobileprovision = fs::read(dir.join("profile.mobileprovision"))
        .map_err(|_| "保存済みプロファイルが見つかりません".to_string())?;
    let password = fs::read_to_string(dir.join("password.txt")).unwrap_or_default();
    let (team_id, app_id, profile_name, expiration) = profile_info(&mobileprovision)?;
    Ok(ExternalCertPackage {
        p12,
        mobileprovision,
        password: password.trim().to_string(),
        team_id,
        app_id,
        profile_name,
        expiration,
    })
}

use crate::models::{OAuthStatus, VaultError, VaultResult};
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::io::{Read, Write};
use std::net::TcpListener;
use std::time::{Duration, Instant};
use url::Url;

pub const DRIVE_APPDATA_SCOPE: &str = "https://www.googleapis.com/auth/drive.appdata";
pub const PROFILE_SCOPES: &str =
    "openid email profile https://www.googleapis.com/auth/drive.appdata";

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SavedTokens {
    pub access_token: String,
    pub refresh_token: Option<String>,
    pub expires_at_epoch_secs: i64,
    pub account_id: String,
    pub email: String,
    pub name: Option<String>,
    pub picture: Option<String>,
    pub client_id: String,
    #[serde(default)]
    pub client_secret: String,
}

pub struct PkcePair {
    pub verifier: String,
    pub challenge: String,
    pub state: String,
}

impl PkcePair {
    pub fn generate() -> Self {
        let mut verifier_bytes = [0u8; 48];
        let mut state_bytes = [0u8; 24];
        let mut rng = rand::thread_rng();
        rng.fill_bytes(&mut verifier_bytes);
        rng.fill_bytes(&mut state_bytes);
        let verifier = URL_SAFE_NO_PAD.encode(verifier_bytes);
        let challenge = URL_SAFE_NO_PAD.encode(Sha256::digest(verifier.as_bytes()));
        let state = URL_SAFE_NO_PAD.encode(state_bytes);
        Self {
            verifier,
            challenge,
            state,
        }
    }
}

pub fn build_auth_url(
    client_id: &str,
    redirect_uri: &str,
    pkce: &PkcePair,
) -> VaultResult<String> {
    if !client_id.trim().ends_with(".apps.googleusercontent.com") {
        return Err(VaultError::Auth(
            "Enter a valid Google OAuth Desktop Client ID ending in .apps.googleusercontent.com.".into(),
        ));
    }
    let mut url = Url::parse("https://accounts.google.com/o/oauth2/v2/auth")
        .map_err(|e| VaultError::Message(e.to_string()))?;
    url.query_pairs_mut()
        .append_pair("client_id", client_id.trim())
        .append_pair("redirect_uri", redirect_uri)
        .append_pair("response_type", "code")
        .append_pair("scope", PROFILE_SCOPES)
        .append_pair("code_challenge", &pkce.challenge)
        .append_pair("code_challenge_method", "S256")
        .append_pair("state", &pkce.state)
        .append_pair("access_type", "offline")
        .append_pair("prompt", "select_account consent");
    Ok(url.to_string())
}

pub fn parse_oauth_callback_query(request_line: &str, expected_state: &str) -> VaultResult<String> {
    let path = request_line
        .split_whitespace()
        .nth(1)
        .ok_or_else(|| VaultError::Auth("Invalid OAuth callback request.".into()))?;
    let parsed = Url::parse(&format!("http://127.0.0.1{path}"))
        .map_err(|_| VaultError::Auth("Malformed OAuth callback URL.".into()))?;
    let mut code: Option<String> = None;
    let mut state: Option<String> = None;
    let mut err: Option<String> = None;
    for (k, v) in parsed.query_pairs() {
        match k.as_ref() {
            "code" => code = Some(v.into_owned()),
            "state" => state = Some(v.into_owned()),
            "error" => err = Some(v.into_owned()),
            _ => {}
        }
    }
    if let Some(e) = err {
        return Err(VaultError::Auth(format!("Google sign-in denied: {e}")));
    }
    if state.as_deref() != Some(expected_state) {
        return Err(VaultError::Auth(
            "OAuth state mismatch rejected for security.".into(),
        ));
    }
    code.ok_or_else(|| VaultError::Auth("Google did not return an authorization code.".into()))
}

fn branded_callback_html(ok: bool, title: &str, subtitle: &str) -> String {
    let accent = if ok { "#4f8c6c" } else { "#91463f" };
    let badge = if ok { "#e1f3e9" } else { "#f4dad7" };
    format!(
        r#"<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1" />
<title>Vaulty Sign-In</title>
<style>
  body {{ margin:0; font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif; background:#EDE9E2; color:#2B2D2F; display:grid; place-items:center; min-height:100vh; }}
  .card {{ background:#FDFBF7; border:1px solid #CBC5BB; border-radius:18px; padding:36px 32px; max-width:420px; width:90%; text-align:center; box-shadow:0 12px 32px rgba(43,45,47,0.08); }}
  .pill {{ display:inline-block; padding:6px 14px; border-radius:999px; background:{badge}; color:{accent}; font-weight:600; font-size:13px; margin-bottom:16px; }}
  h1 {{ font-size:22px; margin:0 0 8px; font-weight:600; }}
  p {{ font-size:14px; color:#5E6164; margin:0; line-height:1.5; }}
</style>
</head>
<body>
  <div class="card">
    <div class="pill">Vaulty Desktop</div>
    <h1>{title}</h1>
    <p>{subtitle}</p>
  </div>
</body>
</html>"#
    )
}

#[derive(Deserialize)]
struct TokenResponse {
    access_token: String,
    refresh_token: Option<String>,
    expires_in: Option<i64>,
}

#[derive(Deserialize)]
struct DriveAboutResponse {
    user: Option<DriveUser>,
}

#[derive(Deserialize)]
struct DriveUser {
    #[serde(rename = "permissionId")]
    permission_id: Option<String>,
    #[serde(rename = "emailAddress")]
    email_address: Option<String>,
    #[serde(rename = "displayName")]
    display_name: Option<String>,
    #[serde(rename = "photoLink")]
    photo_link: Option<String>,
}

/// Runs the full RFC 8252 loopback + PKCE desktop OAuth flow with progress updates.
/// Uses the system browser (avoiding Google's `disallowed_useragent` block on embedded WebViews)
/// while the branded Vaulty OAuth window displays live status, steps, and controls.
pub fn run_pkce_login(
    client_id: String,
    client_secret: String,
    mut on_status: impl FnMut(OAuthStatus),
    cancel_check: impl Fn() -> bool,
) -> VaultResult<SavedTokens> {
    let listener = TcpListener::bind("127.0.0.1:0")
        .map_err(|e| VaultError::Message(format!("Could not bind local OAuth callback port: {e}")))?;
    listener.set_nonblocking(true)?;
    let port = listener.local_addr()?.port();
    let redirect_uri = format!("http://127.0.0.1:{port}/callback");
    let pkce = PkcePair::generate();
    let auth_url = build_auth_url(&client_id, &redirect_uri, &pkce)?;

    on_status(OAuthStatus {
        stage: "waiting_browser".into(),
        message: "Complete Google sign-in in your browser window. Vaulty is listening locally…".into(),
        auth_url: Some(auth_url.clone()),
        email: None,
    });

    if let Err(e) = open::that(&auth_url) {
        on_status(OAuthStatus {
            stage: "waiting_browser".into(),
            message: format!("Could not auto-open browser ({e}). Copy and open the sign-in link below."),
            auth_url: Some(auth_url.clone()),
            email: None,
        });
    }

    let deadline = Instant::now() + Duration::from_secs(180);
    let code = loop {
        if cancel_check() {
            return Err(VaultError::Auth("Sign-in cancelled.".into()));
        }
        if Instant::now() >= deadline {
            return Err(VaultError::Auth("Sign-in timed out after 3 minutes.".into()));
        }
        match listener.accept() {
            Ok((mut stream, _)) => {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(3)));
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap_or(0);
                let req = String::from_utf8_lossy(&buf[..n]);
                let first_line = req.lines().next().unwrap_or("");
                if first_line.contains("favicon.ico") {
                    let _ = stream.write_all(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n");
                    continue;
                }
                match parse_oauth_callback_query(first_line, &pkce.state) {
                    Ok(code) => {
                        let body = branded_callback_html(
                            true,
                            "You’re signed in",
                            "Return to the Vaulty Desktop window — your private Drive vault is unlocking now. You can close this tab.",
                        );
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes());
                        let _ = stream.flush();
                        break code;
                    }
                    Err(e) => {
                        let body = branded_callback_html(
                            false,
                            "Sign-in could not finish",
                            &e.to_string(),
                        );
                        let resp = format!(
                            "HTTP/1.1 400 Bad Request\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = stream.write_all(resp.as_bytes());
                        let _ = stream.flush();
                        return Err(e);
                    }
                }
            }
            Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                std::thread::sleep(Duration::from_millis(120));
            }
            Err(e) => return Err(VaultError::Io(e)),
        }
    };

    on_status(OAuthStatus {
        stage: "exchanging".into(),
        message: "Exchanging PKCE authorization code with Google…".into(),
        auth_url: None,
        email: None,
    });

    let http = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(12))
        .build()?;
    let mut form = vec![
        ("code", code.as_str()),
        ("client_id", client_id.trim()),
        ("code_verifier", pkce.verifier.as_str()),
        ("redirect_uri", redirect_uri.as_str()),
        ("grant_type", "authorization_code"),
    ];
    let trimmed_secret = client_secret.trim();
    if !trimmed_secret.is_empty() {
        form.push(("client_secret", trimmed_secret));
    }

    let token_res = http
        .post("https://oauth2.googleapis.com/token")
        .form(&form)
        .send()?;
    if !token_res.status().is_success() {
        let status = token_res.status();
        let body = token_res.text().unwrap_or_default();
        return Err(VaultError::Auth(format!(
            "Google token exchange failed (HTTP {status}). Ensure your OAuth Client is a 'Desktop app' client with Drive API enabled. Details: {body}"
        )));
    }
    let tr: TokenResponse = token_res.json()?;

    on_status(OAuthStatus {
        stage: "verifying".into(),
        message: "Verifying Drive appDataFolder account ownership…".into(),
        auth_url: None,
        email: None,
    });

    let about_res = http
        .get("https://www.googleapis.com/drive/v3/about?fields=user(permissionId,emailAddress,displayName,photoLink)")
        .bearer_auth(&tr.access_token)
        .send()?;
    if !about_res.status().is_success() {
        let body = about_res.text().unwrap_or_default();
        return Err(VaultError::Auth(format!(
            "Could not verify Google Drive account ({body}). Ensure Google Drive API is enabled."
        )));
    }
    let about: DriveAboutResponse = about_res.json()?;
    let user = about
        .user
        .ok_or_else(|| VaultError::Auth("Google Drive returned no user identity.".into()))?;
    let email = user
        .email_address
        .ok_or_else(|| VaultError::Auth("Google Drive returned no email address.".into()))?;
    let account_id = user.permission_id.unwrap_or_else(|| email.to_lowercase());
    let now = chrono::Utc::now().timestamp();

    let saved = SavedTokens {
        access_token: tr.access_token,
        refresh_token: tr.refresh_token,
        expires_at_epoch_secs: now + tr.expires_in.unwrap_or(3500) - 60,
        account_id,
        email: email.clone(),
        name: user.display_name,
        picture: user.photo_link,
        client_id: client_id.trim().to_string(),
        client_secret: trimmed_secret.to_string(),
    };

    on_status(OAuthStatus {
        stage: "done".into(),
        message: format!("Connected as {email}"),
        auth_url: None,
        email: Some(email),
    });

    Ok(saved)
}

pub fn refresh_access_token(saved: &SavedTokens) -> VaultResult<SavedTokens> {
    let Some(refresh) = saved.refresh_token.as_deref() else {
        return Err(VaultError::Offline);
    };
    let http = reqwest::blocking::Client::builder()
        .timeout(Duration::from_secs(6))
        .build()
        .map_err(|_| VaultError::Offline)?;
    let mut form = vec![
        ("refresh_token", refresh),
        ("client_id", saved.client_id.as_str()),
        ("grant_type", "refresh_token"),
    ];
    if !saved.client_secret.trim().is_empty() {
        form.push(("client_secret", saved.client_secret.trim()));
    }
    let resp = http
        .post("https://oauth2.googleapis.com/token")
        .form(&form)
        .send()
        .map_err(|_| VaultError::Offline)?;
    if !resp.status().is_success() {
        let body = resp.text().unwrap_or_default().to_lowercase();
        if body.contains("invalid_grant") || body.contains("revoked") {
            return Err(VaultError::Auth(
                "Drive access expired or was revoked. Sign in again.".into(),
            ));
        }
        return Err(VaultError::Offline);
    }
    let tr: TokenResponse = resp.json().map_err(|_| VaultError::Offline)?;
    let now = chrono::Utc::now().timestamp();
    let mut next = saved.clone();
    next.access_token = tr.access_token;
    if tr.refresh_token.is_some() {
        next.refresh_token = tr.refresh_token;
    }
    next.expires_at_epoch_secs = now + tr.expires_in.unwrap_or(3500) - 60;
    Ok(next)
}

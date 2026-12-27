//! Authentication helpers shared by all marketplace endpoints.
//!
//! Two ways to be an admin:
//!   1. Classic: `x-admin-key` header / `adminKey` body field matching
//!      `ADMIN_API_KEY`.
//!   2. GitHub session: signed `x-gh-token` header / `ghToken` body field
//!      whose `login` is listed in `ADMIN_GITHUB_LOGINS` (default `H4F8`),
//!      or a raw GitHub OAuth access token validated live against GitHub.

use std::time::{SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use hmac::{Hmac, Mac};
use reqwest::Client;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::Sha256;

type HmacSha256 = Hmac<Sha256>;

const MIN_ACCOUNT_AGE_MS: i64 = 90 * 24 * 60 * 60 * 1000;

#[derive(Clone, Debug, Serialize, Deserialize, Default)]
pub struct GhUser {
    pub login: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub avatar: String,
    #[serde(default)]
    pub created: String,
    #[serde(default)]
    pub admin: bool,
    #[serde(default)]
    pub exp: i64,
}

pub fn env_non_empty(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|v| !v.is_empty())
}

pub fn auth_secret() -> Option<String> {
    env_non_empty("AUTH_SECRET").or_else(|| env_non_empty("ADMIN_API_KEY"))
}

pub fn admin_logins() -> Vec<String> {
    env_non_empty("ADMIN_GITHUB_LOGINS")
        .unwrap_or_else(|| "H4F8".to_string())
        .split(',')
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .collect()
}

pub fn is_admin_login(login: &str) -> bool {
    admin_logins().iter().any(|a| a == &login.to_lowercase())
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn hmac_b64url(secret: &str, data: &str) -> String {
    let mut mac = HmacSha256::new_from_slice(secret.as_bytes()).expect("hmac accepts any key");
    mac.update(data.as_bytes());
    URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes())
}

pub fn constant_time_eq(a: &str, b: &str) -> bool {
    let a = a.as_bytes();
    let b = b.as_bytes();
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (x, y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Verifies a stateless session token `base64url(payload).hmac`.
pub fn verify_gh_token(token: &str, secret: &str) -> Option<GhUser> {
    let mut parts = token.split('.');
    let payload_b64 = parts.next()?;
    let sig = parts.next()?;
    if parts.next().is_some() {
        return None;
    }
    let payload_bytes = URL_SAFE_NO_PAD.decode(payload_b64).ok()?;
    let payload = String::from_utf8(payload_bytes).ok()?;
    let expected = hmac_b64url(secret, &payload);
    if !constant_time_eq(sig, &expected) {
        return None;
    }
    let user: GhUser = serde_json::from_str(&payload).ok()?;
    if user.exp == 0 || now_ms() > user.exp {
        return None;
    }
    Some(user)
}

fn looks_like_gh_token(token: &str) -> bool {
    token.starts_with("gho_")
        || token.starts_with("ghp_")
        || token.starts_with("ghu_")
        || token.starts_with("ghs_")
        || token.starts_with("github_pat_")
}

pub async fn gh_user_from_access_token(client: &Client, access_token: &str) -> Option<GhUser> {
    if !looks_like_gh_token(access_token) {
        return None;
    }
    let resp = client
        .get("https://api.github.com/user")
        .header("authorization", format!("Bearer {}", access_token))
        .header("user-agent", "xuncode-market")
        .header("accept", "application/vnd.github+json")
        .send()
        .await
        .ok()?;
    if !resp.status().is_success() {
        return None;
    }
    let u: Value = resp.json().await.ok()?;
    let login = u.get("login")?.as_str()?.to_string();
    if login.is_empty() {
        return None;
    }
    let name = u.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let avatar = u
        .get("avatar_url")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let created = u
        .get("created_at")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    Some(GhUser {
        admin: is_admin_login(&login),
        login,
        name,
        avatar,
        created,
        exp: 0,
    })
}

pub fn extract_token(headers: &axum::http::HeaderMap, body: Option<&Value>) -> Option<String> {
    if let Some(v) = headers.get("x-gh-token").and_then(|h| h.to_str().ok()) {
        if !v.is_empty() {
            return Some(v.to_string());
        }
    }
    body.and_then(|b| b.get("ghToken"))
        .and_then(|v| v.as_str())
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
}

pub async fn check_admin(
    client: &Client,
    headers: &axum::http::HeaderMap,
    body: Option<&Value>,
) -> Result<(), String> {
    let key_header = headers
        .get("x-admin-key")
        .and_then(|h| h.to_str().ok())
        .unwrap_or("");
    let key_body = body
        .and_then(|b| b.get("adminKey"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    if let Some(expected) = env_non_empty("ADMIN_API_KEY") {
        if (!key_header.is_empty() && constant_time_eq(key_header, &expected))
            || (!key_body.is_empty() && constant_time_eq(key_body, &expected))
        {
            return Ok(());
        }
    }

    let secret = auth_secret().ok_or_else(|| "admin auth not configured".to_string())?;
    let token = extract_token(headers, body).ok_or_else(|| "GitHub session required".to_string())?;
    let user = match verify_gh_token(&token, &secret) {
        Some(u) => Some(u),
        None => gh_user_from_access_token(client, &token).await,
    };
    let user = user.ok_or_else(|| "GitHub session required".to_string())?;
    if !is_admin_login(&user.login) {
        return Err(format!("{} is not an admin", user.login));
    }
    Ok(())
}

pub async fn require_gh_user(
    client: &Client,
    headers: &axum::http::HeaderMap,
    body: Option<&Value>,
) -> Option<GhUser> {
    let secret = auth_secret()?;
    let token = extract_token(headers, body)?;
    if let Some(u) = verify_gh_token(&token, &secret) {
        return Some(u);
    }
    gh_user_from_access_token(client, &token).await
}

pub fn account_too_young(user: &GhUser) -> bool {
    if user.created.is_empty() {
        return true;
    }
    match chrono::DateTime::parse_from_rfc3339(&user.created) {
        Ok(created) => {
            let created_ms = created.timestamp_millis();
            now_ms() - created_ms < MIN_ACCOUNT_AGE_MS
        }
        Err(_) => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hmac_token_roundtrip() {
        let secret = "test-secret";
        let payload = serde_json::json!({
            "login": "alice",
            "name": "Alice",
            "avatar": "",
            "created": "2020-01-01T00:00:00Z",
            "admin": false,
            "exp": now_ms() + 60_000
        })
        .to_string();
        let token = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(payload.as_bytes()),
            hmac_b64url(secret, &payload)
        );
        let user = verify_gh_token(&token, secret).expect("valid token");
        assert_eq!(user.login, "alice");
        assert!(verify_gh_token(&token, "wrong-secret").is_none());
    }

    #[test]
    fn rejects_expired_and_malformed_tokens() {
        let secret = "s";
        let payload = serde_json::json!({"login":"a","exp": 1}).to_string();
        let token = format!(
            "{}.{}",
            URL_SAFE_NO_PAD.encode(payload.as_bytes()),
            hmac_b64url(secret, &payload)
        );
        assert!(verify_gh_token(&token, secret).is_none());
        assert!(verify_gh_token("nonsense", secret).is_none());
        assert!(verify_gh_token("a.b.c", secret).is_none());
    }

    #[test]
    fn constant_time_eq_works() {
        assert!(constant_time_eq("abc", "abc"));
        assert!(!constant_time_eq("abc", "abd"));
        assert!(!constant_time_eq("abc", "abcd"));
    }

    #[test]
    fn account_age_validation() {
        let old = GhUser {
            login: "old".into(),
            created: "2020-01-01T00:00:00Z".into(),
            ..Default::default()
        };
        let fresh = GhUser {
            login: "new".into(),
            created: "2026-12-01T00:00:00Z".into(),
            ..Default::default()
        };
        assert!(!account_too_young(&old));
        assert!(account_too_young(&fresh));
        assert!(account_too_young(&GhUser::default()));
    }

    #[test]
    fn raw_github_token_prefixes() {
        assert!(looks_like_gh_token("gho_abc"));
        assert!(looks_like_gh_token("github_pat_abc"));
        assert!(!looks_like_gh_token("abc"));
    }
}

//! Persistent storage for the marketplace backend.
//!
//! Two interchangeable backends:
//!   - Upstash Redis REST (production): configured by `UPSTASH_REDIS_REST_URL`
//!     and `UPSTASH_REDIS_REST_TOKEN`. Collections are stored under keys with
//!     the `UPSTASH_KEY_PREFIX` prefix (`xuncode-market` by default). Large
//!     values are gzip-compressed and stored as `gz:<base64>` (brotli values
//!     written by the old Node backend as `br:<base64>` are transparently
//!     decoded on read).
//!   - Local JSON files under `MARKET_DATA_DIR` (default `data/`): used for
//!     local development and self-hosting without Redis.

use std::io::{Read, Write};
use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use flate2::read::GzDecoder;
use flate2::write::GzEncoder;
use flate2::Compression;
use reqwest::Client;
use serde_json::Value;
use tokio::fs;

#[derive(Clone)]
pub struct Store {
    data_dir: PathBuf,
    upstash_url: Option<String>,
    upstash_token: Option<String>,
    key_prefix: String,
    client: Client,
}

fn env_non_empty(key: &str) -> Option<String> {
    std::env::var(key).ok().filter(|v| !v.is_empty())
}

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

impl Store {
    pub fn from_env() -> Self {
        let data_dir = PathBuf::from(
            env_non_empty("MARKET_DATA_DIR").unwrap_or_else(|| "data".to_string()),
        );
        let upstash_url = env_non_empty("UPSTASH_REDIS_REST_URL")
            .map(|u| u.trim_end_matches('/').to_string());
        let upstash_token = env_non_empty("UPSTASH_REDIS_REST_TOKEN");
        let key_prefix = env_non_empty("UPSTASH_KEY_PREFIX")
            .unwrap_or_else(|| "xuncode-market".to_string());
        let client = Client::builder()
            .timeout(Duration::from_secs(20))
            .build()
            .unwrap_or_else(|_| Client::new());
        Self {
            data_dir,
            upstash_url,
            upstash_token,
            key_prefix,
            client,
        }
    }

    pub fn http_client(&self) -> Client {
        self.client.clone()
    }

    pub fn redis_mode(&self) -> bool {
        self.upstash_url.is_some() && self.upstash_token.is_some()
    }

    fn data_path(&self, rel: &str) -> PathBuf {
        let mut path = self.data_dir.clone();
        for part in rel.split('/') {
            if !part.is_empty() && part != "." && part != ".." {
                path.push(part);
            }
        }
        path
    }

    fn rest_config(&self) -> Option<(&str, &str)> {
        match (&self.upstash_url, &self.upstash_token) {
            (Some(url), Some(token)) => Some((url.as_str(), token.as_str())),
            _ => None,
        }
    }

    async fn rest(&self, command: &[&str]) -> Result<Value, String> {
        let (base, token) = self.rest_config().ok_or_else(|| "upstash not configured".to_string())?;
        let path = command
            .iter()
            .map(|part| percent_encode(part))
            .collect::<Vec<_>>()
            .join("/");
        let url = format!("{}/{}", base.trim_end_matches('/'), path);
        let resp = self
            .client
            .get(&url)
            .bearer_auth(token)
            .send()
            .await
            .map_err(|e| e.to_string())?;
        if !resp.status().is_success() {
            return Err(format!("upstash {}", resp.status()));
        }
        let body: Value = resp.json().await.map_err(|e| e.to_string())?;
        Ok(body.get("result").cloned().unwrap_or(Value::Null))
    }

    async fn read_local(&self, rel: &str) -> Option<Value> {
        let path = self.data_path(rel);
        let bytes = fs::read(path).await.ok()?;
        serde_json::from_slice(&bytes).ok()
    }

    async fn read_seed(&self, rel: &str) -> Option<Value> {
        if let Some(v) = self.read_local(rel).await {
            return Some(v);
        }
        embedded_seed(rel)
    }

    pub async fn read_json(&self, rel: &str, fallback: Value) -> Result<Value, String> {
        let Some(_) = self.rest_config() else {
            if let Some(local) = self.read_local(rel).await {
                return Ok(local);
            }
            return Ok(embedded_seed(rel).unwrap_or(fallback));
        };

        let key = format!("{}:{}", self.key_prefix, rel);
        let raw = self.rest(&["get", &key]).await.unwrap_or(Value::Null);
        if let Some(raw_str) = raw.as_str() {
            if let Ok(decoded) = decode_value(raw_str) {
                if let Ok(parsed) = serde_json::from_str::<Value>(&decoded) {
                    return Ok(parsed);
                }
            }
        }

        // Cache miss: seed the key from the bundled copy (arrays only,
        // matching the legacy behaviour for files such as plugins.json).
        if let Some(seeded) = self.read_seed(rel).await {
            if !seeded.is_array() {
                return Ok(seeded);
            }
            if let Ok(json) = serde_json::to_string(&seeded) {
                let encoded = encode_value(&json);
                let _ = self.rest(&["set", &key, &encoded]).await;
            }
            return Ok(seeded);
        }

        Ok(fallback)
    }

    pub async fn write_json(&self, rel: &str, data: &Value) -> Result<(), String> {
        let json = serde_json::to_string(data).map_err(|e| e.to_string())?;

        // Always mirror to local disk (useful for local mode and backups).
        let path = self.data_path(rel);
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent).await;
        }
        let pretty = serde_json::to_string_pretty(data).unwrap_or_else(|_| json.clone());
        let _ = fs::write(&path, pretty).await;

        let Some(_) = self.rest_config() else {
            return Ok(());
        };

        let key = format!("{}:{}", self.key_prefix, rel);
        let encoded = encode_value(&json);
        self.rest(&["set", &key, &encoded]).await.map(|_| ())
    }

    /// Rate limiting via `SET key now NX EX ttl`. Returns 0 when the caller
    /// claimed the slot, otherwise approximate milliseconds left (or 0 when
    /// Redis is unavailable / errors out — never block users on a hiccup).
    pub async fn claim_rate_limit(&self, key_rel: &str, ttl_ms: i64) -> i64 {
        if self.rest_config().is_none() {
            return 0;
        }
        let key = format!("{}:{}", self.key_prefix, key_rel);
        let now = now_ms().to_string();
        let secs = ((ttl_ms.max(1) + 999) / 1000).to_string();

        let set_cmd = ["set", key.as_str(), now.as_str(), "NX", "EX", secs.as_str()];
        match self.rest(&set_cmd).await {
            Ok(v) if is_claimed(&v) => return 0,
            Ok(_) => {}
            Err(_) => return 0,
        }

        let mut ttl = self
            .rest(&["ttl", key.as_str()])
            .await
            .ok()
            .and_then(|v| json_to_i64(&v))
            .unwrap_or(0);
        if ttl <= 0 {
            match self.rest(&set_cmd).await {
                Ok(v) if is_claimed(&v) => return 0,
                _ => {}
            }
            ttl = self
                .rest(&["ttl", key.as_str()])
                .await
                .ok()
                .and_then(|v| json_to_i64(&v))
                .unwrap_or(0);
        }
        ttl.max(1) * 1000
    }
}

fn is_claimed(v: &Value) -> bool {
    match v {
        Value::String(s) => s == "OK" || s == "1",
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_i64() == Some(1),
        _ => false,
    }
}

fn json_to_i64(v: &Value) -> Option<i64> {
    match v {
        Value::Number(n) => n.as_i64(),
        Value::String(s) => s.parse::<i64>().ok(),
        _ => None,
    }
}

fn encode_value(json: &str) -> String {
    let gz = gzip_compress(json.as_bytes());
    let compressed = format!("gz:{}", B64.encode(gz));
    if compressed.len() < json.len() {
        compressed
    } else {
        json.to_string()
    }
}

fn decode_value(raw: &str) -> Result<String, String> {
    if let Some(rest) = raw.strip_prefix("br:") {
        let bytes = B64.decode(rest).map_err(|e| e.to_string())?;
        let mut out = Vec::new();
        let mut decoder = brotli::Decompressor::new(&bytes[..], 4096);
        decoder.read_to_end(&mut out).map_err(|e| e.to_string())?;
        return String::from_utf8(out).map_err(|e| e.to_string());
    }
    if let Some(rest) = raw.strip_prefix("gz:") {
        let bytes = B64.decode(rest).map_err(|e| e.to_string())?;
        let mut decoder = GzDecoder::new(&bytes[..]);
        let mut out = String::new();
        decoder.read_to_string(&mut out).map_err(|e| e.to_string())?;
        return Ok(out);
    }
    Ok(raw.to_string())
}

fn gzip_compress(data: &[u8]) -> Vec<u8> {
    let mut encoder = GzEncoder::new(Vec::new(), Compression::best());
    if encoder.write_all(data).is_err() {
        return Vec::new();
    }
    encoder.finish().unwrap_or_default()
}

/// Compiled-in fallback data so the Vercel Function works from a read-only
/// filesystem without relying on `cwd` or bundled extra files.
fn embedded_seed(rel: &str) -> Option<Value> {
    let raw = match rel {
        "plugins.json" => Some(include_str!("../data/plugins.json")),
        "pending.json" => Some(include_str!("../data/pending.json")),
        "ideas.json" => Some("[]"),
        "reports.json" => Some("[]"),
        _ => None,
    };
    raw.and_then(|s| serde_json::from_str(s).ok())
}

pub fn percent_encode(input: &str) -> String {
    let mut out = String::with_capacity(input.len());
    for byte in input.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.' | b'~') {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{:02X}", byte));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn percent_encoding_handles_special_bytes() {
        assert_eq!(percent_encode("abc-_.~"), "abc-_.~");
        assert_eq!(percent_encode("a b/c+d"), "a%20b%2Fc%2Bd");
        assert_eq!(percent_encode("привет"), "%D0%BF%D1%80%D0%B8%D0%B2%D0%B5%D1%82");
    }

    #[test]
    fn encode_decode_roundtrip_plain_and_gzip() {
        let small = "[]";
        assert_eq!(decode_value(&encode_value(small)).unwrap(), small);

        let large = serde_json::json!([
            {"id": "i_1", "text": "a long repeated text ".repeat(40)}
        ])
        .to_string();
        let encoded = encode_value(&large);
        assert!(encoded.starts_with("gz:"), "large payload should be compressed");
        assert_eq!(decode_value(&encoded).unwrap(), large);
    }

    #[test]
    fn decode_legacy_plain_value() {
        assert_eq!(decode_value("[1,2,3]").unwrap(), "[1,2,3]");
    }

    #[test]
    fn key_value_json_helpers() {
        assert!(is_claimed(&serde_json::json!("OK")));
        assert!(is_claimed(&serde_json::json!(true)));
        assert!(is_claimed(&serde_json::json!(1)));
        assert!(!is_claimed(&serde_json::json!(0)));
        assert_eq!(json_to_i64(&serde_json::json!("42")), Some(42));
        assert_eq!(json_to_i64(&serde_json::json!(7)), Some(7));
        assert_eq!(json_to_i64(&serde_json::json!(null)), None);
    }
}

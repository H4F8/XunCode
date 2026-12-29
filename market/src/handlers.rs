//! HTTP handlers for every marketplace endpoint.
//!
//! Public API (same paths as the legacy Vercel gateway):
//!   GET  /api/plugins/list?q=...
//!   GET  /api/plugins/info?id=...
//!   GET  /api/plugins/review?id=...  (alias: /api/plugins/reviews)
//!   POST /api/plugins/review
//!   POST /api/plugins/download
//!   POST /api/admin/submit
//!   GET  /api/admin/pending
//!   POST /api/admin/approve
//!   POST /api/admin/reject
//!   GET  /api/admin/ping
//!   GET  /api/ideas/list
//!   POST /api/ideas/submit
//!   POST /api/ideas/delete
//!   POST /api/reports/submit
//!   GET  /api/reports/list
//!   POST /api/reports/delete
//!   GET  /api/auth/start
//!   GET  /api/auth/callback
//!   POST /api/auth/me

use std::collections::BTreeSet;
use std::time::Duration;

use axum::body::Bytes;
use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Redirect, Response};
use axum::Json;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use rand::RngCore;
use serde_json::{json, Value};

use crate::auth::{
    account_too_young, auth_secret, check_admin, env_non_empty, hmac_b64url, is_admin_login,
    now_ms, require_gh_user,
};
use crate::store::Store;

pub type AppState = Store;

fn json_response(status: StatusCode, body: Value) -> Response {
    (status, Json(body)).into_response()
}

fn err(status: StatusCode, message: &str) -> Response {
    json_response(status, json!({"error": message}))
}

fn parse_body(bytes: &Bytes) -> Value {
    if bytes.is_empty() {
        return json!({});
    }
    serde_json::from_slice(bytes).unwrap_or_else(|_| json!({}))
}

fn query_param(query: &std::collections::HashMap<String, String>, key: &str) -> String {
    query.get(key).cloned().unwrap_or_default()
}

fn random_id(prefix: &str) -> String {
    let mut bytes = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut bytes);
    let hex: String = bytes.iter().map(|b| format!("{:02x}", b)).collect();
    format!("{}_{}", prefix, hex)
}

fn iso_now() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

fn env_minutes(key: &str, default_min: i64) -> i64 {
    env_non_empty(key)
        .and_then(|v| v.parse::<i64>().ok())
        .filter(|v| *v > 0)
        .unwrap_or(default_min)
}

// ── Plugins ────────────────────────────────────────────────────────────────

pub async fn plugins_list(
    State(store): State<AppState>,
    Query(q): Query<std::collections::HashMap<String, String>>,
) -> Response {
    let mut list = match store.read_json("plugins.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let mut items = match list.as_array_mut() {
        Some(a) => std::mem::take(a),
        None => return err(StatusCode::INTERNAL_SERVER_ERROR, "corrupt data"),
    };

    let search = query_param(&q, "q").to_lowercase();
    let search = search.trim().to_string();
    if !search.is_empty() {
        items.retain(|p| {
            let contains = |key: &str| {
                p.get(key)
                    .and_then(|v| v.as_str())
                    .map(|s| s.to_lowercase().contains(&search))
                    .unwrap_or(false)
            };
            let tag_match = p
                .get("tags")
                .and_then(|v| v.as_array())
                .map(|tags| {
                    tags.iter().any(|t| {
                        t.as_str()
                            .map(|s| s.to_lowercase().contains(&search))
                            .unwrap_or(false)
                    })
                })
                .unwrap_or(false);
            contains("name") || contains("author") || contains("description") || contains("id") || tag_match
        });
    }

    items.sort_by(|a, b| {
        let rating_b = b.get("rating").and_then(|v| v.as_f64()).unwrap_or(0.0);
        let rating_a = a.get("rating").and_then(|v| v.as_f64()).unwrap_or(0.0);
        rating_b
            .partial_cmp(&rating_a)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| {
                let dl_b = b.get("downloads").and_then(|v| v.as_i64()).unwrap_or(0);
                let dl_a = a.get("downloads").and_then(|v| v.as_i64()).unwrap_or(0);
                dl_b.cmp(&dl_a)
            })
    });

    let mut resp = json_response(StatusCode::OK, Value::Array(items));
    if let Ok(hv) = HeaderValue::from_str("s-maxage=60, stale-while-revalidate=300") {
        resp.headers_mut().insert(header::CACHE_CONTROL, hv);
    }
    resp
}

pub async fn plugins_info(
    State(store): State<AppState>,
    Query(q): Query<std::collections::HashMap<String, String>>,
) -> Response {
    let id = query_param(&q, "id");
    if id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "missing id");
    }
    let list = match store.read_json("plugins.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let found = list
        .as_array()
        .and_then(|a| a.iter().find(|p| p.get("id").and_then(|v| v.as_str()) == Some(id.as_str())));
    match found {
        Some(p) => json_response(StatusCode::OK, p.clone()),
        None => err(StatusCode::NOT_FOUND, "not found"),
    }
}

pub async fn plugins_review_get(
    State(store): State<AppState>,
    Query(q): Query<std::collections::HashMap<String, String>>,
) -> Response {
    let id = query_param(&q, "id");
    if id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "missing id");
    }
    let rel = format!("reviews/{}.json", id);
    match store.read_json(&rel, json!([])).await {
        Ok(list) => json_response(StatusCode::OK, list),
        Err(e) => err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    }
}

pub async fn plugins_review_post(
    State(store): State<AppState>,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let plugin_id = body
        .get("pluginId")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if plugin_id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "pluginId required");
    }
    let rating = match body.get("rating").and_then(|v| v.as_i64()) {
        Some(r) if (1..=5).contains(&r) => r,
        _ => return err(StatusCode::BAD_REQUEST, "rating must be integer 1-5"),
    };
    let user_token = body
        .get("userToken")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if user_token.is_empty() {
        return err(StatusCode::BAD_REQUEST, "userToken required");
    }
    let text: String = body
        .get("review")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .chars()
        .take(2000)
        .collect();

    let rel = format!("reviews/{}.json", plugin_id);
    let mut list = match store.read_json(&rel, json!([])).await {
        Ok(v) => v.as_array().cloned().unwrap_or_default(),
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };

    let entry = json!({
        "id": random_id("r"),
        "author": "Anonymous",
        "rating": rating,
        "text": text,
        "review": text,
        "userToken": user_token,
        "date": iso_now(),
    });
    if let Some(pos) = list.iter().position(|it| {
        it.get("userToken").and_then(|v| v.as_str()) == Some(user_token.as_str())
    }) {
        list[pos] = entry;
    } else {
        list.push(entry);
    }
    if let Err(e) = store.write_json(&rel, &Value::Array(list.clone())).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }

    // Recompute rating in plugins.json (best-effort, like the legacy backend).
    if let Ok(mut plugins_val) = store.read_json("plugins.json", json!([])).await {
        if let Some(plugins) = plugins_val.as_array_mut() {
            if let Some(p) = plugins
                .iter_mut()
                .find(|p| p.get("id").and_then(|v| v.as_str()) == Some(plugin_id.as_str()))
            {
                let sum: f64 = list
                    .iter()
                    .map(|it| it.get("rating").and_then(|v| v.as_f64()).unwrap_or(0.0))
                    .sum();
                let count = list.len() as f64;
                let avg = if count > 0.0 {
                    ((sum / count) * 100.0).round() / 100.0
                } else {
                    0.0
                };
                if let Some(obj) = p.as_object_mut() {
                    obj.insert("rating".into(), json!(avg));
                    obj.insert("reviewsCount".into(), json!(list.len()));
                }
                let _ = store.write_json("plugins.json", &plugins_val).await;
            }
        }
    }

    json_response(StatusCode::OK, json!({"ok": true}))
}

pub async fn plugins_download(
    State(store): State<AppState>,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let plugin_id = body
        .get("pluginId")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let user_token = body
        .get("userToken")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if plugin_id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "pluginId required");
    }
    if user_token.is_empty() {
        return err(StatusCode::BAD_REQUEST, "userToken required");
    }

    let dl_rel = format!("downloads/{}.json", plugin_id);
    let tokens_val = store.read_json(&dl_rel, json!([])).await.unwrap_or(json!([]));
    let mut tokens: BTreeSet<String> = tokens_val
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|v| v.as_str().map(|s| s.to_string()))
                .collect()
        })
        .unwrap_or_default();
    let fresh = tokens.insert(user_token);
    if fresh {
        let arr: Vec<Value> = tokens.iter().map(|t| json!(t)).collect();
        if let Err(e) = store.write_json(&dl_rel, &Value::Array(arr)).await {
            return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
        }
    }

    let mut total = 0i64;
    if let Ok(mut plugins) = store.read_json("plugins.json", json!([])).await {
        if let Some(arr) = plugins.as_array_mut() {
            if let Some(p) = arr
                .iter_mut()
                .find(|p| p.get("id").and_then(|v| v.as_str()) == Some(plugin_id.as_str()))
            {
                let current = p.get("downloads").and_then(|v| v.as_i64()).unwrap_or(0);
                if fresh {
                    let next = current + 1;
                    if let Some(obj) = p.as_object_mut() {
                        obj.insert("downloads".into(), json!(next));
                    }
                    total = next;
                    let _ = store.write_json("plugins.json", &plugins).await;
                } else {
                    total = current;
                }
            }
        }
    }

    json_response(
        StatusCode::OK,
        json!({"ok": true, "counted": fresh, "total": total}),
    )
}

// ── Admin ──────────────────────────────────────────────────────────────────

pub async fn admin_ping(State(store): State<AppState>) -> Response {
    let count = |rel: &'static str| {
        let store = store.clone();
        async move {
            store
                .read_json(rel, json!([]))
                .await
                .ok()
                .and_then(|v| v.as_array().map(|a| a.len()))
                .unwrap_or(0)
        }
    };
    let plugins = count("plugins.json").await;
    let pending = count("pending.json").await;
    let ideas = count("ideas.json").await;
    let reports = count("reports.json").await;
    json_response(
        StatusCode::OK,
        json!({
            "ok": true,
            "adminKeyConfigured": env_non_empty("ADMIN_API_KEY").is_some(),
            "githubOAuthConfigured": env_non_empty("GITHUB_CLIENT_ID").is_some(),
            "redis": store.redis_mode(),
            "plugins": plugins,
            "pending": pending,
            "ideas": ideas,
            "reports": reports,
            "time": iso_now(),
        }),
    )
}

pub async fn admin_pending(
    State(store): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<std::collections::HashMap<String, String>>,
) -> Response {
    let mut body = Value::Null;
    if !query_param(&q, "adminKey").is_empty() {
        body = json!({"adminKey": query_param(&q, "adminKey")});
    }
    if let Err(e) = check_admin(&store.http_client(), &headers, Some(&body)).await {
        return err(StatusCode::UNAUTHORIZED, &e);
    }
    match store.read_json("pending.json", json!([])).await {
        Ok(v) => json_response(StatusCode::OK, if v.is_array() { v } else { json!([]) }),
        Err(e) => err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    }
}

pub async fn admin_approve(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    if let Err(e) = check_admin(&store.http_client(), &headers, Some(&body)).await {
        return err(StatusCode::UNAUTHORIZED, &e);
    }
    let id = body.get("id").and_then(|v| v.as_str()).unwrap_or("");
    if id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "id required");
    }

    let pending_val = match store.read_json("pending.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("failed to read data: {}", e)),
    };
    let plugins_val = match store.read_json("plugins.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("failed to read data: {}", e)),
    };

    let mut pending = pending_val.as_array().cloned().unwrap_or_default();
    let Some(pos) = pending
        .iter()
        .position(|p| p.get("id").and_then(|v| v.as_str()) == Some(id))
    else {
        return err(StatusCode::NOT_FOUND, "submission not found");
    };
    let mut entry = pending.remove(pos);
    let mut plugins: Vec<Value> = plugins_val
        .as_array()
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .filter(|p| p.get("id").and_then(|v| v.as_str()) != Some(id))
        .collect();

    if let Some(obj) = entry.as_object_mut() {
        let version = obj
            .get("version")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .unwrap_or("1.0.0")
            .to_string();
        obj.insert("version".into(), json!(version));
        obj.insert("rating".into(), json!(0));
        obj.insert("reviewsCount".into(), json!(0));
        obj.insert("downloads".into(), json!(0));
        if !obj.get("icon").map(|v| v.is_string()).unwrap_or(false) {
            obj.insert("icon".into(), json!(""));
        }
        if !obj.get("tags").map(|v| v.is_array()).unwrap_or(false) {
            obj.insert("tags".into(), json!([]));
        }
        obj.insert("approvedAt".into(), json!(iso_now()));
    }
    plugins.push(entry);

    if let Err(e) = store.write_json("pending.json", &Value::Array(pending)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    if let Err(e) = store.write_json("plugins.json", &Value::Array(plugins)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"ok": true}))
}

pub async fn admin_reject(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    if let Err(e) = check_admin(&store.http_client(), &headers, Some(&body)).await {
        return err(StatusCode::UNAUTHORIZED, &e);
    }
    let id = body.get("id").and_then(|v| v.as_str()).unwrap_or("");
    if id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "id required");
    }
    let pending_val = match store.read_json("pending.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let mut pending = pending_val.as_array().cloned().unwrap_or_default();
    let Some(pos) = pending
        .iter()
        .position(|p| p.get("id").and_then(|v| v.as_str()) == Some(id))
    else {
        return err(StatusCode::NOT_FOUND, "submission not found");
    };
    pending.remove(pos);
    if let Err(e) = store.write_json("pending.json", &Value::Array(pending)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"ok": true}))
}

/// POST /api/admin/submit — submit a GitHub repo for moderation.
/// Auth: GitHub user, account older than 90 days (public abuse guard).
pub async fn admin_submit(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let Some(user) = require_gh_user(&store.http_client(), &headers, Some(&body)).await else {
        return err(StatusCode::UNAUTHORIZED, "auth_required");
    };
    if account_too_young(&user) {
        return json_response(
            StatusCode::FORBIDDEN,
            json!({"error": "account_age", "minDays": 90}),
        );
    }

    let github_url = body
        .get("githubUrl")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .trim_end_matches(".git")
        .trim_end_matches('/')
        .to_string();
    let name = body.get("name").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
    if github_url.is_empty() {
        return err(StatusCode::BAD_REQUEST, "githubUrl required");
    }
    if name.is_empty() {
        return err(StatusCode::BAD_REQUEST, "name required");
    }
    let rest = match github_url.strip_prefix("https://github.com/") {
        Some(r) => r,
        None => return err(StatusCode::BAD_REQUEST, "githubUrl must be https://github.com/owner/repo"),
    };
    let parts: Vec<&str> = rest.split('/').collect();
    if parts.len() != 2 || parts[0].is_empty() || parts[1].is_empty() {
        return err(StatusCode::BAD_REQUEST, "githubUrl must be https://github.com/owner/repo");
    }
    let owner = parts[0].to_string();
    let repo = parts[1].to_string();

    let plugin_id = format!("{}.{}", owner, repo)
        .to_lowercase()
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-') { c } else { '-' })
        .collect::<String>();

    // Validate repo has plugin.json + main.js on main or master.
    // Try raw.githubusercontent.com first, then jsDelivr (helps when raw is
    // rate-limited/blocked for datacenter IPs like Vercel).
    let client = store.http_client();
    let mut manifest: Option<Value> = None;
    let mut manifest_ok = false;
    let mut main_ok = false;
    let mut last_status: Option<u16> = None;
    for branch in ["main", "master"] {
        let candidates = [
            format!("https://raw.githubusercontent.com/{}/{}/{}/plugin.json", owner, repo, branch),
            format!("https://github.com/{}/{}/raw/{}/plugin.json", owner, repo, branch),
            format!("https://cdn.jsdelivr.net/gh/{}/{}@{}/plugin.json", owner, repo, branch),
            format!("https://api.github.com/repos/{}/{}/contents/plugin.json?ref={}", owner, repo, branch),
        ];
        let mut branch_not_found = false;
        for (idx, url) in candidates.iter().enumerate() {
            let resp = client.get(url)
                .header("user-agent", "xuncode-market")
                .header("accept", "application/vnd.github+json")
                .send()
                .await;
            match resp {
                Ok(r) if r.status() == reqwest::StatusCode::NOT_FOUND => {
                    // 404 от raw.githubusercontent.com / GitHub API авторитетен (файл/ветка нет).
                    // 404 от jsDelivr может означать "ещё не проиндексирован" — не считаем финальным.
                    if idx == 0 || url.contains("api.github.com/repos/") {
                        branch_not_found = true;
                        break;
                    }
                    last_status = Some(r.status().as_u16());
                }
                Ok(r) if r.status().is_success() => {
                    last_status = Some(r.status().as_u16());
                    let body_text = r.text().await.unwrap_or_default();
                    let parsed: Option<Value> = if url.contains("api.github.com/repos/") {
                        // GitHub contents API: { content: base64, encoding: "base64", ... }
                        serde_json::from_str::<Value>(&body_text).ok().and_then(|j| {
                            let content = j.get("content").and_then(|v| v.as_str()).unwrap_or("");
                            let b64: String = content.chars().filter(|c| !c.is_whitespace()).collect();
                            use base64::Engine as _;
                            let bytes = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
                            let text = String::from_utf8(bytes).ok()?;
                            let text = text.trim_start_matches('\u{feff}');
                            serde_json::from_str::<Value>(text).ok()
                        })
                    } else {
                        let text = body_text.trim_start_matches('\u{feff}');
                        serde_json::from_str::<Value>(text).ok()
                    };
                    if let Some(j) = parsed {
                        if j.is_object() {
                            manifest_ok = true;
                            manifest = Some(j);
                            let main_candidates = [
                                format!("https://raw.githubusercontent.com/{}/{}/{}/main.js", owner, repo, branch),
                                format!("https://github.com/{}/{}/raw/{}/main.js", owner, repo, branch),
                                format!("https://cdn.jsdelivr.net/gh/{}/{}@{}/main.js", owner, repo, branch),
                                format!("https://api.github.com/repos/{}/{}/contents/main.js?ref={}", owner, repo, branch),
                            ];
                            for murl in &main_candidates {
                                let mr = client.get(murl)
                                    .header("user-agent", "xuncode-market")
                                    .header("accept", "application/vnd.github+json")
                                    .header("range", "bytes=0-0")
                                    .send()
                                    .await;
                                if let Ok(mr) = mr {
                                    if mr.status().is_success() || mr.status() == reqwest::StatusCode::PARTIAL_CONTENT {
                                        main_ok = true;
                                        break;
                                    }
                                }
                            }
                            break;
                        }
                    }
                }
                Ok(r) => {
                    last_status = Some(r.status().as_u16());
                }
                Err(_) => {}
            }
        }
        if manifest_ok || branch_not_found { break; }
    }
    if !manifest_ok {
        let detail = match last_status {
            Some(code) => format!("plugin.json not reachable on main or master branch (upstream HTTP {})", code),
            None => "plugin.json not reachable on main or master branch".to_string(),
        };
        return err(StatusCode::BAD_REQUEST, &detail);
    }
    if !main_ok {
        return err(StatusCode::BAD_REQUEST, "main.js not reachable on main or master branch");
    }
    let manifest = manifest.unwrap_or_else(|| json!({}));

    let pending_val = store.read_json("pending.json", json!([])).await.unwrap_or(json!([]));
    let mut list: Vec<Value> = pending_val
        .as_array()
        .cloned()
        .unwrap_or_default()
        .into_iter()
        .filter(|it| it.get("id").and_then(|v| v.as_str()) != Some(plugin_id.as_str()))
        .collect();
    let version = manifest
        .get("version")
        .and_then(|v| v.as_str())
        .unwrap_or("1.0.0");
    let description = manifest
        .get("description")
        .or_else(|| manifest.get("desc"))
        .and_then(|v| v.as_str())
        .unwrap_or("");
    list.push(json!({
        "id": plugin_id,
        "name": name,
        "version": version,
        "description": description,
        "author": format!("@{}", user.login),
        "githubUrl": github_url,
        "tags": manifest.get("tags").filter(|v| v.is_array()).cloned().unwrap_or(json!([])),
        "permissions": manifest.get("permissions").filter(|v| v.is_array()).cloned().unwrap_or(json!([])),
        "submittedAt": iso_now(),
    }));

    if let Err(e) = store.write_json("pending.json", &Value::Array(list)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"success": true}))
}

// ── Ideas ──────────────────────────────────────────────────────────────────

fn is_cron_authorized(headers: &HeaderMap) -> bool {
    let auth = headers
        .get(header::AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    if auth.is_empty() { return false; }
    for key in ["CRON_SECRET", "ADMIN_API_KEY"] {
        if let Some(secret) = env_non_empty(key) {
            if auth == format!("Bearer {}", secret) { return true; }
        }
    }
    false
}

async fn fetch_repo_manifest(client: &reqwest::Client, github_url: &str) -> Option<Value> {
    let rest = github_url
        .trim()
        .trim_end_matches(".git")
        .trim_end_matches('/')
        .strip_prefix("https://github.com/")?;
    let parts: Vec<&str> = rest.split('/').collect();
    if parts.len() != 2 || parts[0].is_empty() || parts[1].is_empty() { return None; }
    let owner = parts[0];
    let repo = parts[1];
    for branch in ["main", "master"] {
        let candidates = [
            format!("https://raw.githubusercontent.com/{}/{}/{}/plugin.json", owner, repo, branch),
            format!("https://github.com/{}/{}/raw/{}/plugin.json", owner, repo, branch),
            format!("https://cdn.jsdelivr.net/gh/{}/{}@{}/plugin.json", owner, repo, branch),
            format!("https://api.github.com/repos/{}/{}/contents/plugin.json?ref={}", owner, repo, branch),
        ];
        for url in candidates.iter() {
            let resp = client.get(url)
                .header("user-agent", "xuncode-market")
                .header("accept", "application/vnd.github+json")
                .send()
                .await;
            let Ok(r) = resp else { continue; };
            if !r.status().is_success() { continue; }
            let body_text = r.text().await.unwrap_or_default();
            let parsed: Option<Value> = if url.contains("api.github.com/repos/") {
                serde_json::from_str::<Value>(&body_text).ok().and_then(|j| {
                    let content = j.get("content").and_then(|v| v.as_str()).unwrap_or("");
                    let b64: String = content.chars().filter(|c| !c.is_whitespace()).collect();
                    use base64::Engine as _;
                    let bytes = base64::engine::general_purpose::STANDARD.decode(b64).ok()?;
                    let text = String::from_utf8(bytes).ok()?;
                    let text = text.trim_start_matches('\u{feff}');
                    serde_json::from_str::<Value>(text).ok()
                })
            } else {
                let text = body_text.trim_start_matches('\u{feff}');
                serde_json::from_str::<Value>(text).ok()
            };
            if let Some(j) = parsed {
                if j.is_object() { return Some(j); }
            }
        }
    }
    None
}

fn parse_github_repo(github_url: &str) -> Option<(String, String)> {
    let rest = github_url.trim().strip_prefix("https://github.com/")?;
    let mut parts = rest.split('/').filter(|p| !p.is_empty());
    let owner = parts.next()?.to_string();
    let repo = parts.next()?.trim_end_matches(".git").to_string();
    if owner.is_empty() || repo.is_empty() { return None; }
    Some((owner, repo))
}

fn resolve_plugin_icon(icon: &str, github_url: &str) -> String {
    let val = icon.trim();
    if val.is_empty() { return String::new(); }
    let lower = val.to_ascii_lowercase();
    if lower.starts_with("https://") || lower.starts_with("http://") || lower.starts_with("data:image/") {
        return val.to_string();
    }
    // raw base64
    let compact: String = val.chars().filter(|c| !c.is_whitespace()).collect();
    if compact.len() > 64 && compact.chars().all(|c| c.is_ascii_alphanumeric() || c == '+' || c == '/' || c == '=') {
        return format!("data:image/png;base64,{}", compact);
    }
    // relative file in repo
    let is_image = [".png", ".jpg", ".jpeg", ".webp", ".gif", ".svg"].iter().any(|ext| lower.ends_with(ext));
    if is_image {
        if let Some((owner, repo)) = parse_github_repo(github_url) {
            let clean = val.trim_start_matches('/');
            return format!("https://raw.githubusercontent.com/{}/{}/main/{}", owner, repo, clean);
        }
    }
    val.to_string()
}

pub async fn admin_refresh_plugins(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let admin_ok = check_admin(&store.http_client(), &headers, Some(&body)).await.is_ok();
    if !admin_ok && !is_cron_authorized(&headers) {
        return err(StatusCode::UNAUTHORIZED, "admin or cron auth required");
    }

    let plugins_val = match store.read_json("plugins.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let mut plugins = plugins_val.as_array().cloned().unwrap_or_default();
    let client = store.http_client();
    let mut updated = 0usize;
    let mut checked = 0usize;

    for p in plugins.iter_mut() {
        let Some(obj) = p.as_object_mut() else { continue; };
        let Some(github_url) = obj.get("githubUrl").and_then(|v| v.as_str()).map(|s| s.to_string()) else { continue; };
        checked += 1;
        let Some(manifest) = fetch_repo_manifest(&client, &github_url).await else { continue; };
        let mut changed = false;
        if let Some(v) = manifest.get("version").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if obj.get("version").and_then(|x| x.as_str()) != Some(v) {
                obj.insert("version".into(), json!(v));
                changed = true;
            }
        }
        if let Some(name) = manifest.get("name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if obj.get("name").and_then(|x| x.as_str()) != Some(name) {
                obj.insert("name".into(), json!(name));
                changed = true;
            }
        }
        let desc = manifest.get("description").or_else(|| manifest.get("desc")).and_then(|v| v.as_str());
        if let Some(desc) = desc {
            if obj.get("description").and_then(|x| x.as_str()) != Some(desc) {
                obj.insert("description".into(), json!(desc));
                changed = true;
            }
        }
        if let Some(tags) = manifest.get("tags").filter(|v| v.is_array()) {
            if obj.get("tags") != Some(tags) {
                obj.insert("tags".into(), tags.clone());
                changed = true;
            }
        }
        if let Some(perms) = manifest.get("permissions").filter(|v| v.is_array()) {
            if obj.get("permissions") != Some(perms) {
                obj.insert("permissions".into(), perms.clone());
                changed = true;
            }
        }
        if let Some(ptype) = manifest.get("type").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
            if obj.get("type").and_then(|x| x.as_str()) != Some(ptype) {
                obj.insert("type".into(), json!(ptype));
                changed = true;
            }
        }
        if let Some(deps) = manifest.get("dependencies") {
            if deps.is_array() || deps.is_object() {
                if obj.get("dependencies") != Some(deps) {
                    obj.insert("dependencies".into(), deps.clone());
                    changed = true;
                }
            }
        }
        if let Some(icon) = manifest.get("icon").and_then(|v| v.as_str()).map(|s| s.trim()).filter(|s| !s.is_empty()) {
            let resolved = resolve_plugin_icon(icon, &github_url);
            if !resolved.is_empty() && obj.get("icon").and_then(|x| x.as_str()) != Some(resolved.as_str()) {
                obj.insert("icon".into(), json!(resolved));
                changed = true;
            }
        }
        if changed {
            obj.insert("updatedAt".into(), json!(iso_now()));
            updated += 1;
        }
    }

    if updated > 0 {
        if let Err(e) = store.write_json("plugins.json", &Value::Array(plugins)).await {
            return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
        }
    }

    json_response(StatusCode::OK, json!({"ok": true, "checked": checked, "updated": updated}))
}

pub async fn ideas_list(State(store): State<AppState>) -> Response {
    let list = match store.read_json("ideas.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let mut items = list.as_array().cloned().unwrap_or_default();
    items.sort_by(|a, b| {
        let db = b.get("date").and_then(|v| v.as_str()).unwrap_or("");
        let da = a.get("date").and_then(|v| v.as_str()).unwrap_or("");
        db.cmp(da)
    });
    let mut resp = json_response(StatusCode::OK, Value::Array(items));
    if let Ok(hv) = HeaderValue::from_str("no-store") {
        resp.headers_mut().insert(header::CACHE_CONTROL, hv);
    }
    resp
}

pub async fn ideas_submit(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let Some(user) = require_gh_user(&store.http_client(), &headers, Some(&body)).await else {
        return err(StatusCode::UNAUTHORIZED, "auth_required");
    };
    if account_too_young(&user) {
        return json_response(
            StatusCode::FORBIDDEN,
            json!({"error": "account_age", "minDays": 90}),
        );
    }
    let cooldown_ms = env_minutes("IDEA_COOLDOWN_MIN", 10) * 60 * 1000;
    let wait_ms = store
        .claim_rate_limit(&format!("rl:idea:{}", user.login.to_lowercase()), cooldown_ms)
        .await;
    if wait_ms > 0 {
        return json_response(
            StatusCode::TOO_MANY_REQUESTS,
            json!({
                "error": "rate_limited",
                "retryAfterMin": (wait_ms + 59_999) / 60_000,
                "limitMin": cooldown_ms / 60_000,
            }),
        );
    }

    let text: String = body
        .get("text")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .chars()
        .take(2000)
        .collect();
    if text.is_empty() {
        return err(StatusCode::BAD_REQUEST, "text required");
    }

    let list_val = match store.read_json("ideas.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let mut list = match list_val {
        Value::Array(a) => a,
        _ => return err(StatusCode::INTERNAL_SERVER_ERROR, "ideas storage corrupted"),
    };
    list.push(json!({
        "id": random_id("i"),
        "author": format!("@{}", user.login),
        "login": user.login,
        "text": text,
        "date": iso_now(),
    }));
    if let Err(e) = store.write_json("ideas.json", &Value::Array(list)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"ok": true}))
}

pub async fn ideas_delete(
    State(store): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<std::collections::HashMap<String, String>>,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    if let Err(e) = check_admin(&store.http_client(), &headers, Some(&body)).await {
        return err(StatusCode::UNAUTHORIZED, &e);
    }
    let mut id = body
        .get("id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if id.is_empty() {
        id = query_param(&q, "id");
    }
    if id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "id required");
    }
    let list_val = store.read_json("ideas.json", json!([])).await.unwrap_or(json!([]));
    let mut list = list_val.as_array().cloned().unwrap_or_default();
    let Some(pos) = list
        .iter()
        .position(|i| i.get("id").and_then(|v| v.as_str()) == Some(id.as_str()))
    else {
        return err(StatusCode::NOT_FOUND, "idea not found");
    };
    list.remove(pos);
    if let Err(e) = store.write_json("ideas.json", &Value::Array(list)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"ok": true}))
}

// ── Reports ────────────────────────────────────────────────────────────────

pub async fn reports_list(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = if bytes.is_empty() { Value::Null } else { parse_body(&bytes) };
    if let Err(e) = check_admin(&store.http_client(), &headers, Some(&body)).await {
        return err(StatusCode::UNAUTHORIZED, &e);
    }
    let list = match store.read_json("reports.json", json!([])).await {
        Ok(v) => v,
        Err(e) => return err(StatusCode::INTERNAL_SERVER_ERROR, &e),
    };
    let mut items = list.as_array().cloned().unwrap_or_default();
    items.sort_by(|a, b| {
        let db = b.get("date").and_then(|v| v.as_str()).unwrap_or("");
        let da = a.get("date").and_then(|v| v.as_str()).unwrap_or("");
        db.cmp(da)
    });
    let mut resp = json_response(StatusCode::OK, Value::Array(items));
    if let Ok(hv) = HeaderValue::from_str("no-store") {
        resp.headers_mut().insert(header::CACHE_CONTROL, hv);
    }
    resp
}

pub async fn reports_submit(
    State(store): State<AppState>,
    headers: HeaderMap,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let Some(user) = require_gh_user(&store.http_client(), &headers, Some(&body)).await else {
        return err(StatusCode::UNAUTHORIZED, "auth_required");
    };
    let cooldown_ms = env_minutes("REPORT_COOLDOWN_MIN", 3) * 60 * 1000;
    let wait_ms = store
        .claim_rate_limit(&format!("rl:report:{}", user.login.to_lowercase()), cooldown_ms)
        .await;
    if wait_ms > 0 {
        return json_response(
            StatusCode::TOO_MANY_REQUESTS,
            json!({
                "error": "rate_limited",
                "retryAfterMin": (wait_ms + 59_999) / 60_000,
                "limitMin": cooldown_ms / 60_000,
            }),
        );
    }

    let text: String = body
        .get("text")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .trim()
        .chars()
        .take(8000)
        .collect();
    if text.is_empty() {
        return err(StatusCode::BAD_REQUEST, "text required");
    }
    let category: String = body
        .get("category")
        .and_then(|v| v.as_str())
        .unwrap_or("bug")
        .trim()
        .chars()
        .take(32)
        .collect();
    let category = if category.is_empty() { "bug".to_string() } else { category };
    let name: String = user.name.chars().take(120).collect();

    let list_val = store.read_json("reports.json", json!([])).await.unwrap_or(json!([]));
    let mut list = list_val.as_array().cloned().unwrap_or_default();
    list.insert(
        0,
        json!({
            "id": random_id("r"),
            "login": user.login,
            "author": format!("@{}", user.login),
            "name": name,
            "category": category,
            "text": text,
            "date": iso_now(),
        }),
    );
    if list.len() > 500 {
        list.truncate(500);
    }
    if let Err(e) = store.write_json("reports.json", &Value::Array(list)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"ok": true}))
}

pub async fn reports_delete(
    State(store): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<std::collections::HashMap<String, String>>,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    if let Err(e) = check_admin(&store.http_client(), &headers, Some(&body)).await {
        return err(StatusCode::UNAUTHORIZED, &e);
    }
    let mut id = body
        .get("id")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if id.is_empty() {
        id = query_param(&q, "id");
    }
    if id.is_empty() {
        return err(StatusCode::BAD_REQUEST, "id required");
    }
    let list_val = store.read_json("reports.json", json!([])).await.unwrap_or(json!([]));
    let mut list = list_val.as_array().cloned().unwrap_or_default();
    let Some(pos) = list
        .iter()
        .position(|r| r.get("id").and_then(|v| v.as_str()) == Some(id.as_str()))
    else {
        return err(StatusCode::NOT_FOUND, "report not found");
    };
    list.remove(pos);
    if let Err(e) = store.write_json("reports.json", &Value::Array(list)).await {
        return err(StatusCode::INTERNAL_SERVER_ERROR, &format!("persist failed: {}", e));
    }
    json_response(StatusCode::OK, json!({"ok": true}))
}

// ── GitHub OAuth login for the website ─────────────────────────────────────

pub async fn auth_start(headers: HeaderMap) -> Response {
    let Some(client_id) = env_non_empty("GITHUB_CLIENT_ID") else {
        return err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "GitHub auth is not configured (GITHUB_CLIENT_ID / AUTH_SECRET missing)",
        );
    };
    let Some(secret) = auth_secret() else {
        return err(
            StatusCode::INTERNAL_SERVER_ERROR,
            "GitHub auth is not configured (GITHUB_CLIENT_ID / AUTH_SECRET missing)",
        );
    };
    let ts = format!("{}", now_ms());
    let ts_b36 = to_base36(ts.parse::<u64>().unwrap_or(0));
    let mut nonce_bytes = [0u8; 8];
    rand::thread_rng().fill_bytes(&mut nonce_bytes);
    let nonce: String = nonce_bytes.iter().map(|b| format!("{:02x}", b)).collect();
    let state_payload = format!("{}.{}", ts_b36, nonce);
    let state = format!("{}.{}", state_payload, hmac_b64url(&secret, &state_payload));
    let redirect_uri = callback_url(&headers);
    let url = format!(
        "https://github.com/login/oauth/authorize?client_id={}&redirect_uri={}&scope={}&state={}&allow_signup=true",
        crate::store::percent_encode(&client_id),
        crate::store::percent_encode(&redirect_uri),
        crate::store::percent_encode("read:user"),
        crate::store::percent_encode(&state),
    );
    Redirect::temporary(&url).into_response()
}

pub async fn auth_callback(
    State(store): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<std::collections::HashMap<String, String>>,
) -> Response {
    let Some(secret) = auth_secret() else {
        return Redirect::to("/#authError=GitHub%20auth%20is%20not%20configured").into_response();
    };
    let code = query_param(&q, "code");
    let state = query_param(&q, "state");
    if code.is_empty() || state.is_empty() {
        return redirect_auth_error("missing code/state");
    }
    let parts: Vec<&str> = state.split('.').collect();
    if parts.len() != 3 {
        return redirect_auth_error("bad state");
    }
    let expected = hmac_b64url(&secret, &format!("{}.{}", parts[0], parts[1]));
    if !crate::auth::constant_time_eq(parts[2], &expected) {
        return redirect_auth_error("state signature mismatch");
    }
    let ts_ms = u64::from_str_radix(parts[0], 36).unwrap_or(0);
    if now_ms() as u64 - ts_ms > 10 * 60 * 1000 {
        return redirect_auth_error("state expired, try again");
    }

    let client = store.http_client();
    let redirect_uri = callback_url(&headers);
    let token_resp = client
        .post("https://github.com/login/oauth/access_token")
        .header("content-type", "application/json")
        .header("accept", "application/json")
        .json(&json!({
            "client_id": env_non_empty("GITHUB_CLIENT_ID").unwrap_or_default(),
            "client_secret": env_non_empty("GITHUB_CLIENT_SECRET").unwrap_or_default(),
            "code": code,
            "redirect_uri": redirect_uri,
        }))
        .timeout(Duration::from_secs(20))
        .send()
        .await;
    let token_json: Value = match token_resp {
        Ok(r) => r.json().await.unwrap_or_else(|_| json!({})),
        Err(_) => return redirect_auth_error("token exchange failed"),
    };
    let access_token = token_json
        .get("access_token")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    if access_token.is_empty() {
        let desc = token_json
            .get("error_description")
            .and_then(|v| v.as_str())
            .unwrap_or("no access_token from GitHub");
        return redirect_auth_error(desc);
    }

    let profile_resp = client
        .get("https://api.github.com/user")
        .header("authorization", format!("Bearer {}", access_token))
        .header("accept", "application/vnd.github+json")
        .header("user-agent", "xuncode-market")
        .send()
        .await;
    let profile: Value = match profile_resp {
        Ok(r) if r.status().is_success() => r.json().await.unwrap_or_else(|_| json!({})),
        _ => return redirect_auth_error("profile request failed"),
    };
    let login = profile.get("login").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let name = profile
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or(&login)
        .to_string();
    let avatar = profile
        .get("avatar_url")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let created = profile
        .get("created_at")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let payload = serde_json::to_string(&json!({
        "login": login,
        "name": name,
        "avatar": avatar,
        "created": created,
        "admin": is_admin_login(&login),
        "exp": now_ms() + 30 * 24 * 60 * 60 * 1000,
    }))
    .unwrap_or_default();
    let sig = hmac_b64url(&secret, &payload);
    let token = format!("{}.{}", URL_SAFE_NO_PAD.encode(payload.as_bytes()), sig);
    let proto = header_proto(&headers);
    let host = header_host(&headers);
    let location = format!(
        "{}://{}/#auth={}",
        proto,
        host,
        crate::store::percent_encode(&token)
    );
    Redirect::to(&location).into_response()
}

pub async fn auth_me(
    State(_store): State<AppState>,
    bytes: Bytes,
) -> Response {
    let body = parse_body(&bytes);
    let token = body.get("token").and_then(|v| v.as_str()).unwrap_or("");
    if token.is_empty() || !token.contains('.') {
        return err(StatusCode::BAD_REQUEST, "token required");
    }
    let Some(secret) = auth_secret() else {
        return err(StatusCode::INTERNAL_SERVER_ERROR, "auth not configured");
    };
    match crate::auth::verify_gh_token(token, &secret) {
        Some(user) => json_response(StatusCode::OK, serde_json::to_value(user).unwrap_or(json!({}))),
        None => err(StatusCode::UNAUTHORIZED, "invalid token"),
    }
}

fn redirect_auth_error(message: &str) -> Response {
    Redirect::to(&format!(
        "/#authError={}",
        crate::store::percent_encode(message)
    ))
    .into_response()
}

fn header_proto(headers: &HeaderMap) -> String {
    headers
        .get("x-forwarded-proto")
        .and_then(|h| h.to_str().ok())
        .filter(|s| !s.is_empty())
        .unwrap_or("https")
        .to_string()
}

fn header_host(headers: &HeaderMap) -> String {
    headers
        .get("x-forwarded-host")
        .or_else(|| headers.get(header::HOST))
        .and_then(|h| h.to_str().ok())
        .filter(|s| !s.is_empty())
        .unwrap_or("localhost")
        .to_string()
}

fn callback_url(headers: &HeaderMap) -> String {
    format!(
        "{}://{}/api/auth/callback",
        header_proto(headers),
        header_host(headers)
    )
}

fn to_base36(mut value: u64) -> String {
    const DIGITS: &[u8] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    if value == 0 {
        return "0".to_string();
    }
    let mut out = Vec::new();
    while value > 0 {
        out.push(DIGITS[(value % 36) as usize]);
        value /= 36;
    }
    out.reverse();
    String::from_utf8(out).unwrap_or_default()
}


#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base36_encoding() {
        assert_eq!(to_base36(0), "0");
        assert_eq!(to_base36(35), "z");
        assert_eq!(to_base36(36), "10");
        assert_eq!(to_base36(123456), "2n9c");
    }

    #[test]
    fn iso_now_parses() {
        assert!(chrono::DateTime::parse_from_rfc3339(&iso_now()).is_ok());
    }

    #[test]
    fn random_ids_are_unique_and_prefixed() {
        let a = random_id("i");
        let b = random_id("i");
        assert!(a.starts_with("i_"));
        assert_ne!(a, b);
    }

    #[test]
    fn parse_body_handles_empty_and_invalid_json() {
        assert_eq!(parse_body(&Bytes::from_static(b"")), json!({}));
        assert_eq!(parse_body(&Bytes::from_static(b"not json")), json!({}));
        assert_eq!(
            parse_body(&Bytes::from_static(br#"{"a":1}"#)),
            json!({"a": 1})
        );
    }

    #[test]
    fn env_minutes_uses_default_for_bad_values() {
        assert_eq!(env_minutes("XUNCODE_TEST_UNSET_ENV", 7), 7);
    }
}

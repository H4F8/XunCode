//! XunCode marketplace backend (Rust / axum).
//!
//! Serves the same HTTP API as the legacy Vercel serverless gateway and hosts
//! the marketplace website (`public/index.html`) at `/` and `/admin`.
//!
//! The exact same router is used by:
//!   - `api/axum.rs` — Vercel Function entrypoint (official Rust runtime),
//!   - `src/main.rs` — standalone binary for local development / Docker.

pub mod auth;
pub mod handlers;
pub mod store;

use std::net::SocketAddr;

use axum::http::{header, Method, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{any, get};
use axum::{Json, Router};
use serde_json::json;
use tower_http::cors::{Any, CorsLayer};

use store::Store;

const INDEX_HTML: &str = include_str!("../public/index.html");

async fn health() -> Json<serde_json::Value> {
    Json(json!({"ok": true, "service": "xuncode-market", "version": env!("CARGO_PKG_VERSION")}))
}

async fn index_html() -> Response {
    (
        StatusCode::OK,
        [(header::CONTENT_TYPE, "text/html; charset=utf-8")],
        INDEX_HTML,
    )
        .into_response()
}

async fn unknown_endpoint() -> Response {
    (
        StatusCode::NOT_FOUND,
        Json(json!({"error": "unknown endpoint"})),
    )
        .into_response()
}

pub fn api_router(store: Store) -> Router {
    Router::new()
        .route("/api/plugins/list", get(handlers::plugins_list))
        .route("/api/plugins/info", get(handlers::plugins_info))
        .route(
            "/api/plugins/review",
            get(handlers::plugins_review_get).post(handlers::plugins_review_post),
        )
        .route(
            "/api/plugins/reviews",
            get(handlers::plugins_review_get).post(handlers::plugins_review_post),
        )
        .route("/api/plugins/download", axum::routing::post(handlers::plugins_download))
        .route("/api/admin/ping", get(handlers::admin_ping))
        .route("/api/admin/pending", get(handlers::admin_pending))
        .route("/api/admin/approve", axum::routing::post(handlers::admin_approve))
        .route("/api/admin/reject", axum::routing::post(handlers::admin_reject))
        .route("/api/admin/submit", axum::routing::post(handlers::admin_submit))
        .route("/api/admin/refresh-plugins", get(handlers::admin_refresh_plugins).post(handlers::admin_refresh_plugins))
        .route("/api/ideas/list", get(handlers::ideas_list))
        .route("/api/ideas/submit", axum::routing::post(handlers::ideas_submit))
        .route("/api/ideas/delete", axum::routing::post(handlers::ideas_delete))
        .route(
            "/api/reports/list",
            get(handlers::reports_list).post(handlers::reports_list),
        )
        .route("/api/reports/submit", axum::routing::post(handlers::reports_submit))
        .route("/api/reports/delete", axum::routing::post(handlers::reports_delete))
        .route("/api/auth/start", get(handlers::auth_start))
        .route("/api/auth/callback", get(handlers::auth_callback))
        .route("/api/auth/me", axum::routing::post(handlers::auth_me))
        .route("/api", any(unknown_endpoint))
        .route("/api/{*rest}", any(unknown_endpoint))
        .with_state(store)
}

pub fn build_app(store: Store) -> Router {
    let cors = CorsLayer::new()
        .allow_origin(Any)
        .allow_methods([Method::GET, Method::POST, Method::OPTIONS])
        .allow_headers([
            header::CONTENT_TYPE,
            header::ACCEPT,
            header::AUTHORIZATION,
            header::HeaderName::from_static("x-admin-key"),
            header::HeaderName::from_static("x-gh-token"),
        ]);

    Router::new()
        .route("/", get(index_html))
        .route("/admin", get(index_html))
        .route("/index.html", get(index_html))
        .route("/health", get(health))
        .merge(api_router(store))
        .layer(cors)
}

pub fn app_from_env() -> Router {
    build_app(Store::from_env())
}

/// Runs the standalone HTTP server (local development, Docker, self-hosting).
/// Vercel uses `api/axum.rs` instead.
pub async fn serve_standalone() {
    let port = std::env::var("PORT")
        .ok()
        .and_then(|p| p.parse::<u16>().ok())
        .unwrap_or(8080);
    let host = std::env::var("HOST").unwrap_or_else(|_| "0.0.0.0".to_string());
    let app = app_from_env();
    let addr: SocketAddr = format!("{}:{}", host, port)
        .parse()
        .unwrap_or_else(|_| SocketAddr::from(([0, 0, 0, 0], port)));
    let listener = match tokio::net::TcpListener::bind(addr).await {
        Ok(l) => l,
        Err(e) => {
            eprintln!("failed to bind {}: {}", addr, e);
            std::process::exit(1);
        }
    };
    println!("xuncode-market listening on http://{}", addr);
    if let Err(e) = axum::serve(listener, app).await {
        eprintln!("server error: {}", e);
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn app_builds_without_panicking() {
        let _ = build_app(Store::from_env());
    }

    #[test]
    fn index_is_embedded() {
        assert!(INDEX_HTML.contains("<!DOCTYPE html>"));
    }
}

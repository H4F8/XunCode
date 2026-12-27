//! Standalone binary for local development / Docker.
//!
//! On Vercel the same router is served by `api/axum.rs` using the official
//! `vercel_runtime` Rust runtime.

#[tokio::main]
async fn main() {
    xuncode_market::serve_standalone().await;
}

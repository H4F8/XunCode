//! Vercel Function entrypoint (official Rust runtime, `vercel_runtime` 2.x).
//!
//! Every request is rewritten here by `vercel.json`; the axum router keeps
//! handling the original API paths and the embedded marketplace website.

use tower::ServiceBuilder;
use vercel_runtime::axum::VercelLayer;
use vercel_runtime::Error;

#[tokio::main]
async fn main() -> Result<(), Error> {
    let app = ServiceBuilder::new()
        .layer(VercelLayer::new())
        .service(xuncode_market::app_from_env());
    vercel_runtime::run(app).await
}

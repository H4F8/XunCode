FROM rust:1-bookworm AS builder
WORKDIR /app
COPY Cargo.toml ./
COPY src ./src
COPY api ./api
COPY public ./public
COPY data ./data
RUN cargo build --release --bin xuncode-market

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=builder /app/target/release/xuncode-market /usr/local/bin/xuncode-market
COPY public ./public
COPY data ./data
ENV HOST=0.0.0.0 PORT=8080 MARKET_DATA_DIR=/app/data
EXPOSE 8080
CMD ["xuncode-market"]

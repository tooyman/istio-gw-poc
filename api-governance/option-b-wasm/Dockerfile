# ─────────────────────────────────────────────────────────────────────────────
# Stage 1 — compile Go → WebAssembly with tinygo
# ─────────────────────────────────────────────────────────────────────────────
# tinygo produces a much smaller WASM binary than the standard Go compiler
# (~100 KB vs ~2 MB) which matters for Envoy's plugin load time.
FROM tinygo/tinygo:0.31.2 AS builder

WORKDIR /src
COPY --chmod=666 src/go.mod ./
COPY --chmod=644 src/main.go ./

# Generate go.sum and download dependencies
RUN go mod tidy && go mod download

# Build the WASM binary
# -scheduler=none : proxy-wasm does not need goroutine scheduling
# -target=wasi    : compatible with Envoy's V8/WasmTime runtime
RUN tinygo build \
        -o /src/apikey-validator.wasm \
        -scheduler=none \
        -target=wasi \
        .

# ─────────────────────────────────────────────────────────────────────────────
# Stage 2 — serve the WASM file from nginx
# WasmPlugin references: http://wasm-server.infra.svc.cluster.local/apikey-validator.wasm
# ─────────────────────────────────────────────────────────────────────────────
FROM nginx:1.25-alpine

COPY --from=builder /src/apikey-validator.wasm /usr/share/nginx/html/apikey-validator.wasm

# Serve with correct MIME type for Envoy WASM fetch
RUN printf 'server {\n\
    listen 80;\n\
    root /usr/share/nginx/html;\n\
    location / {\n\
        types { application/wasm wasm; }\n\
        default_type application/wasm;\n\
    }\n\
    location /health { return 200 "ok"; }\n\
}\n' > /etc/nginx/conf.d/default.conf

EXPOSE 80

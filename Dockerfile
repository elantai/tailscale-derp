# Stage 1: Build derper binary
FROM golang:1.26.4-alpine AS builder

# Install build dependencies
RUN apk add --no-cache git

# Define Tailscale version to build (default: main)
ARG TAILSCALE_VERSION=main

# Build derper
RUN CGO_ENABLED=0 go install tailscale.com/cmd/derper@${TAILSCALE_VERSION}
# If in china use goproxy
#RUN CGO_ENABLED=0 GOPROXY=https://goproxy.cn,direct go install tailscale.com/cmd/derper@${TAILSCALE_VERSION}


# Stage 2: Runtime image
FROM alpine:latest

# Install runtime dependencies (ca-certificates for external API, openssl for cert generation)
RUN apk add --no-cache ca-certificates openssl

WORKDIR /app

# Copy binary from builder
COPY --from=builder /go/bin/derper /app/derper

# Copy entrypoint script
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

# Expose default ports:
# 443/TCP - HTTPS/DERP traffic
# 80/TCP - HTTP/Let's Encrypt validation
# 3478/UDP - STUN traffic
EXPOSE 443/tcp 80/tcp 3478/udp

# Run entrypoint
ENTRYPOINT ["/app/entrypoint.sh"]

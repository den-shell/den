# Multi-stage Dockerfile for Den Shell
# Produces minimal Alpine-based image with Den Shell

# Stage 1: Download binary
FROM alpine:20261128 AS downloader

ARG TARGETARCH
ARG VERSION=0.2.4
ARG REPO=den-shell/den

WORKDIR /tmp

# Install dependencies
RUN apk add --no-cache curl tar

# Download archive and verify SHA-256 checksum before extracting
RUN if [ "$TARGETARCH" = "arm64" ]; then \
      ARCH="linux-arm64"; \
    else \
      ARCH="linux-x64"; \
    fi && \
    ARCHIVE="den-${ARCH}-${VERSION}.tar.gz" && \
    BASE_URL="https://github.com/${REPO}/releases/download/v${VERSION}" && \
    curl -fsSL "${BASE_URL}/${ARCHIVE}" -o "${ARCHIVE}" && \
    curl -fsSL "${BASE_URL}/checksums.txt" -o checksums.txt && \
    grep "  ${ARCHIVE}\$" checksums.txt | sha256sum -c - && \
    tar -xzf "${ARCHIVE}"

# Stage 2: Final minimal image
FROM alpine:20261128

ARG VERSION=0.2.4

LABEL maintainer="Den Shell <support@stacksjs.org>"
LABEL description="Den Shell - Modern POSIX shell written in Zig"
LABEL version="${VERSION}"

# Install minimal runtime dependencies (Linux musl binary is statically linked)
RUN apk add --no-cache ca-certificates

# Copy den binary from downloader stage
COPY --from=downloader /tmp/den /usr/local/bin/den

# Create non-root user
RUN addgroup -g 1000 den && \
    adduser -D -u 1000 -G den -s /usr/local/bin/den den

# Add den to /etc/shells
RUN echo "/usr/local/bin/den" >> /etc/shells

# Set up home directory
WORKDIR /home/den
USER den

# Set den as default shell
SHELL ["/usr/local/bin/den", "-c"]

# Health check
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=1 \
  CMD den version || exit 1

# Default command
CMD ["/usr/local/bin/den"]

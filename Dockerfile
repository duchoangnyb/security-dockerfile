# syntax=docker/dockerfile:1
########################################################################
# Security Scanner image
#   Bundles: git, ClamAV, Trivy, Gitleaks, Syft, Grype + pip tools
#   Base: python:3.12-slim (Debian bookworm) — small, has pip ready.
########################################################################
FROM python:3.12-slim-bookworm

# ---- Tool versions (pin for reproducible builds) ---------------------
ARG TRIVY_VERSION=0.71.2
ARG GITLEAKS_VERSION=8.21.2
ARG SYFT_VERSION=1.18.1
ARG GRYPE_VERSION=0.87.0

ENV DEBIAN_FRONTEND=noninteractive \
    PIP_NO_CACHE_DIR=1 \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

# ---------------------------------------------------------------------
# 1. OS packages: git (clone), ClamAV (clamscan + freshclam), curl/tar
#    (to fetch the static binaries below). Clean apt cache in same layer.
# ---------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        tar \
        git \
        clamav \
        clamav-freshclam \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------
# 2. Update the ClamAV virus database at build time.
#    The shipped freshclam.conf has an "Example" guard line that must be
#    removed before freshclam will run. We don't fail the build if the
#    mirror is briefly unavailable (you can re-run freshclam at runtime).
# ---------------------------------------------------------------------
RUN sed -i 's/^Example/#Example/' /etc/clamav/freshclam.conf || true \
    && freshclam --quiet || echo "WARN: freshclam failed at build time; run it at startup."

# ---------------------------------------------------------------------
# 3. Install the Go static binaries (Trivy, Gitleaks, Syft, Grype).
#    These are single self-contained executables -> dropped straight into
#    /usr/local/bin, no runtime/interpreter baggage. arch auto-detected.
# ---------------------------------------------------------------------
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    # Each project names its assets differently, so map per-tool.
    case "$arch" in \
        amd64) TRIVY_ARCH=Linux-64bit; GL_ARCH=x64;   AN_ARCH=amd64 ;; \
        arm64) TRIVY_ARCH=Linux-ARM64; GL_ARCH=arm64; AN_ARCH=arm64 ;; \
        *) echo "unsupported arch: $arch" >&2; exit 1 ;; \
    esac; \
    # Trivy
    curl -sSfL "https://github.com/aquasecurity/trivy/releases/download/v${TRIVY_VERSION}/trivy_${TRIVY_VERSION}_${TRIVY_ARCH}.tar.gz" \
        | tar -xz -C /usr/local/bin trivy; \
    # Gitleaks
    curl -sSfL "https://github.com/gitleaks/gitleaks/releases/download/v${GITLEAKS_VERSION}/gitleaks_${GITLEAKS_VERSION}_linux_${GL_ARCH}.tar.gz" \
        | tar -xz -C /usr/local/bin gitleaks; \
    # Syft
    curl -sSfL "https://github.com/anchore/syft/releases/download/v${SYFT_VERSION}/syft_${SYFT_VERSION}_linux_${AN_ARCH}.tar.gz" \
        | tar -xz -C /usr/local/bin syft; \
    # Grype
    curl -sSfL "https://github.com/anchore/grype/releases/download/v${GRYPE_VERSION}/grype_${GRYPE_VERSION}_linux_${AN_ARCH}.tar.gz" \
        | tar -xz -C /usr/local/bin grype; \
    chmod +x /usr/local/bin/trivy /usr/local/bin/gitleaks /usr/local/bin/syft /usr/local/bin/grype; \
    # sanity check
    git --version && clamscan --version && trivy --version \
        && gitleaks version && syft version && grype version

# ---------------------------------------------------------------------
# 4. Python CLI tools used directly by the scanners.
#    Copied first (separate from the source) so this layer is cached and
#    only re-runs when the pinned dependencies actually change.
# ---------------------------------------------------------------------
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt

# ---------------------------------------------------------------------
# 5. Application source. The code uses flat imports (e.g. `from models
#    import ...`), so main.py and scanners/ must sit at the workdir root.
# ---------------------------------------------------------------------
WORKDIR /app
COPY security-scanner/ /app/

# Results directory (overridden by the K8s emptyDir mount, but created so
# the image also works when run standalone with `docker run`).
RUN mkdir -p /results

# Entrypoint = the batch scanner. The repo URL is passed as the CMD arg
# by the K8s Job (or `docker run ... <repo-url>`).
ENTRYPOINT ["python", "main.py"]


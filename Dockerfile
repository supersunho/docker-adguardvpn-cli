FROM ubuntu:24.04 AS nftables-armv7
ARG TARGETPLATFORM
COPY packaging/nftables-armv7-cgroup-id.patch.in /tmp/nftables-cgroup-id.patch
RUN set -eu; \
    mkdir -p /out; \
    if [ "$TARGETPLATFORM" = linux/arm/v7 ]; then \
        apt-get update -qq; \
        apt-get install -y --no-install-recommends \
            ca-certificates curl gcc make libc6-dev pkg-config patch xz-utils \
            libgmp-dev libjansson-dev libmnl-dev libnftnl-dev; \
        cd /tmp; \
        curl -fsSLO https://www.netfilter.org/projects/nftables/files/nftables-1.0.9.tar.xz; \
        echo 'a3c304cd9ba061239ee0474f9afb938a9bb99d89b960246f66f0c3a0a85e14cd  nftables-1.0.9.tar.xz' | sha256sum -c -; \
        tar -xf nftables-1.0.9.tar.xz; \
        cd nftables-1.0.9; \
        patch -p1 < /tmp/nftables-cgroup-id.patch; \
        ./configure --disable-shared --disable-man-doc --without-cli --with-json; \
        make -j2; \
        install -Dm755 src/nft /out/usr/sbin/nft; \
    fi

FROM ubuntu:24.04 AS base

ARG PUID=1001
ARG PGID=1001
ARG AGCLI_VERSION=latest

ENV DEBIAN_FRONTEND=noninteractive 

RUN echo "🔍 Setting up Ubuntu 24.04 LTS build environment..." && \
    echo "🏗️ Configuring Ubuntu for maximum compatibility..." && \
    export DEBIAN_FRONTEND=noninteractive && \
    ln -snf /usr/share/zoneinfo/$TZ /etc/localtime && \
    echo $TZ > /etc/timezone && \
    echo "⚙️ Configuring APT cache for optimal build performance..." && \
    rm -f /etc/apt/apt.conf.d/docker-clean && \
    echo 'Binary::apt::APT::Keep-Downloaded-Packages "true";' > /etc/apt/apt.conf.d/keep-cache && \
    echo "✅ Ubuntu environment configuration completed"

RUN --mount=type=cache,target=/var/cache/apt,sharing=locked \ 
    --mount=type=cache,target=/var/lib/apt,sharing=locked \
    echo "📦 Installing Ubuntu build packages..." && \
    echo "🔍 Using Ubuntu 24.04 LTS packages for maximum stability..." && \
    apt-get update -qq >/dev/null 2>&1 && \
    echo "📦 Installing development packages..." && \
    apt-get install -qq -y --no-install-recommends  \
        curl gpg iproute2 sudo tzdata jq iputils-ping dnsutils \
        nftables socat \
        >/dev/null 2>&1 && \
    echo "✅ Base packages installed successfully" && \
    echo "🔒 Updating CA certificates for maximum compatibility..." && \
    apt-get install -qq -y apt-utils ca-certificates && \
    update-ca-certificates && \
    echo "✅ CA certificates updated"

# On ARMv7 the distribution nft truncates cgroup socket IDs to inode width.
COPY --from=nftables-armv7 /out/ /

# Download and install AdGuard VPN CLI.
# When AGCLI_VERSION is "latest", fetch the latest release tag from GitHub.
# Otherwise, use the exact upstream release tag specified by the caller.
#
# The upstream installer has a built-in default package version that can lag
# behind the release tag. Always pass the package version explicitly instead
# of relying on that stale default.
#
# Integrity flow:
#   1. Resolve the release metadata from the GitHub API
#   2. Download install.sh from the release asset, not a mutable branch path
#   3. Compare its SHA256 with the API-published asset digest
#   4. Fail closed when the digest is missing or mismatched
#   5. After installation, compute and log SHA256 of the installed binary
RUN set -eu; \
    if [ "${AGCLI_VERSION}" = "latest" ]; then \
        echo "🔍 Fetching latest AdGuard VPN CLI release..."; \
        curl -fsSL -o /tmp/release.json \
            https://api.github.com/repos/AdguardTeam/AdGuardVPNCLI/releases/latest; \
        ACTUAL_VERSION=$(jq -er '.tag_name // empty' /tmp/release.json); \
        echo "📦 Latest version: ${ACTUAL_VERSION}"; \
    else \
        ACTUAL_VERSION="${AGCLI_VERSION}"; \
        echo "📦 Using specified version: ${ACTUAL_VERSION}"; \
    fi; \
    [ -n "$ACTUAL_VERSION" ] || { echo "ERROR: Could not determine version"; exit 1; }; \
    echo "🔐 Validating release tag format..." && \
    echo "${ACTUAL_VERSION}" | grep -qE '^v[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z][0-9A-Za-z.-]*)?$' || { \
        echo "❌ Invalid release tag: ${ACTUAL_VERSION}" >&2; \
        echo "❌ Expected vX.Y.Z or vX.Y.Z-suffix" >&2; \
        exit 1; \
    }; \
    echo "✅ Release tag format verified: ${ACTUAL_VERSION}"; \
    if [ "${AGCLI_VERSION}" != "latest" ]; then \
        curl -fsSL -o /tmp/release.json \
            "https://api.github.com/repos/AdguardTeam/AdGuardVPNCLI/releases/tags/${ACTUAL_VERSION}"; \
    fi; \
    EXPECTED_INSTALL_SHA256=$(jq -er \
        '.assets[] | select(.name == "install.sh") | .digest // empty | sub("^sha256:"; "")' \
        /tmp/release.json); \
    echo "${EXPECTED_INSTALL_SHA256}" | grep -qE '^[0-9a-fA-F]{64}$' || { \
        echo "❌ Release API did not provide a valid install.sh SHA256 digest" >&2; \
        exit 1; \
    }; \
    SOURCE_VERSION="${ACTUAL_VERSION#v}"; \
    PACKAGE_VERSION="${SOURCE_VERSION%-release}"; \
    [ -n "$PACKAGE_VERSION" ] || { echo "ERROR: Could not determine package version"; exit 1; }; \
    echo "⬇️  Downloading AdGuard VPN CLI ${ACTUAL_VERSION}..."; \
    curl -fsSL -o /tmp/install.sh \
        "https://github.com/AdguardTeam/AdGuardVPNCLI/releases/download/${ACTUAL_VERSION}/install.sh" && \
    echo "🔐 Computing SHA256 of install.sh..." && \
    INSTALL_SHA256=$(sha256sum /tmp/install.sh | cut -d' ' -f1) && \
    echo "SHA256(install.sh)=${INSTALL_SHA256}" && \
    if [ "${INSTALL_SHA256}" != "${EXPECTED_INSTALL_SHA256}" ]; then \
        echo "❌ install.sh checksum MISMATCH — possible tampering!" >&2; \
        rm -f /tmp/install.sh; \
        exit 1; \
    fi && \
    echo "✅ install.sh checksum verified against release asset digest" && \
    USER=root sh /tmp/install.sh -v -a y -V "$PACKAGE_VERSION" && \
    echo "🔐 Computing SHA256 of installed binary..." && \
    BINARY_PATH=$(command -v adguardvpn-cli) && \
    BINARY_SHA256=$(sha256sum "${BINARY_PATH}" | cut -d' ' -f1) && \
    echo "SHA256(${BINARY_PATH})=${BINARY_SHA256}" && \
    rm /tmp/install.sh && \
    echo "🔍 Verifying installed version..." && \
    INSTALLED_VERSION=$(adguardvpn-cli --version 2>&1 | \
        sed -nE 's/.*AdGuard VPN CLI (v?[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?).*/\1/p' | \
        head -n 1) && \
    echo "📋 Installed: ${INSTALLED_VERSION}" && \
    [ -n "${INSTALLED_VERSION}" ] || { echo "❌ Could not parse installed AdGuard VPN CLI version" >&2; exit 1; } && \
    INSTALLED_CLEAN="${INSTALLED_VERSION#v}" && \
    if [ "${PACKAGE_VERSION}" != "${INSTALLED_CLEAN}" ]; then \
        echo "❌ Version mismatch: requested package ${PACKAGE_VERSION}, installed ${INSTALLED_VERSION}" >&2; \
        exit 1; \
    fi && \
    echo "✅ AdGuard VPN CLI ${INSTALLED_VERSION} verified for source tag ${ACTUAL_VERSION}" && \
    echo "${INSTALLED_VERSION}" > /etc/adguardvpn-cli-base-version

# Create non-root user with configurable UID/GID
RUN groupadd -g ${PGID} appuser && \
    useradd -m -u ${PUID} -g appuser -s /bin/bash appuser

# Create data directory structure for appuser
RUN mkdir -p /home/appuser/.local/share/adguardvpn-cli && \
    chown -R appuser:appuser /home/appuser && \
    chown -R appuser:appuser /opt/adguardvpn_cli

# Grant appuser passwordless sudo (required for TUN mode in container)
# adguardvpn-cli internally calls sudo for TUN interface setup; using NOPASSWD:ALL
# is standard for Docker containers where the user already has --cap-add NET_ADMIN.
# Install the rule via a dedicated sudoers.d file (mode 0440) and validate with
# visudo as a build gate so a malformed rule fails the image build instead of
# silently breaking `sudo -n` at container start.
RUN printf '%s\n' 'appuser ALL=(root) NOPASSWD: ALL' \
        > /etc/sudoers.d/adguardvpn-cli \
    && chmod 0440 /etc/sudoers.d/adguardvpn-cli \
    && visudo -cf /etc/sudoers.d/adguardvpn-cli

WORKDIR /opt/adguardvpn_cli
COPY --chmod=755 ./scripts/ ./scripts/

ENV HOME=/home/appuser

# The requested build-arg: an exact tag in CI, "latest" for a default local
# build.  The resolved version is in /etc/adguardvpn-cli-base-version.
LABEL org.supersunho.adguardvpn-cli.base-version="${AGCLI_VERSION}"

USER appuser

EXPOSE 1080

ENTRYPOINT ["/opt/adguardvpn_cli/scripts/docker-entrypoint.sh"]

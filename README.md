# Docker AdGuard VPN CLI

Run [AdGuard VPN CLI](https://github.com/AdguardTeam/AdGuardVPNCLI) in Docker with browser-based device authorization. Use TUN to route containers through the gateway, or SOCKS5 for applications that can select a proxy. The reactive kill switch is enabled by default. The preventive firewall and automatic reconnect are optional.

[Quick start](#getting-started) · [TUN / SOCKS5](#how-to-use) · [Firewall](#preventive-firewall) · [Reconnect](#kill-switch-and-smart-reconnect) · [Configuration](#configuration) · [Release status](#uat-and-platform-status) · [Troubleshooting](#troubleshooting)

## Architecture

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/architecture-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/architecture.svg">
  <img alt="Architecture: separate Docker workloads use a TUN route or SOCKS5 listener in the VPN gateway. The optional firewall controls shared-namespace egress; the AdGuard CLI connects to the VPN server." src="docs/images/architecture.svg" width="760">
</picture>
</p>

The gateway owns the VPN connection. TUN and SOCKS5 are alternative modes; the preventive firewall and Smart Reconnect are independent opt-ins. Workloads share the gateway's network namespace, not its trusted cgroup, when using preventive protection.

### Key features

| Capability | What it does | Default |
| --- | --- | --- |
| TUN / SOCKS5 | Transparent routing in TUN AUTO mode, or an explicit application proxy | TUN |
| Reactive kill switch | Monitors public IP and responds to detected failures | On |
| Preventive firewall | Enforces an outbound policy for shared-network workloads | Off |
| DNS protection | Redirects workload DNS through the local DNS service; optional DoH | Firewall opt-in; DoH unset |
| Smart Reconnect | Bounded recovery from service disconnects, with a possible fastest-location fallback | Off |
| Persistent identity | Reapplies the saved effective MAC across recreates | Off |

## Getting Started

Install Docker Engine and Compose v2. The default configuration uses TUN, so the host must provide `/dev/net/tun` and the gateway needs `NET_ADMIN`.

From the repository directory, prepare the data mount and start the gateway:

```bash
mkdir -p data
sudo chown -R 1001:1001 data
cp .env.example .env
docker compose config --quiet
docker compose up -d
docker compose logs -f adguard-vpn-cli
```

Open the latest device authorization link from the logs in your browser. After approval, press `Ctrl+C` to leave the log view and confirm the CLI reports `Connected` in the default TUN mode:

```bash
docker compose exec adguard-vpn-cli adguardvpn-cli status
```

### What happens after startup

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/startup-authentication-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/startup-authentication.svg">
  <img alt="Startup and device authorization" src="docs/images/startup-authentication.svg" width="760">
</picture>
</p>

The published image runs as UID/GID `1001:1001`. `PUID` and `PGID` apply when building a custom image. The default Compose file uses `supersunho/adguardvpn-cli:latest`. Pin a published version for repeatable deployments. Images are available on Docker Hub (`supersunho/adguardvpn-cli`) and GHCR (`ghcr.io/supersunho/docker-adguardvpn-cli`) for `linux/amd64`, `linux/arm64`, and `linux/arm/v7`.

### Persistence Options

Keep the same storage across restarts and recreates. It holds authentication state, IP detection state, and, when enabled, persistent identity.

| Storage | Setup |
| --- | --- |
| `./data` bind mount (default) | Follow the ownership step in [Getting Started](#getting-started). |
| Named Docker volume | Use the override below. Docker normally initializes the volume with the image's ownership. |

<details>
<summary>Named-volume Compose configuration</summary>

Replace the gateway's `volumes` entry and declare the named volume at the top level.

```yaml
services:
    adguard-vpn-cli:
        volumes:
            - adguard-auth:/home/appuser/.local/share/adguardvpn-cli

volumes:
    adguard-auth:
```

Run the quick start from `cp .env.example .env`. `docker compose down -v` deletes the named volume and its authentication state.

</details>

### Authentication Setup

Approve the device link shown in `docker compose logs adguard-vpn-cli`. The wrapper keeps showing the same link while its device code is valid, including across early CLI exits and container restarts that keep the same data directory; if it prints a different link, use the newest one.

<details>
<summary>OAuth retry and reset behavior</summary>

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/oauth-retry-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/oauth-retry.svg">
  <img alt="OAuth retry and reset" src="docs/images/oauth-retry.svg" width="760">
</picture>
</p>

`ADGUARD_AUTH_TIMEOUT` is the total login budget per startup (900 seconds by default). Stopping a login attempt that is still running can take up to 3 seconds longer. The CLI may end an attempt while its device code is still valid; the wrapper then keeps that code and retries, so the link stays the same while more than 30 seconds of its lifetime remain. While an attempt shows a link with a readable lifetime, it waits for approval until the code expires or the login budget ends. A new link is requested when the code is about to expire, authentication is denied, its lifetime cannot be read, or the CLI repeatedly fails quickly without showing a link or reporting a network error. Repeated immediate failures without a pending code end the login before the budget is used up. Environment-managed CLI settings are reapplied after login.

After `ADGUARD_AUTH_RESET_AFTER_FAILURES` failed login runs in which an explicit authentication denial was reported (default 3), the wrapper clears CLI authentication state and the failure counter. Transient network or CLI failures, timeouts, and unapproved device codes do not advance this counter. The data directory, firewall settings, IP detection settings, and enabled persistent identity are preserved.

</details>

## How to use

Set `ADGUARD_CONNECTION_TYPE` in `.env` to choose the gateway mode. For SOCKS, configure the application to use `socks5h://127.0.0.1:1080` from the shared namespace. Host access is opt-in: publish the port yourself only after setting `ADGUARD_SOCKS5_HOST` to a non-loopback address with `ADGUARD_SOCKS5_USERNAME` and `ADGUARD_SOCKS5_PASSWORD` ([Published ports](#security-considerations)). A plain SOCKS deployment can omit `/dev/net/tun`. The preventive firewall and persistent identity still require `NET_ADMIN`.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/connection-modes-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/connection-modes.svg">
  <img alt="TUN and SOCKS5 connection modes" src="docs/images/connection-modes.svg" width="760">
</picture>
</p>

| | TUN (AUTO) | SOCKS5 |
| --- | --- | --- |
| Application proxy setting | Not required for transparent routing | Explicit proxy required |
| TUN device | Required | Not required for plain SOCKS |
| Traffic selection | Namespace routing | Proxy-aware application traffic |

> [!NOTE]
> Sharing a network namespace does not force applications through SOCKS. Enable preventive protection separately to deny unauthorized direct egress.

<details>
<summary>Example: qBittorrent sidecar with TUN</summary>

Save this as `compose.sidecar.yml` and run `docker compose -f docker-compose.yml -f compose.sidecar.yml up -d`. It adds qBittorrent to the default TUN setup. Open its Web UI at `http://127.0.0.1:8080`. For a protected workload, use the [preventive firewall admission procedure](#preventive-firewall).

```yaml
services:
    adguard-vpn-cli:
        ports:
            - "127.0.0.1:8080:8080"
    qbittorrent:
        image: linuxserver/qbittorrent:latest
        volumes:
            - ./config:/config
            - ./downloads:/downloads
        network_mode: service:adguard-vpn-cli
```

</details>

### Healthcheck behavior

| Gateway mode | Compose healthcheck |
| --- | --- |
| TUN | The CLI exits successfully and reports an affirmative `Connected` status; `Not connected` fails. |
| SOCKS | The configured listener is open and a public-IP request succeeds through it; a listening port alone is not considered healthy. |
| Preventive firewall enabled | Firewall readiness and local DNS listeners pass. Check actual egress and DNS replies from an admitted workload. |

With the kill switch disabled, the supervisor uses these same checks during startup and every minute after the first successful check. SOCKS health probes allow two seconds per service during startup and ten seconds per service on the steady-state minute tick; the compose healthcheck's five two-second probes stay within its 15-second timeout.

## Preventive firewall

The preventive firewall is an opt-in outbound policy for shared-network workloads. It separates gateway and workload cgroups, uses approved endpoint tuples and mode-specific paths, and denies unauthorized direct egress.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/firewall-policy-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/firewall-policy.svg">
  <img alt="Preventive firewall policy" src="docs/images/firewall-policy.svg" width="760">
</picture>
</p>

This is a conceptual policy view, not a literal chain or rule-order listing. The gateway cgroup and the host operator are trusted.

The preventive firewall is off by default. To enable it, set `ADGUARD_PREVENTIVE_FIREWALL=true` in `.env` and save this Compose override as `compose.firewall.yml`:

```yaml
services:
    adguard-vpn-cli:
        cgroup: host
```

Start the gateway with `docker compose -f docker-compose.yml -f compose.firewall.yml up -d`. With `docker run`, use `--cgroupns host`. The Linux Docker host needs cgroup v2 and nftables `socket cgroupv2` support. The gateway needs `NET_ADMIN`, and TUN also needs `/dev/net/tun`.

1. Create the workload stopped, in a separate Docker cgroup with `--network container:adguard-vpn-cli` and `--restart=no`. Keep `NET_ADMIN`, `SYS_ADMIN`, privileged mode, and the Docker socket disabled for the workload. Drop `NET_RAW` (or `ALL`) from the workload's capabilities as well — recreate it with `--cap-drop NET_RAW` or `--cap-drop ALL`: `NET_RAW` is in Docker's default capability set, so a workload that keeps it can send raw `AF_PACKET` frames that bypass the gateway's outbound policy, and admission refuses it.
2. Admit it from the host with `bash scripts/admit-workload.sh adguard-vpn-cli <workload>` after the gateway is ready. Verify VPN egress and DNS from the workload.
3. Stop workloads before restarting the gateway and repeat admission after readiness. After a gateway recreate, recreate workloads with its new namespace reference.

An admission attempt before VPN authentication completes returns exit code `70`.

### Workload admission and lifecycle

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workload-lifecycle-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/workload-lifecycle.svg">
  <img alt="Workload admission and lifecycle" src="docs/images/workload-lifecycle.svg" width="760">
</picture>
</p>

Admission checks local readiness, not the success of every upstream request. Keep independent workload auto-start disabled. The lifecycle above assumes the documented host-side procedure is followed.

<details>
<summary>DNS, LAN access, and trust boundary</summary>

- Optional DoH example: `ADGUARD_FIREWALL_DOH=https://cloudflare-dns.com/dns-query#1.1.1.1`. The bootstrap IP is required. With DoH unset, the firewall uses TCP/UDP DNS. If custom DNS is off and Docker's embedded resolver is the only resolver, provide a VPN-reachable resolver in `data/firewall-dns.upstream` or configure DoH.
- SOCKS firewall mode requires a loopback listener. For LAN access, list approved RFC1918 or ULA CIDRs in `data/firewall-lan.allow`, one per line.
- The host and Docker daemon must be trusted. Workloads must run outside the gateway cgroup. Privileged removal of the firewall can leave a packet window before integrity monitoring detects it and closes admission.

</details>

### DNS protection

With preventive protection enabled, workload TCP/UDP DNS requests are redirected to local DNS listeners. The configured upstream path determines how requests leave the gateway.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/dns-protection-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/dns-protection.svg">
  <img alt="DNS protection" src="docs/images/dns-protection.svg" width="760">
</picture>
</p>

A listening local DNS service does not prove that the upstream responds. Test DNS from an admitted workload. DoH is optional; when it is unset, the configured TCP/UDP path must be reachable through the VPN.

## Kill switch and Smart Reconnect

The reactive kill switch monitors public IP and exits on exhausted probes or leaks beyond the configured tolerance. Disabling `ADGUARD_USE_KILL_SWITCH` selects the status supervisor. A firewall integrity failure still closes admission and terminates the gateway.

TUN startup requires a valid HTTP baseline even when DNS detection succeeds; DNS only cross-checks the result. If the baseline service stops responding, the kill switch drops the preference and re-discovers another working HTTP service in the same check instead of terminating. Every probe is still compared with the pre-VPN real IP, so a real leak is still detected. A passing healthcheck alone does not rule out a leak.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/leak-protection-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/leak-protection.svg">
  <img alt="Reactive versus preventive protection: monitoring responds after a failure, while intact preventive rules deny unauthorized direct egress before detection." src="docs/images/leak-protection.svg" width="760">
</picture>
</p>

The two mechanisms are complementary. The preventive policy must remain installed and valid; privileged removal can create an exposure window. The diagram is conceptual, not a measured timing guarantee.

| `ADGUARD_AUTO_RECONNECT` | Detected VPN service disconnect |
| --- | --- |
| `false` (default) | The gateway exits. Docker may restart it according to the Compose policy. |
| `true` | The monitor retries the configured location and may use `--fastest` on later attempts. The gateway exits when the budget runs out. With the preventive firewall, reconnect must restore policy and DNS before workloads are admitted. |

### Recovery flow

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/smart-reconnect-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/smart-reconnect.svg">
  <img alt="Smart Reconnect and Failover" src="docs/images/smart-reconnect.svg" width="760">
</picture>
</p>

Enable bounded recovery with `ADGUARD_AUTO_RECONNECT=true`. If preventive protection is enabled, quarantine precedes recovery; successful recovery restores policy and local DNS readiness. The default limit is 3 attempts, with a 5-second base backoff (see the [configuration reference](#configuration)). Leak and integrity failures do not trigger Smart Reconnect.

## Persistent Container Identity

Set `ADGUARD_PERSISTENT_IDENTITY=true` to keep the effective MAC of the gateway's primary interface across recreates. The wrapper stores it in `identity/mac` in the gateway's data mount and preserves it on auth reset. Upstream device authorization can still be requested.

The feature requires `NET_ADMIN`, the image's sudo configuration, and a separate data mount per gateway. If applying or verifying the MAC fails, startup exits with code `78` before OAuth. The default Docker bridge setup is the verified target.

<p align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/persistent-identity-dark.svg">
  <source media="(prefers-color-scheme: light)" srcset="docs/images/persistent-identity.svg">
  <img alt="Persistent container identity" src="docs/images/persistent-identity.svg" width="760">
</picture>
</p>

<details>
<summary>Verify or rotate the saved MAC</summary>

### Verified scope

Inside the gateway, compare the saved MAC with `ip link`. Docker's endpoint metadata in `docker inspect` can differ.

```bash
cat /home/appuser/.local/share/adguardvpn-cli/identity/mac
ip -br link show eth0   # link/ether should match the file
```

### Manual rotation

To deliberately rotate the in-namespace effective MAC (this may cause the upstream AdGuard server to require re-authentication), stop the service and remove the identity file from the persistence method you selected.

For the default `./data` bind mount:

```bash
docker compose stop adguard-vpn-cli
rm -f ./data/identity/mac
docker compose up -d
```

For the named-volume alternative:

```bash
docker compose stop adguard-vpn-cli
docker compose run --rm --no-deps --entrypoint rm adguard-vpn-cli \
    -f /home/appuser/.local/share/adguardvpn-cli/identity/mac
docker compose up -d
```

### Requirements and limits

- **Not supported** in `network_mode: host`, macvlan, Docker Desktop (without privileged Linux VM), or rootless Docker. The default `docker-compose.yml` is the only verified target.

</details>

## Configuration

Start with [`.env.example`](.env.example). Most deployments only need a mode and [server location](#location). See [Preventive firewall](#preventive-firewall) for the settings needed to admit shared-network workloads.

### Choosing the CLI version

One image can run different AdGuard VPN CLI versions. The version is selected at each container start, before login:

1. `ADGUARD_CLI_VERSION` set (for example `v1.8.3`): exactly that version. `ADGUARD_AUTO_UPDATE` is ignored, and the log says so.
2. `ADGUARD_AUTO_UPDATE=true`: the newest version on `ADGUARD_UPDATE_CHANNEL`.
3. Neither: the version built into the image. A CLI changed inside an existing container keeps running until the container is recreated.

After changing `.env`, run `docker compose up -d`. `docker restart` does not re-read `.env`. The startup log shows the running version, the image's base version and why it was selected. The image label `org.supersunho.adguardvpn-cli.base-version` records the version requested at build time.

| CLI version | Support level |
| --- | --- |
| `1.8.3`, `1.9.4` | Verified with live connections |
| Any other version from `1.6.24` | Accepted but not verified; one warning is logged. Settings the CLI does not support are skipped with a log line |
| Older than `1.6.24` | Refused; startup stops |

A pinned version that is already installed needs no download. Otherwise the container downloads the release's `install.sh`, checks it against the SHA256 digest published by GitHub, and installs into a staging directory before replacing the current CLI. The checksum covers only AdGuard's `install.sh`: that script then downloads the CLI package over HTTPS from AdGuard's GitHub releases, checks only that the archive can be read, and does not verify its checksum or signature. Recreating the container starts from the image again, so the pinned version is downloaded again. AdGuard's own update notice still appears on an older pinned version.

If a pinned version cannot be installed, startup stops with the reason and a remedy in the log. No other version is used, and the previous CLI is left in place. The container waits two minutes before exiting, so that `restart: unless-stopped` does not exhaust GitHub's API limit.

| Exit code | Reason |
| --- | --- |
| `1` | Invalid value, such as `latest` (use `ADGUARD_AUTO_UPDATE=true`) |
| `69` | The version does not exist upstream |
| `70` | The installer failed or installed a different version |
| `75` | Network problem or GitHub API limit |
| `76` | Installer digest missing or mismatched |
| `78` | Version below `1.6.24` (no waiting) |

A failed or interrupted auto-update logs a warning and restores the previous version. With the preventive firewall, downloads use the gateway's pre-connect access, so they leave directly rather than through the VPN.

### TUN routing mode migration

`ADGUARD_TUN_ROUTING_MODE` accepts `AUTO`, `SCRIPT`, or `NONE`. The AdGuard VPN CLI no longer recognises the older `TUN_ONLY` and `PROXY_ONLY` values: it rejects them and keeps its own default routing, so an `.env` that still carries one of them has effectively been running on `AUTO`.

The gateway does not refuse to start on those legacy values. It maps them to `AUTO`, logs a warning that names the old and the effective value, and continues — the mapping preserves the routing behavior such deployments already have. To complete the migration, set `ADGUARD_TUN_ROUTING_MODE=AUTO` (or `SCRIPT` when a custom route script owns routing, or `NONE` when nothing should change routes) in `.env` and recreate the gateway with `docker compose up -d`. The warning stops once the stored value is supported. Other unsupported values are still rejected before startup.

<details>
<summary>Full environment variable reference</summary>

| Variable | Description | Default | Allowed values |
| --- | --- | --- | --- |
| **Connection** | | | |
| `ADGUARD_CONNECTION_LOCATION` | VPN server location code | `JP` | e.g. `JP`, `US`, `SG`, `NL` |
| `ADGUARD_CONNECTION_TYPE` | VPN operating mode | `TUN` | `TUN` / `SOCKS` |
| `ADGUARD_PROTOCOL` | VPN protocol | `auto` | `auto` / `TCP` / `QUIC` |
| `ADGUARD_POST_QUANTUM` | Post-quantum encryption | `off` | `on` / `off` |
| `ADGUARD_TUN_ROUTING_MODE` | TUN routing mode | `AUTO` | `AUTO` / `SCRIPT` / `NONE` |
| `ADGUARD_BOUND_IF_OVERRIDE` | Override bound network interface (empty = auto) | _(empty)_ | Interface name or empty |
| **Authentication** | | | |
| `ADGUARD_AUTH_TIMEOUT` | Total OAuth retry budget in seconds per startup | `900` | Positive integer |
| `ADGUARD_AUTH_RESET_AFTER_FAILURES` | Failed login runs with an explicit authentication denial before clearing CLI authentication state | `3` | Positive integer |
| **SOCKS proxy** _(when `ADGUARD_CONNECTION_TYPE=SOCKS`)_ | | | |
| `ADGUARD_SOCKS5_USERNAME` | SOCKS5 proxy username (optional on localhost; set with a password before exposing the proxy) | _(empty)_ | String or empty |
| `ADGUARD_SOCKS5_PASSWORD` | SOCKS5 proxy password (optional on localhost; set with a username before exposing the proxy) | _(empty)_ | String or empty |
| `ADGUARD_SOCKS5_HOST` | SOCKS5 proxy host address | `127.0.0.1` | IPv4 address |
| `ADGUARD_SOCKS5_PORT` | SOCKS5 proxy port | `1080` | Port 1-65535 |
| **Kill switch** | | | |
| `ADGUARD_USE_KILL_SWITCH` | Enable kill-switch IP/leak monitoring; when false, use the status supervisor instead | `true` | `true` / `false` |
| `ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL` | Kill switch check interval in seconds | `8` | Positive integer |
| `ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL` | Kill switch check interval when `ADGUARD_CONNECTION_TYPE=SOCKS`; leave unset or empty to inherit `ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL` | _(empty)_ | Positive integer or empty |
| `ADGUARD_MAX_LEAK_TOLERANCE` | Number of leak detections before termination (0 = immediate) | `0` | Non-negative integer |
| `ADGUARD_LEAK_WARNING_ONLY` | Only warn on leaks, do not terminate | `false` | `true` / `false` |
| `ADGUARD_VPN_STARTUP_GRACE_SECONDS` | Status-supervisor startup grace period when the kill switch is disabled (ignored when it is enabled); includes CLI and HTTP probe time, `0` performs one immediate check and then checks every minute after the first success | `30` | Integer 0-600 |
| `ADGUARD_PREVENTIVE_FIREWALL` | Enable the preventive nftables firewall (default off; existing reactive kill-switch behavior is preserved) | `false` | `true` / `false` |
| `ADGUARD_FIREWALL_ENDPOINTS` | Additional trusted VPN endpoint addresses | _(empty)_ | Comma-separated IPv4/IPv6 addresses or empty |
| `ADGUARD_FIREWALL_DOH` | Optional preventive firewall DNS-over-HTTPS upstream | _(empty)_ | `https://host/path#bootstrap-IP` |
| `ADGUARD_AUTO_RECONNECT` | Enable bounded automatic reconnect on transient VPN failures (default off; leak and integrity failures never retry) | `false` | `true` / `false` |
| `ADGUARD_RECONNECT_MAX_ATTEMPTS` | Maximum reconnect attempts before the container fails closed | `3` | Integer 1-10 |
| `ADGUARD_RECONNECT_BACKOFF_SECONDS` | Base backoff in seconds between reconnect attempts (doubles each attempt, capped at 60) | `5` | Integer 1-60 |
| **IP detection** | | | |
| `ADGUARD_MAX_IP_DETECTION_RETRIES` | Maximum retry attempts for each kill-switch public-IP check | `3` | Positive integer |
| `ADGUARD_IP_DETECTION_RETRY_DELAY` | Delay in seconds between kill-switch public-IP retries | `10` | Positive integer |
| **Persistent identity** | | | |
| `ADGUARD_PERSISTENT_IDENTITY` | Persist and reapply the container primary-interface MAC across `docker compose up/down` (auth reset keeps the file; OAuth session is still cleared) | `false` | `true` / `false` |
| **DNS** | | | |
| `ADGUARD_USE_CUSTOM_DNS` | Use a custom DNS server instead of the system default | `true` | `true` / `false` |
| `ADGUARD_CUSTOM_DNS` | Custom DNS server address | `1.1.1.1` | IPv4 or hostname |
| `ADGUARD_SET_SYSTEM_DNS` | Allow AdGuard VPN to change the system DNS configuration | `false` | `true` / `false` |
| **Updates & telemetry** | | | |
| `ADGUARD_CLI_VERSION` | Exact AdGuard VPN CLI version to run. See [Choosing the CLI version](#choosing-the-cli-version) | _(empty)_ | `X.Y.Z` or `vX.Y.Z`, 1.6.24 or newer |
| `ADGUARD_AUTO_UPDATE` | Update AdGuard VPN CLI to the newest version at each start; ignored when `ADGUARD_CLI_VERSION` is set | `false` | `true` / `false` |
| `ADGUARD_UPDATE_CHANNEL` | Update channel used by `ADGUARD_AUTO_UPDATE`. The legacy value `dev` is treated as `nightly` | `release` | `release` / `beta` / `nightly` |
| `ADGUARD_SEND_REPORTS` | Send crash reports to AdGuard | `false` | `true` / `false` |
| `ADGUARD_TELEMETRY` | Send anonymous telemetry data | `false` | `true` / `false` |
| **Logging & UI** | | | |
| `ADGUARD_SHOW_HINTS` | Show CLI usage hints | `on` | `on` / `off` |
| `ADGUARD_SHOW_NOTIFICATIONS` | Show desktop notifications | `on` | `on` / `off` |
| `ADGUARD_SHOW_LOG` | Master switch for container log output (false = silent, except critical messages like OAuth URL) | `true` | `true` / `false` |
| `ADGUARD_SHOW_LOG_LEVEL` | Container log level filter (OAuth URL always shown) | `INFO` | `DEBUG` / `INFO` / `WARN` / `ERROR` |
| `ADGUARD_CLI_LOG_LEVEL` | Log level filter for forwarded AdGuard VPN CLI app.log. Empty inherits `ADGUARD_SHOW_LOG_LEVEL`; `DEBUG` also enables CLI debug logging | _(empty)_ | `DEBUG` / `INFO` / `WARN` / `ERROR` |
| `ADGUARD_SHOW_SUMMARY` | Show kill switch periodic summary in container logs | `true` | `true` / `false` |
| `ADGUARD_MAX_WAIT_TIME` | Maximum wait in seconds for kill-switch tunnel activation and, when `ADGUARD_SHOW_LOG=true`, the background log file wait; the tunnel deadline includes CLI checks, IP probes and polling delays, and monitoring starts without waiting for logs | `60` | Positive integer |
| **Build-time only** _(not honored at runtime)_ | | | |
| `PUID` | User ID for the container's app user (default avoids conflict with Ubuntu 24.04 built-in `ubuntu` user at 1000) | `1001` | Positive integer (build arg) |
| `PGID` | Group ID for the container's app user | `1001` | Positive integer (build arg) |

</details>

For remote SOCKS access with the preventive firewall disabled, configure proxy credentials and host firewall rules before changing the localhost binding. Preventive SOCKS firewall mode requires the loopback listener. `0.0.0.0` is a bind address. Use the OAuth browser flow for authentication.

### Keep kill switch updates visible in Docker logs

With the kill switch enabled, use these settings in `.env` to keep its heartbeat and summary visible while hiding repetitive CLI `INFO` messages.

```dotenv
ADGUARD_SHOW_LOG=true
ADGUARD_SHOW_LOG_LEVEL=INFO
ADGUARD_CLI_LOG_LEVEL=WARN
ADGUARD_SHOW_SUMMARY=true
```

Run `docker compose up -d` to apply the changes, then `docker compose logs -f` to follow the output. Expect a heartbeat on the first check and every fourth check, plus a summary every 20 checks. CLI warnings and errors are forwarded at the configured CLI level, except the one harmless IPv6 error noted below. The CLI can still write `INFO` records to `app.log`.

- **Wrapper logs** use `ADGUARD_SHOW_LOG_LEVEL`. Leave `ADGUARD_CLI_LOG_LEVEL` empty or unset to use the same level for the CLI.
- **CLI debug logging** turns on when the explicit or inherited CLI level is `DEBUG`. Docker then receives the unfiltered `app.log` stream when forwarding is enabled. All other levels turn CLI debug logging off.
- **Quiet mode** (`ADGUARD_SHOW_LOG=false`) suppresses regular wrapper messages and stops forwarding `app.log`. The CLI debug setting still applies. OAuth instructions and other `log_force` messages remain visible.

Multi-line CLI records inherit their header's level, so an `ERROR` body stays visible. The filter also shows unrecognized timestamped headers to avoid hiding errors. It recognizes date-like prefixes (`DD.MM.YYYY`, `YYYY-MM-DD`, `YYYY/MM/DD`, `DD-MM-YYYY`), month-name timestamps (`Dec 13 05:00:00`) and 10–13 digit epoch timestamps (optionally fractional, followed by whitespace or `[`), including headers with leading whitespace or ANSI CSI sequences.

By default the filter hides this one harmless IPv6 "Network unreachable (101)" connection error: a `UDP_SOCKET` `udp_socket_create_inner` `ERROR` for an `http3-conn-<n>` tag and a global unicast IPv6 destination whose message ends in `Failed to set socket destination: Network unreachable (101)`. It appears when the CLI tries an IPv6 endpoint on a network without IPv6 and the VPN keeps working. Other CLI messages, including other errors, IPv4 and non-global IPv6 destinations, other errno values, connection tags and components, are shown according to the configured CLI level. Set `ADGUARD_CLI_LOG_LEVEL=DEBUG` to show this message again along with CLI debug logs.

## Location

Set `ADGUARD_CONNECTION_LOCATION` to a location such as `JP` or `TOKYO`. After browser approval, list available locations from the running CLI:

```bash
docker compose exec adguard-vpn-cli adguardvpn-cli list-locations
```

## UAT and platform status

[`v2.1.1`](https://github.com/supersunho/docker-adguardvpn-cli/releases/tag/v2.1.1) was promoted from `v2.1.1-beta.3` and includes AdGuard VPN CLI `v1.8.3`. Docker Hub and GHCR publish images for `linux/amd64`, `linux/arm64`, and `linux/arm/v7`. The release notes include the full changelog, upgrade instructions, and platform digests.

### Release process (CI/CD)

Every published image must use the newest official stable AdGuard VPN CLI release as its base version, and the release notes state that base version; users can select another version with `ADGUARD_CLI_VERSION`. Both workflows verify the base version against upstream's latest stable release before building, pushing, or promoting, and block unknown, pre-release, or newer-than-latest unverified versions. The only exception is the optional `outdated_cli_reason` workflow input: a non-empty reason permits an older stable base only after the API confirms that its tag is a published, non-prerelease upstream release; the reason is printed in the job log and included in the release notes. Before anything is built, the `prepare` job checks GHCR and Docker Hub anonymously for the manifest tag and every per-architecture tag (`-amd64`, `-arm64`, `-armv7`) of the requested `build_version`; if any exists and `force_rebuild` is false, the run fails before building and tells you to use a new `build_version` or set `force_rebuild=true`. Registry check errors fail closed, and runs share one fixed concurrency group with cancellation disabled so a second run waits and then meets the prepare preflight. Rerunning failed jobs reuses the successful `prepare` result and rebuilds only the failed architectures, but only while the digest artifacts are kept (1 day); after that, use `force_rebuild=true` or a new `build_version`. Promotion resolves the candidate digest once in both registries (which must agree), requires the `org.supersunho.adguardvpn-cli.base-version` label on every platform (`linux/amd64`, `linux/arm64`, `linux/arm/v7`) at that digest to agree with the pre-release notes, and promotes exactly that digest, failing if the tag moved since the gate. Both workflows also verify the generated release notes contain the anchored `AdGuard VPN CLI Source Version` metadata line matching the approved base version and, when an exception applies, the exact exception line with the approved version and escaped reason before creating a release or promoting images.

1. **Build and verify pre-releases on `beta`.** Run **AdGuard VPN CLI Builder** (`docker-multiarch.yml`) from `beta` with a prerelease `build_version` (for example `2.1.2-beta.1`). Pre-release publishing is inferred from the `-` suffix automatically (`prerelease` input is optional), `latest` image tags are suppressed, and notes are generated from the previous prerelease on the same version line (or the previous stable for `beta.1`).
2. **Optional curated summary and upgrade notes.** Commit `packaging/release-notes/<MAJOR.MINOR.PATCH>.md` (for example `2.1.2.md`) on `beta` for highlights and migration notes; `${RELEASE_TAG}` and `${PREV_TAG}` inside it are substituted. Without this file, release notes still generate automatically from Conventional Commits and `BREAKING CHANGE:` footers. Exact prerelease summaries can be added as `packaging/release-notes/v<version>.md`.
3. **Merge `beta` into `main` before promoting.** Stable promotion verifies that `origin/main` already contains the pre-release commit so GitHub's default-branch README and release links never lag behind. Never run promotion from a temporary branch — dispatch **Promote Release to Stable** (`promote-release.yml`) from `main` or `beta`.
4. **Run Promote Release to Stable.** Provide `existing_tag` (e.g. `v2.1.2-beta.3`) and `promote_to` (e.g. `v2.1.2`). CI verifies the pre-release and its three digest assets, generates cumulative notes from the previous stable release (including all beta changes) through the shared `packaging/release/release-notes.sh`, retags the verified pre-release image digest (no rebuild) to `2.1.2` and `latest` on Docker Hub and GHCR, and publishes the GitHub Release from a verified draft with its digest assets attached.

## Troubleshooting

Start with `docker compose logs adguard-vpn-cli`.

| Symptom | What to check |
| --- | --- |
| OAuth link expired | Open the newest link in the logs. The wrapper reuses the same link while its device code is valid and shows a new one after it expires or is rejected. Keep the same data mount across attempts. [Authentication Setup](#authentication-setup) |
| Data directory is unwritable | For the default bind mount, run `sudo chown -R 1001:1001 ./data`. Use your custom UID/GID if you rebuilt the image. |
| Gateway keeps restarting | Check browser approval, configuration errors, startup network access, and TUN device permissions. |
| Kill switch exits | Check the logs for service loss, exhausted IP probes, a detected leak, or firewall integrity failure. On slow links, review the probe interval and retry settings. |
| SOCKS proxy is unreachable | Check `ADGUARD_CONNECTION_TYPE=SOCKS` and the listener address. The default `127.0.0.1:1080` is container-local. |

### Updating

To pull the image selected in Compose and recreate the gateway if the image changed:

```bash
docker compose pull && docker compose up -d
```

For a preventive firewall deployment, stop dependent workloads first and use the same Compose override for the update. Refresh the workload's namespace reference and run host admission after the new gateway is ready. Keep the existing data mount.

### Verifying VPN Protection

Compare the gateway's VPN egress IP with the direct host IP. For applications in a shared network namespace, repeat the applicable check from the workload.

```bash
# TUN using the default AUTO routing mode
docker compose exec adguard-vpn-cli curl -4 --noproxy '*' -fsS https://checkip.amazonaws.com

# SOCKS using the default loopback port
docker compose exec adguard-vpn-cli curl -4 --noproxy '' -fsS \
    --proxy socks5h://127.0.0.1:1080 https://checkip.amazonaws.com
```

For authenticated SOCKS, use a credential-aware client. From an admitted workload, check direct egress, DNS, and reconnect.

<!-- SECURITY CONSIDERATIONS -->

## Security Considerations

- **Gateway privileges.** The image grants `appuser` `NOPASSWD:ALL` for container setup and firewall administration. Keep applications in separate containers.
- **Published ports.** Compose publishes no ports. The SOCKS5 listener binds to the gateway's loopback (`127.0.0.1:1080`) only, so it answers a workload that shares the gateway's network namespace (`--network container:<gateway>`), not a host connection: a Docker port publish forwards to the container's bridge address, which a loopback listener never accepts. Host access is opt-in — set `ADGUARD_SOCKS5_HOST` to a non-loopback address, set `ADGUARD_SOCKS5_USERNAME` and `ADGUARD_SOCKS5_PASSWORD` (the CLI requires credentials off localhost), publish the port, and restrict it with a firewall rule. There is no internal API/DNS listener on `6089`; the image never binds that port.
- **Image builds.** The Dockerfile verifies the installer against the upstream GitHub release asset digest and logs the installed binary's SHA-256. Keep `.dockerignore` in place to exclude local environment files from the build context.

[Report a bug](https://github.com/supersunho/docker-adguardvpn-cli/issues/new?labels=bug&template=bug-report---.md) · [Request a feature](https://github.com/supersunho/docker-adguardvpn-cli/issues/new?labels=enhancement&template=feature-request---.md)

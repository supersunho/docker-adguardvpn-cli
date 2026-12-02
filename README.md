<a id="readme-top"></a>

[![Forks][forks-shield]][forks-url]
[![Stargazers][stars-shield]][stars-url]

<div align="center">

<h3 align="center">Docker-AdguardVPN-CLI</h3>

  <p align="center">
    <a href="https://github.com/AdguardTeam/AdGuardVPNCLI">AdGuard VPN CLI</a> within a Docker container
    <br />
    <!-- <a href="https://github.com/github_username/repo_name">View Demo</a>
    &middot; -->
    <a href="https://github.com/supersunho/docker-adguardvpn-cli/issues/new?labels=bug&template=bug-report---.md">Report Bug</a>
    &middot;
    <a href="https://github.com/supersunho/docker-adguardvpn-cli/issues/new?labels=enhancement&template=feature-request---.md">Request Feature</a>
  </p>
</div>


## About The Project

Docker image for AdGuard VPN CLI with device-code OAuth, TUN and SOCKS5 modes, a reactive kill switch, and optional preventive firewall and automatic reconnect. Designed for:

- **Containerized VPN routing**: Route shared-namespace containers (e.g., qBittorrent) through the TUN tunnel, or configure SOCKS-aware applications to use the SOCKS5 listener explicitly.
- **Headless VPN operations** — Complete device-code OAuth in a browser when the CLI requests it, including after a restart if the session cannot be reused.
- **Leak protection** — Use the reactive kill switch to monitor VPN egress. Enable the preventive firewall to enforce an outbound policy for workloads in the shared network namespace.
- **Recovery** — Enable Smart Reconnect for bounded recovery from a detected VPN service disconnect. Compose restart policy can restart an exited gateway independently.


<!-- ARCHITECTURE -->

## Architecture

`docker-entrypoint.sh` starts as PID 1, then runs either the reactive kill switch or the status supervisor. The preventive firewall and Smart Reconnect are independent opt-ins.

```text
docker-entrypoint.sh (PID 1)
    ├── config_bootstrap()              Load, normalize, and validate env vars
    ├── data + optional identity setup  Before network, OAuth, or VPN side effects
    ├── preventive firewall enabled   Install bootstrap quarantine and close admission
    ├── pre-VPN IP baseline (kill switch enabled)
    │   ├── TUN: get_public_ip()        DNS + HTTP discovery
    │   └── SOCKS: get_public_ip_direct() HTTP discovery without the proxy
    ├── init.sh                         OAuth → CLI config → VPN connect
    ├── preventive firewall enabled   Refresh endpoints → start DNS listeners → publish readiness
    ├── runtime monitor                Kill switch or status supervisor, with firewall integrity checks
    └── transient service disconnect  Exit, or attempt Smart Reconnect if enabled
        └── firewall enabled           Close admission → quarantine → reconnect → refresh policy and DNS → restore readiness
```

Key data flows:

- **Auth** — [Authentication Setup](#authentication-setup) covers browser approval, retries, and the settings preserved during auth reset.
- **Kill switch**: When enabled, records the real IP before VPN startup, waits for the tunnel, then checks the current IP over HTTP. The default interval is 8 seconds, the SOCKS interval can be overridden separately, and STANDBY/LEAK_WARNING checks use a faster interval.
- **SOCKS mode**: `adguardvpn-cli` exposes a SOCKS5 listener (port 1080 by default). The pre-VPN baseline uses direct HTTP; after connection, kill-switch checks and the SOCKS healthcheck probe egress through the listener.
- **TUN mode**: `adguardvpn-cli` creates a TUN interface and needs `NET_ADMIN` plus `/dev/net/tun`. Routing behavior is controlled by `ADGUARD_TUN_ROUTING_MODE`.

### Kill switch and Smart Reconnect

| Runtime setting | Detected VPN service disconnect |
| --- | --- |
| `ADGUARD_AUTO_RECONNECT=false` (default) | The kill switch or status supervisor exits on detected service loss. Docker may restart the gateway according to its restart policy. |
| `ADGUARD_AUTO_RECONNECT=true` | The active monitor attempts bounded recovery in the same container. It tries the configured location first and can use the CLI's `--fastest` selector on later attempts. The container exits if recovery fails. With the preventive firewall enabled, policy and DNS must be restored before admission reopens. |

`ADGUARD_USE_KILL_SWITCH` controls reactive IP and leak monitoring. Disabling it selects the status supervisor. IP detection failures that exhaust their retries and firewall integrity failures terminate the gateway. Detected leaks follow the configured tolerance and warning policy. Smart Reconnect handles transient service loss and leaves these failure policies in effect.

<!-- GETTING STARTED -->

## Getting Started

The repository's default `docker-compose.yml` uses a bind mount from `./data` on the host to `/home/appuser/.local/share/adguardvpn-cli` in the container. Because the published image runs as UID/GID `1001:1001`, prepare that host directory before the first start:

```bash
mkdir -p data
sudo chown -R 1001:1001 data
cp .env.example .env
docker compose config --quiet
docker compose up -d
```

> [!IMPORTANT]
> The published Docker image uses a fixed UID/GID of `1001:1001` for the `appuser`. Changing `PUID` and `PGID` in `.env` does **not** remap the runtime user. These are build-time arguments only — use them only when building a custom image. If the `data` directory is not writable, the container will exit immediately with a `chown` hint.

The repository Compose file uses `supersunho/adguardvpn-cli:latest`. For reproducible deployments, pin the `image` to a published version tag (for example, `2.1.0-beta.3`). Pre-release builds use their version tag and do not move `latest`.

Published releases include multi-architecture manifests for Linux `amd64`, `arm64`, and `arm/v7`:

- Docker Hub: `supersunho/adguardvpn-cli:<tag>`
- GitHub Container Registry: `ghcr.io/supersunho/docker-adguardvpn-cli:<tag>`

### UAT and platform status

**WAITING_FOR_UAT. Production release is on hold.** Use the isolated ARM64 candidate for user acceptance testing. [User Acceptance Guide](USER-ACCEPTANCE-GUIDE.md)

| Platform | Clean candidate build | Runtime evidence |
| --- | --- | --- |
| `linux/arm64` | Passed | The clean candidate passed startup, firewall bootstrap and pre-auth admission smoke. The previous accepted candidate passed live TUN and SOCKS IPv4/IPv6 egress and direct-egress denial, DoH, TUN automatic reconnect, and gateway lifecycle admission checks. |
| `linux/amd64` | Passed on Docker Desktop | Native preventive firewall passed on an x86_64 host (cgroup v2, `/dev/net/tun`): preflight, gateway allow, workload direct-egress denial and pre-auth admission `70`. |
| `linux/arm/v7` | Passed under QEMU on an x86_64 builder; real device NOT_RUN | Gateway communication, workload denial and TUN payload receipt passed. Actual TUN TCP/DoH transfer failed in the QEMU guest (SLIRP and local listeners also failed), so ARMv7 real-device verification remains NOT_RUN. |

Restart or recreate requires browser device authorization; pre-auth admission returns `70`. Live SOCKS automatic reconnect and Smart Failover passed on ARM64. **Production release remains on hold** pending final release approval; ARMv7 real-device verification is a separate follow-up.

### Persistence Options

Authentication state, IP detection state, and the optional persistent identity are all stored at `/home/appuser/.local/share/adguardvpn-cli` inside the container. Choose one persistence method and keep it mounted across container recreation:

| Method | Compose mapping | Host setup | Best for |
| --- | --- | --- | --- |
| Bind mount (repository default) | `./data:/home/appuser/.local/share/adguardvpn-cli` | Create `./data` and set ownership to `1001:1001` | Direct host access, backup, and inspection |
| Docker named volume | `adguard-auth:/home/appuser/.local/share/adguardvpn-cli` | No host directory or manual `chown` normally required | Docker-managed storage and a shorter initial setup |

To use a named volume instead of the default bind mount, replace the service's `volumes` entry and declare the volume at the end of the Compose file:

```yaml
services:
    adguard-vpn-cli:
        volumes:
            - adguard-auth:/home/appuser/.local/share/adguardvpn-cli

volumes:
    adguard-auth:
```

With this alternative, the first-start commands are simply:

```bash
cp .env.example .env
docker compose config --quiet
docker compose up -d
```

> [!NOTE]
> `docker compose down -v` deletes named volumes declared by the Compose project. It does not delete the host files in a bind-mounted `./data` directory.

### Authentication Setup

> [!IMPORTANT]
> AdGuard VPN CLI uses web-based authentication (OAuth device code flow). You need to perform an initial authentication via browser before the VPN can connect.

1. **First-time Setup**:
    - Start the main container: `docker compose up -d`
    - Check the logs to find the authentication link: `docker logs adguard-vpn-cli`
    - The log will display a message like:
        ```
        OPEN THIS LINK IN YOUR BROWSER:
            https://auth.adguard.io/device_code?user_code=XXXX-XXXX
            Enter the code above to authenticate: XXXX-XXXX
        ```
    - Open the link in your browser and complete authentication
    - Wait a moment for the process to continue automatically
    - **Note**: If Two-Factor Authentication (2FA) is enabled on your account, you may experience issues with this login process.

2. **Persist Authentication**: Keep either the default bind mount or the named-volume alternative from [Persistence Options](#persistence-options). Do not switch or remove the mounted storage unless you intend to authenticate again.

3. **Subsequent Starts**: Keep the same mounted storage when restarting or recreating the container. If the CLI prints a new device authorization link, complete that browser flow before starting dependent workloads.

`ADGUARD_AUTH_TIMEOUT` sets the total OAuth retry budget for one startup, defaulting to 900 seconds. Individual attempts have a shorter wrapper window, normally up to 180 seconds or the remaining budget, and the CLI or service may expire a device code earlier. Use the newest link in the logs. When a failed attempt issued a code, the wrapper clears the CLI configuration file that holds it before retrying. An attempt that failed before issuing a code retries without that cleanup. After login the wrapper reapplies CLI settings managed through its environment variables.

Each failed login run counts once toward `ADGUARD_AUTH_RESET_AFTER_FAILURES` (default 3). At that threshold the wrapper clears CLI authentication state and its failure counter. It preserves the mounted data directory, firewall settings such as `firewall-dns.upstream` and `firewall-lan.allow`, IP detection settings, and the identity file when persistent identity is enabled.

<!-- USAGE EXAMPLES -->

## How to use

The following is an optional qBittorrent sidecar example. The repository's default Compose file starts only `adguard-vpn-cli`; add the sidecar and its shared-namespace port mappings only when you need them.

This qBittorrent example uses the default deployment. For the preventive firewall, follow the separate workload requirements and admission procedure below.

AdguardVPN-CLI + qBittorrent

```yml
services:
    adguard-vpn-cli:
        image: supersunho/adguardvpn-cli:latest
        restart: unless-stopped
        container_name: adguard-vpn-cli
        env_file: .env
        volumes:
            - ./data:/home/appuser/.local/share/adguardvpn-cli
        healthcheck:
            test: ["CMD", "/opt/adguardvpn_cli/scripts/healthcheck.sh"]
            interval: 1m
            timeout: 15s
            retries: 5
            start_period: 5m
        cap_add:
            - NET_ADMIN
        devices:
            - /dev/net/tun
        ports:
            - "127.0.0.1:1080:1080"
            - "127.0.0.1:6089:6089"
            - "6881:6881"
            - "6881:6881/udp"
        deploy:
            resources:
                limits:
                    memory: 512M
                    cpus: "1.0"
    qbittorrent:
        image: linuxserver/qbittorrent:latest
        container_name: qbittorrent
        environment:
            - PUID=0
            - PGID=0
            - TZ=Asia/Seoul
        volumes:
            - ./config:/config
            - ./downloads:/downloads
        devices:
            - /dev/fuse:/dev/fuse:rwm
        cap_add:
            - SYS_ADMIN
        depends_on:
            - adguard-vpn-cli
        network_mode: service:adguard-vpn-cli
```

This example follows the repository default and uses the `./data` bind mount. Complete the [Getting Started](#getting-started) directory setup first. If you prefer Docker-managed storage, use the named-volume mapping described in [Persistence Options](#persistence-options) instead.

> A sidecar with `network_mode: service:adguard-vpn-cli` automatically shares the VPN container's network namespace, including its effective MAC. This is a Docker networking guarantee, not an identity-feature contract — see [Verified scope](#verified-scope) below.

In SOCKS mode, sharing the network namespace does not force application traffic through the proxy. Configure qBittorrent (or another client) to use the listener at `127.0.0.1:1080`; TUN mode is the transparent-routing option.

### Healthcheck behavior

Compose runs `/opt/adguardvpn_cli/scripts/healthcheck.sh` every minute, with a five-minute startup period. The check is mode-aware:

- **TUN, preventive firewall off** — `adguardvpn-cli status` must report `Connected`.
- **SOCKS, preventive firewall off** — The configured TCP listener must be present and a public-IP request must succeed through the proxy.
- **Preventive firewall on** — The healthcheck verifies live firewall readiness and the local DNS listeners. Check actual VPN egress and DNS replies separately from the workload.

The runtime monitor handles service disconnects, IP detection failures, and firewall integrity failures independently of the Compose healthcheck. See [Kill switch and Smart Reconnect](#kill-switch-and-smart-reconnect) for the resulting behavior.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Prerequisites

Use Docker Engine with the Compose v2 plugin. TUN mode requires `/dev/net/tun` and `NET_ADMIN`. SOCKS mode can omit the TUN device. Enabling the preventive firewall or persistent identity still requires `NET_ADMIN`.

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
| `ADGUARD_AUTH_RESET_AFTER_FAILURES` | Consecutive failed login runs before clearing CLI authentication state | `3` | Positive integer |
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
| `ADGUARD_VPN_STARTUP_GRACE_SECONDS` | Status-supervisor grace period when the kill switch is disabled (ignored when it is enabled) | `30` | Integer 0-600 |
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
| `ADGUARD_AUTO_UPDATE` | Automatically update AdGuard VPN CLI on startup | `false` | `true` / `false` |
| `ADGUARD_UPDATE_CHANNEL` | Update channel | `release` | `release` / `beta` / `dev` |
| `ADGUARD_SEND_REPORTS` | Send crash reports to AdGuard | `false` | `true` / `false` |
| `ADGUARD_TELEMETRY` | Send anonymous telemetry data | `false` | `true` / `false` |
| **Logging & UI** | | | |
| `ADGUARD_SHOW_HINTS` | Show CLI usage hints | `on` | `on` / `off` |
| `ADGUARD_SHOW_NOTIFICATIONS` | Show desktop notifications | `on` | `on` / `off` |
| `ADGUARD_SHOW_LOG` | Master switch for container log output (false = silent, except critical messages like OAuth URL) | `true` | `true` / `false` |
| `ADGUARD_SHOW_LOG_LEVEL` | Container log level filter | `INFO` | `DEBUG` / `INFO` / `WARN` / `ERROR` |
| `ADGUARD_SHOW_SUMMARY` | Show kill switch periodic summary in container logs | `true` | `true` / `false` |
| `ADGUARD_MAX_WAIT_TIME` | Maximum wait time in seconds for the AdGuard VPN log file and, when enabled, kill-switch tunnel activation | `60` | Positive integer |
| **Build-time only** _(not honored at runtime)_ | | | |
| `PUID` | User ID for the container's app user (default avoids conflict with Ubuntu 24.04 built-in `ubuntu` user at 1000) | `1001` | Positive integer (build arg) |
| `PGID` | Group ID for the container's app user | `1001` | Positive integer (build arg) |

> [!IMPORTANT]
>
> - **SOCKS bind safety**: For non-localhost `ADGUARD_SOCKS5_HOST`, set `ADGUARD_SOCKS5_USERNAME` and `ADGUARD_SOCKS5_PASSWORD` to protect the proxy. `0.0.0.0` listens on all container interfaces — it is a bind address, not a destination. Change the host-side port publishing only when remote access is required, and configure authentication plus firewall rules first.
> - **Deprecated auth variables**: `ADGUARD_USERNAME` and `ADGUARD_PASSWORD` are no longer used for authentication since version 1.5.10. Use the web-based OAuth device code flow instead.
> - **`ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL`**: A very short check interval is not recommended.
> - **`ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL`**: Leave it unset or empty to inherit the global interval. A non-empty invalid value fails configuration validation at startup.
> - **`ADGUARD_MAX_WAIT_TIME`**: This value limits the wait for the AdGuard VPN log file after connection and, when the kill switch is enabled, tunnel activation.
> - **`ADGUARD_VPN_STARTUP_GRACE_SECONDS`**: Default 30. Set to `0` to restore the legacy immediate-check semantics. Bounded to 0-600.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

## Preventive firewall

The preventive firewall is off by default. To enable it, set `ADGUARD_PREVENTIVE_FIREWALL=true` in `.env` and save this Compose override as `compose.firewall.yml`:

```yaml
services:
    adguard-vpn-cli:
        cgroup: host
```

Start the gateway with `docker compose -f docker-compose.yml -f compose.firewall.yml up -d`. With `docker run`, use `--cgroupns host`. The Linux Docker host needs cgroup v2 and a kernel that accepts the nftables `socket cgroupv2` expression. The gateway needs `NET_ADMIN`. TUN also needs `/dev/net/tun`. The image's `appuser` invokes root nftables operations through the bundled sudo configuration.

Keep workloads in separate sibling cgroups that share the gateway's network namespace. The policy trusts the gateway cgroup and approved endpoint tuples. It prefers sockets attributed to the AdGuard CLI and falls back to sockets in the exact gateway cgroup, so keep application processes outside that cgroup. Private cgroup namespaces that expose only `/`, host networking, workloads with network administration privileges, and deployments that bypass host admission are outside the supported contract. The host operator and Docker daemon must be trusted.

Create each workload stopped with `--network container:adguard-vpn-cli`, `--restart=no`, and without `NET_ADMIN` or privileged mode. Start it from the Docker host with `bash scripts/admit-workload.sh adguard-vpn-cli <workload>`. Stop workloads before restarting the gateway, wait for its readiness, then run admission again. A restart may require browser device authorization. When recreating the gateway, recreate each stopped workload with the replacement gateway's network namespace and admit it after readiness. Keep independent workload restart and orchestration auto-start disabled. The integrity monitor detects a missing or changed ruleset and invalidates readiness. A privileged deletion can leave a packet window before detection or recovery.

SOCKS firewall mode requires a loopback listener and uses the configured port. To allow direct LAN access, list approved RFC1918 or ULA CIDRs in `data/firewall-lan.allow`, one per line. An absent file grants no LAN exception.

Set `ADGUARD_FIREWALL_DOH='https://cloudflare-dns.com/dns-query#1.1.1.1'` to use DNS-over-HTTPS for the preventive firewall proxy. The IP is required to reach the resolver without a DNS lookup. TUN binds HTTPS to the tunnel, and SOCKS uses the local SOCKS5 proxy. An empty setting selects TCP/UDP DNS. With custom DNS disabled and Docker embedded DNS as the only resolver, provide a VPN-reachable resolver in `data/firewall-dns.upstream` or configure DoH. Admission checks live local DNS listeners and firewall state. Verify a successful DNS answer from an admitted workload before treating DNS-dependent service as ready.

The CLI supports routing modes `AUTO`, `SCRIPT`, and `NONE`. Choose the mode appropriate to your route management when migrating older settings. The wrapper reports unsupported values before connecting.

## Location

Please check the location and add the city, country or ISO code to `ADGUARD_CONNECTION_LOCATION`

| ISO | Country        | City           |
| :-- | :------------- | :------------- |
| AE  | UAE            | Dubai          |
| AR  | Argentina      | Buenos Aires   |
| AT  | Austria        | Vienna         |
| AU  | Australia      | Sydney         |
| BE  | Belgium        | Brussels       |
| BG  | Bulgaria       | Sofia          |
| BR  | Brazil         | São Paulo      |
| CA  | Canada         | Vancouver      |
| CA  | Canada         | Montreal       |
| CA  | Canada         | Toronto        |
| CH  | Switzerland    | Zurich         |
| CL  | Chile          | Santiago       |
| CN  | China          | Shanghai       |
| CO  | Colombia       | Bogota         |
| CY  | Cyprus         | Nicosia        |
| CZ  | Czechia        | Prague         |
| DE  | Germany        | Berlin         |
| DE  | Germany        | Frankfurt      |
| DK  | Denmark        | Copenhagen     |
| EE  | Estonia        | Tallinn        |
| EG  | Egypt          | Cairo          |
| ES  | Spain          | Barcelona      |
| ES  | Spain          | Madrid         |
| FI  | Finland        | Helsinki       |
| FR  | France         | Paris          |
| FR  | France         | Marseille      |
| GB  | United Kingdom | Manchester     |
| GB  | United Kingdom | London         |
| GR  | Greece         | Athens         |
| HK  | Hong Kong      | Hong Kong      |
| HR  | Croatia        | Zagreb         |
| HU  | Hungary        | Budapest       |
| ID  | Indonesia      | Jakarta        |
| IE  | Ireland        | Dublin         |
| IL  | Israel         | Tel Aviv       |
| IN  | India          | Mumbai         |
| IR  | Iran           | Tehran         |
| IS  | Iceland        | Reykjavik      |
| IT  | Italy          | Rome           |
| IT  | Italy          | Milan          |
| IT  | Italy          | Palermo        |
| JP  | Japan          | Tokyo          |
| KH  | Cambodia       | Phnom Penh     |
| KR  | South Korea    | Seoul          |
| KZ  | Kazakhstan     | Astana         |
| LT  | Lithuania      | Vilnius        |
| LU  | Luxembourg     | Luxembourg     |
| LV  | Latvia         | Riga           |
| MD  | Moldova        | Chișinău       |
| MX  | Mexico         | Mexico City    |
| NG  | Nigeria        | Lagos          |
| NL  | Netherlands    | Amsterdam      |
| NO  | Norway         | Oslo           |
| NP  | Nepal          | Kathmandu      |
| NZ  | New Zealand    | Auckland       |
| PE  | Peru           | Lima           |
| PH  | Philippines    | Manila         |
| PL  | Poland         | Warsaw         |
| PT  | Portugal       | Lisbon         |
| RO  | Romania        | Bucharest      |
| RS  | Serbia         | Belgrade       |
| RU  | Russia         | Moscow         |
| SE  | Sweden         | Stockholm      |
| SG  | Singapore      | Singapore      |
| SK  | Slovakia       | Bratislava     |
| TH  | Thailand       | Bangkok        |
| TR  | Turkey         | Istanbul       |
| TW  | Taiwan         | Taipei         |
| UA  | Ukraine        | Kyiv           |
| US  | United States  | Seattle        |
| US  | United States  | Silicon Valley |
| US  | United States  | Phoenix        |
| US  | United States  | Las Vegas      |
| US  | United States  | Denver         |
| US  | United States  | Dallas         |
| US  | United States  | Los Angeles    |
| US  | United States  | Atlanta        |
| US  | United States  | New York       |
| US  | United States  | Miami          |
| US  | United States  | Boston         |
| US  | United States  | Chicago        |
| VN  | Vietnam        | Hanoi          |
| ZA  | South Africa   | Johannesburg   |

<p align="right">(<a href="#readme-top">back to top</a>)</p>

<!-- PERSISTENT IDENTITY -->

## Persistent Container Identity

`ADGUARD_PERSISTENT_IDENTITY` is an opt-in feature that reapplies the container's in-namespace primary-interface effective MAC across `docker compose up/down`. Without it, the interface MAC that Docker assigns at container creation can rotate on every recreate, which AdGuard's server-side fingerprinting may detect and require a browser re-authentication. Note that this only addresses the in-namespace MAC — Docker's per-endpoint MAC metadata (visible via `docker inspect`) is set at container creation and is not part of the guarantee; see [Verified scope](#verified-scope) below.

### Enabling

Add to `.env`:

```dotenv
ADGUARD_PERSISTENT_IDENTITY=true
```

Behavior:

- On first boot, the entrypoint generates a locally administered unicast MAC from `/dev/urandom`, writes it to `<DATA_DIR>/identity/mac` (mode 0600 inside a 0700 directory), and applies it to the default-route interface via `sudo -n ip link set`.
- On every subsequent boot, the entrypoint re-reads the file, applies the stored MAC, and verifies the post-apply effective MAC matches. A mismatch or `ip link set` failure is **fail-closed** with exit 78 before any OAuth/CLI side effect.
- If a previous AdGuard session (`active/`, `cli-home/`, OAuth data) is already present in the data volume, the current interface MAC is reused (smart-reuse). This prevents the first opt-in rotation but **does not guarantee** that the previous container's MAC or the OAuth session's server-side identity is preserved — the upstream AdGuard server may still treat the new install as a new device.
- Auth-reset (`_reset_auth_data`) clears OAuth/CLI state but preserves `<DATA_DIR>/identity/`, so the MAC survives an auth failure. Browser re-authentication is still required.

### Verifying

Inside the running container:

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

- Requires the image's `appuser ALL=(root) NOPASSWD: ALL` rule (installed by the Dockerfile) and `NET_ADMIN` capability (default in `docker-compose.yml`).
- Hardened SOCKS deployments that drop `NET_ADMIN` will fail closed (exit 78) when this option is enabled. Plain SOCKS without `NET_ADMIN` continues to work, but only with `ADGUARD_PERSISTENT_IDENTITY=false`.
- Each VPN container must have its **own** bind directory or named volume. Multiple containers sharing the same persistence storage will collide on the same identity file and the same first-boot write race; that configuration is not supported.
- `network_mode: service:adguard-vpn-cli` (the qBittorrent-in-shared-namespace pattern in `How to use`) automatically inherits the VPN container's MAC — no extra configuration needed.
- **Not supported** in `network_mode: host`, macvlan, Docker Desktop (without privileged Linux VM), or rootless Docker. The default `docker-compose.yml` is the only verified target.

### Verified scope

The guarantee covers the container's **network namespace effective MAC** (`ip link show <iface>`). Docker's per-endpoint MAC metadata (`docker inspect`) may diverge and is not part of the contract — always compare the in-namespace `ip link` value to `/home/appuser/.local/share/adguardvpn-cli/identity/mac`, not `docker inspect` output.

<p align="right">(<a href="#readme-top">back to top</a>)</p>

<!-- TROUBLESHOOTING -->

## Troubleshooting

### OAuth authentication fails or times out

Follow the latest device link in `docker compose logs adguard-vpn-cli`. An expired link may be replaced within the same startup. When the total login budget is exhausted, startup fails and further container restarts depend on the Compose policy. Keep the existing bind mount or named volume in place during authentication recovery. See [Authentication Setup](#authentication-setup) for timeout and reset details.

### "Data directory is not writable" error

The container runs as a non-root user (default UID 1001). If the bind-mounted data directory on the host is owned by a different user (e.g., root), the container cannot write to it:

```text
ERROR: Data directory is not writable: /home/appuser/.local/share/adguardvpn-cli
ERROR: Run: sudo chown -R 1001:1001 ./data
```

For the default bind mount, run `sudo chown -R 1001:1001 ./data`. Adjust the UID/GID only if you built a custom image with different `PUID`/`PGID` build arguments. A newly created named volume normally inherits the image directory's ownership and does not need this host-side fix.

### Kill switch terminates the container unexpectedly

Check the logs for VPN service loss, IP probe exhaustion, leak detection, or firewall integrity failure. [Kill switch and Smart Reconnect](#kill-switch-and-smart-reconnect)

- **Network instability after startup**: HTTP IP-detection failures trigger termination after the configured retries. Increase `ADGUARD_MAX_IP_DETECTION_RETRIES` or `ADGUARD_IP_DETECTION_RETRY_DELAY` if you have an unreliable network. The pre-VPN baseline still requires three direct attempts before startup can continue.
- **High latency connections**: The kill switch check interval (default 8s) may be too fast for some VPN endpoints. Increase `ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL`.
- **False positive leak detection**: If the VPN IP and real IP share the same upstream, disable the kill switch (`ADGUARD_USE_KILL_SWITCH=false`).

### Container enters a restart loop

- Check the container logs: `docker compose logs`.
- Common causes:
  1. **Missing TUN requirements** — For TUN mode, enable `NET_ADMIN` and map `/dev/net/tun`. Check the firewall prerequisites separately if it is enabled.
  2. **OAuth not completed**: First start requires browser authentication within the timeout.
  3. **Network not ready**: IP detection at startup may fail if the Docker bridge is not yet available.
  4. **Config validation error**: Check for `ADGUARD_*` environment variable syntax errors.
  5. **Bug**: If none of the above apply, open an [issue](https://github.com/supersunho/docker-adguardvpn-cli/issues).

- **Contact support**: For non-this-project-specific AdGuard VPN help, see the upstream project.

### SOCKS proxy is not working

- Verify `ADGUARD_CONNECTION_TYPE=SOCKS` is set in `.env`.
- If the SOCKS proxy is publicly exposed, set `ADGUARD_SOCKS5_USERNAME` and `ADGUARD_SOCKS5_PASSWORD` to enable authentication.
- The SOCKS listener binds to `127.0.0.1:1080` by default. Use `ADGUARD_SOCKS5_HOST=0.0.0.0` to listen on all interfaces (requires Docker port publishing).

### Ports 1080 / 6089 / 6881 — what are these?

- **1080**: SOCKS5 proxy port (when `ADGUARD_CONNECTION_TYPE=SOCKS`).
- **6089**: AdGuard VPN CLI internal API / DNS proxy port. Used for DNS filtering features.
- **6881 (TCP+UDP)**: BitTorrent DHT / peer port. It is added only in the qBittorrent example, not in the repository's default Compose file. Bind to localhost on the host side if you do not need remote peers: `127.0.0.1:6881:6881`.

### Updating

To pull the image selected in Compose and recreate the gateway if the image changed:

```bash
docker compose pull && docker compose up -d
```

For a preventive firewall deployment, stop dependent workloads first and use the same Compose override for the update. Refresh the workload's namespace reference and run host admission after the new gateway is ready. Keep the existing data mount.

### Verifying VPN Protection

To confirm the VPN tunnel is active and your traffic is routed through it:

1. **Check the gateway and the workload's actual path.** Use `docker compose exec adguard-vpn-cli adguardvpn-cli status` for TUN status. Run the applicable public-IP check from the workload when testing shared networking. The examples below probe from the gateway. The SOCKS example assumes an unauthenticated loopback listener and explicitly selects the proxy.

   ```bash
   # TUN using the default AUTO routing mode
   docker compose exec adguard-vpn-cli curl -4 --noproxy '*' -fsS https://checkip.amazonaws.com

   # SOCKS using the default loopback port
   docker compose exec adguard-vpn-cli curl -4 --noproxy '' -fsS \
       --proxy socks5h://127.0.0.1:1080 https://checkip.amazonaws.com
   ```

   Compare the result with the direct host IP. For authenticated SOCKS, use a credential-aware client. With the firewall off, `healthcheck.sh` also checks SOCKS egress. With the firewall on, it checks policy and listener readiness.

2. **Check firewall behavior from an admitted workload.** VPN-path traffic should reach its destination, direct egress bound to the gateway's external interface should fail, and DNS should return a valid reply. The [UAT guide](USER-ACCEPTANCE-GUIDE.md) has commands for both modes.

3. **Check disconnect behavior on an isolated gateway.** Run `docker compose exec adguard-vpn-cli adguardvpn-cli disconnect`. A detected service loss should exit when automatic reconnect is off. With it on, check the logs for bounded recovery and verify the workload's egress after reconnect. This exercises service disconnect handling. Leak detection is driven by the monitor's IP checks.

### SOCKS mode IP detection

When `ADGUARD_CONNECTION_TYPE=SOCKS`, the kill switch probes the public IP through the SOCKS5 proxy on every check so it can tell a real leak apart from the listener staying open. The probe pool is a small set of public IP-echo services:

- `aws` — `https://checkip.amazonaws.com`
- `ipify` — `https://api.ipify.org`
- `ipinfo` — `https://ipinfo.io/ip`
- `ifconfig` — `https://ifconfig.co/ip`
- `ident` — `https://ident.me`

The first call picks a working service in fixed order and locks to it for the lifetime of the kill-switch process. If that service fails, the lock is cleared and the next attempt re-discovers a working service. The monitoring path (`ks_detect_ip_consistent`) always uses HTTP for both TUN and SOCKS modes. TUN startup discovery (`get_public_ip`) may use four DNS resolvers plus HTTP; SOCKS startup discovery (`get_public_ip_direct`) uses direct HTTP only so the pre-VPN baseline bypasses the proxy.

If proxy egress probes exhaust their retries, the kill switch exits. A detected VPN service disconnect follows the reconnect policy above. To reduce how often the kill switch probes in SOCKS mode, increase `ADGUARD_USE_KILL_SWITCH_SOCKS_CHECK_INTERVAL` (for example, `15` or `30`). Leave it unset or empty to inherit `ADGUARD_USE_KILL_SWITCH_CHECK_INTERVAL`.

<!-- SECURITY CONSIDERATIONS -->

## Security Considerations

### NOPASSWD sudo for appuser

The Dockerfile grants `appuser` `NOPASSWD:ALL` for operations such as TUN setup and preventive firewall administration. Code running in the gateway can invoke sudo with the gateway's container privileges. Run application workloads in separate containers.

### Upstream installer execution

The Dockerfile downloads and executes the upstream install script from a GitHub release. This is inherent to the current AdGuard VPN CLI distribution model. The image build verifies the script before execution. Mitigations include:

- SHA256 computation and logging of both `install.sh` and the installed binary for audit trail.
- Fail-closed verification against the GitHub Release API's `install.sh` asset digest. The build fails when the digest is unavailable or mismatched.
- Validation of the GitHub API release tag against `vX.Y.Z` with an optional prerelease suffix to catch anomalous responses.

### Exposed ports in production

The default `docker-compose.yml` binds `1080` and `6089` to localhost only. If remote access is required, change the host-side binding explicitly and configure SOCKS5 authentication and firewall restrictions before deployment.

Do **not** expose port `6089` to the public internet — it is an internal API and DNS proxy port used by AdGuard VPN CLI for DNS filtering configuration.

### Build context sensitivity

The `.dockerignore` file excludes `.env` and `.env.example` from the build context. Verify your `.dockerignore` is present if you rebuild the image, or your environment file may leak into the image layers.


## References

- [AdguardTeam/AdGuardVPNCLI](https://github.com/AdguardTeam/AdGuardVPNCLI)

[forks-shield]: https://img.shields.io/github/forks/supersunho/docker-adguardvpn-cli.svg?style=for-the-badge
[forks-url]: https://github.com/supersunho/docker-adguardvpn-cli/network/members
[stars-shield]: https://img.shields.io/github/stars/supersunho/docker-adguardvpn-cli.svg?style=for-the-badge
[stars-url]: https://github.com/supersunho/docker-adguardvpn-cli/stargazers

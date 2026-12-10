# Docker AdGuard VPN CLI 사용자 인수 테스트

이 가이드는 격리된 Linux Docker 환경에서 릴리스 후보를 시험하는 절차다. 시험할 플랫폼의 이미지 아카이브, 같은 후보의 소스 아카이브, 각 체크섬 파일을 새 시험 디렉터리에 둔다. 아래 ARM64 예시의 플랫폼·파일명·이미지 태그를 시험 대상에 맞춰 함께 선택한다.

```bash
export UAT_PLATFORM=linux/arm64 # linux/amd64 또는 linux/arm/v7도 선택 가능
archive=arm64-image.tar.gz
sha256sum -c "$archive.sha256" committed-source.tar.gz.sha256
docker load -i "$archive"
export UAT_IMAGE=adguardvpn-cli:local-rc-1e37d366b6-arm64
docker image inspect --format '{{.Id}} {{.Os}}/{{.Architecture}} {{index .Config.Labels "org.opencontainers.image.revision"}}' "$UAT_IMAGE"
tar -xzf committed-source.tar.gz
```

`UAT_IMAGE`에는 `docker load`가 표시한 태그를 지정한다. 이미지 ID와 커밋 라벨은 후보와 함께 전달받은 값과 대조한다. 아래 명령을 같은 셸에서 실행한다.

## 1. 기본 배포

같은 시험 디렉터리에 `compose.yaml`과 `uat.env`를 작성한다. 프로젝트 이름 `adguard-uat`가 이미 사용 중이면 다른 이름을 선택한다. 시험에서는 전용 `auth` 볼륨만 사용한다.

```yaml
services:
  gateway:
    image: ${UAT_IMAGE:?Set UAT_IMAGE to the loaded candidate tag}
    platform: ${UAT_PLATFORM:?Set UAT_PLATFORM to the candidate platform}
    pull_policy: never
    restart: "no"
    env_file: uat.env
    cap_add: [NET_ADMIN]
    devices: [/dev/net/tun:/dev/net/tun]
    volumes:
      - auth:/home/appuser/.local/share/adguardvpn-cli
volumes:
  auth:
```

```dotenv
ADGUARD_CONNECTION_TYPE=TUN
ADGUARD_CONNECTION_LOCATION=TOKYO
ADGUARD_TUN_ROUTING_MODE=AUTO
ADGUARD_PREVENTIVE_FIREWALL=false
```

```bash
docker compose -p adguard-uat config --quiet
docker compose -p adguard-uat up -d
docker compose -p adguard-uat logs -f gateway
```

기기 인증 링크가 표시되면 브라우저에서 승인한다. 링크와 코드는 개인 로그에만 보관한다. 연결이 완료되면 `docker compose -p adguard-uat exec -T gateway adguardvpn-cli status`로 상태를 확인한다. 방화벽을 끈 기본 배포에는 host cgroup 설정이나 호스트 admission이 필요하지 않다.

## 2. Preventive Firewall과 DoH

gateway를 기동하기 전에 `uat.env`에서 방화벽을 켜고 DoH와 자동 재연결을 설정한다. 이 시험은 명시적인 DoH 설정을 사용한다.

```dotenv
ADGUARD_CONNECTION_TYPE=TUN
ADGUARD_CONNECTION_LOCATION=TOKYO
ADGUARD_TUN_ROUTING_MODE=AUTO
ADGUARD_PREVENTIVE_FIREWALL=true
ADGUARD_FIREWALL_DOH=https://cloudflare-dns.com/dns-query#1.1.1.1
ADGUARD_AUTO_RECONNECT=true
ADGUARD_RECONNECT_MAX_ATTEMPTS=3
ADGUARD_RECONNECT_BACKOFF_SECONDS=5
```

`compose.firewall.yaml`을 작성한다.

```yaml
services:
  gateway:
    cgroup: host
```

```bash
uat() { docker compose -p adguard-uat -f compose.yaml -f compose.firewall.yaml "$@"; }
uat config --quiet
uat up -d --wait --wait-timeout 900
```

인증이 필요한 경우 다른 터미널에서 같은 파일을 지정해 `logs -f gateway`를 연다. 또는 `uat up -d`를 먼저 실행해 인증을 완료한 다음 `uat up -d --wait --wait-timeout 900`을 실행한다. CLI가 세션을 재사용하지 못하면 새 링크가 표시될 수 있다.

## 3. SOCKS 모드

`uat.env`에서 `ADGUARD_CONNECTION_TYPE=SOCKS`, `ADGUARD_SOCKS5_HOST=127.0.0.1`, `ADGUARD_SOCKS5_PORT=1080`을 설정한다. 순수 SOCKS 환경에서는 기본 예제의 `devices` 항목을 제거할 수 있다. 예방 방화벽을 켜면 gateway의 `NET_ADMIN`과 `cgroup: host`는 계속 필요하다. 공유 네트워크의 workload는 `socks5h://127.0.0.1:1080`을 사용한다.

## 4. Workload admission 및 확인

시험 디렉터리에 풀어 둔 후보 소스의 호스트 스크립트를 `admit`에 지정한다. 이 예제는 후보 이미지에 포함된 `curl`과 `dig`를 사용한다.

```bash
admit="$PWD/source/scripts/admit-workload.sh"
gateway=$(uat ps -q gateway)
docker create --name adguard-uat-client --network "container:$gateway" \
  --platform "$UAT_PLATFORM" --pull never --restart=no --cap-drop ALL \
  --entrypoint sleep "$UAT_IMAGE" infinity
bash "$admit" "$gateway" adguard-uat-client
```

`admit-workload.sh`는 컨테이너를 시작하기 전에 다음을 확인하고, 하나라도 어긋나면 stderr에 수정 방법을 출력하고 종료 코드 70으로 거부한다.

- 워크로드에 `NET_RAW`가 남아 있지 않을 것. Docker는 `NET_RAW`를 기본 capability로 주므로 `--cap-drop NET_RAW` 또는 `--cap-drop ALL`이 필요하다. `--cap-add NET_RAW`로 다시 넣은 경우도 거부한다. `NET_RAW`는 `AF_PACKET` 원시 소켓을 열 수 있어, `inet OUTPUT` 훅에만 설치된 정책을 거치지 않고 터널 밖으로 직접 송신할 수 있다.
- `--cgroup-parent`가 gateway cgroup 자신이나 그 하위를 가리키지 않을 것. 그런 배치는 방화벽이 워크로드 트래픽을 신뢰된 gateway 트래픽으로 분류하게 만든다. 경로는 gateway 컨테이너 내부에서 읽으므로 원격 Docker daemon이나 context를 쓰더라도 daemon 호스트 기준으로 판정한다. 경로를 읽을 수 없으면(중지·일시정지, exec 불가, cgroup v1, private cgroup namespace) 비기본 `--cgroup-parent`는 거부된다. 기본 배치(옵션 생략)를 사용한다.
- gateway 네트워크 네임스페이스 공유, stopped 상태, `--restart=no`, 그리고 privileged·`NET_ADMIN`·`SYS_ADMIN`·`ALL` 미부여.

기본 capability로 만든 워크로드는 거부되어야 한다. 다음으로 admission이 실제로 `NET_RAW`를 막는지 확인한다.

```bash
docker create --name adguard-uat-client-bad --network "container:$gateway" \
  --platform "$UAT_PLATFORM" --pull never --restart=no \
  --entrypoint sleep "$UAT_IMAGE" infinity
if bash "$admit" "$gateway" adguard-uat-client-bad; then
  echo "UNEXPECTED: admission accepted the default capability set" >&2
else
  echo "OK: admission rejected the default capability set"
fi
docker rm -f adguard-uat-client-bad
```

거부 메시지에는 `recreate it with --cap-drop NET_RAW or --cap-drop ALL`이 포함된다. 같은 방식으로 gateway cgroup을 `--cgroup-parent`로 지정한 워크로드가 `is the gateway cgroup or below it` 메시지와 함께 거부되는지 확인할 수 있다.

TUN 확인에서는 workload 네트워크에서 터널로 바인딩한 HTTPS가 응답하는지 확인한다. 아래 예시는 기본 터널 이름 `tun0`을 사용한다.

```bash
docker exec adguard-uat-client curl --noproxy '*' --interface tun0 -sS -I --max-time 8 https://1.1.1.1/
```

SOCKS 확인에서는 프록시로 HTTPS 요청을 보낸다.

```bash
docker exec adguard-uat-client curl --noproxy '' --proxy socks5h://127.0.0.1:1080 -sS -I --max-time 8 https://1.1.1.1/
```

두 모드 모두 워크로드에서 `eth0`에 바인딩한 직접 HTTPS 요청은 실패해야 한다. UDP·TCP DNS 조회는 각각 실제 답변을 반환해야 한다. IPv6가 구성된 호스트에서는 HTTPS URL을 `'https://[2606:4700:4700::1111]/'`로 바꿔 별도로 확인할 수 있다.

```bash
docker exec adguard-uat-client curl --noproxy '*' --interface eth0 -sS -I --max-time 8 https://1.1.1.1/
docker exec adguard-uat-client dig @1.1.1.1 example.com A +time=3 +tries=1 +noall +answer
docker exec adguard-uat-client dig @1.1.1.1 example.com A +tcp +time=3 +tries=1 +noall +answer
```

admission은 gateway의 live 방화벽 정책과 로컬 DNS 리스너 상태를 확인한다. DNS upstream 응답은 위 조회에서 따로 확인한다. `ADGUARD_FIREWALL_DOH`가 비어 있으면 TCP/UDP DNS를 사용한다. Docker embedded resolver만 보이고 custom DNS를 끈 경우에는 DoH를 설정하거나 전용 데이터 볼륨에 VPN 경로로 접근 가능한 resolver를 담은 `firewall-dns.upstream` 파일을 제공한다.

TUN 자동 재연결을 평가하려면 `ADGUARD_AUTO_RECONNECT=true` 상태에서 격리 gateway에 `uat exec -T gateway adguardvpn-cli disconnect`를 한 번 실행한다. gateway 로그와 위 TUN HTTPS 명령으로 같은 컨테이너가 자동 복구하는지 확인한다. SOCKS와 자동 재연결은 [최신 ARMv7 후보의 실환경 검증 범위](README.md#uat-and-platform-status) 밖이다.

## 5. Restart, recreate 및 복귀

- **Restart** — `docker stop adguard-uat-client`로 workload를 먼저 멈춘다. `uat restart gateway` 이후 새 인증 링크가 있으면 브라우저에서 승인한다. `uat exec -T gateway /opt/adguardvpn_cli/scripts/healthcheck.sh --admission`이 성공하면 기존 workload를 `bash "$admit" "$gateway" adguard-uat-client`로 다시 시작한다.
- **Recreate** — workload를 먼저 멈추고 시험용 workload 컨테이너만 제거한다. `uat up -d --force-recreate gateway` 후 인증과 readiness를 확인한다. `gateway=$(uat ps -q gateway)`를 다시 실행한 뒤 새 ID에 연결된 workload를 §4대로 만든다. Gateway를 교체한 뒤 이전 참조는 admission에서 거부된다.
- **복귀** — 시험 workload와 gateway를 멈춘다. `uat down`은 `-v` 없이 실행해 시험 볼륨을 보존한다. 기존 버전은 이전에 보존한 이미지 ID 또는 digest와 이전 Compose 및 설정으로 복귀한다. 원래 배포의 데이터 볼륨은 그 배포에서만 사용한다. 시험 볼륨을 운영 볼륨과 교환하지 않는다.

호스트와 Docker daemon을 신뢰해야 한다. Workload는 gateway와 다른 cgroup에 두고 privileged, `NET_ADMIN`, `SYS_ADMIN`, `NET_RAW`, Docker 소켓, 독립 restart 정책을 부여하지 않는다. `admit-workload.sh`는 시작 전에 `NET_RAW` 제거(`--cap-drop NET_RAW` 또는 `--cap-drop ALL`)와 gateway cgroup 밖 배치를 확인하고, 확인할 수 없으면 거부한다. 정책 손실을 감지하면 readiness는 닫히지만, 권한 있는 조작으로 규칙이 제거된 직후부터 감지까지 패킷 차단은 보장되지 않는다.

## 6. 신규 설정과 지원 환경

| 환경변수 | 기본값 | 용도 |
|---|---|---|
| `ADGUARD_PREVENTIVE_FIREWALL` | `false` | opt-in nftables 방화벽과 호스트 admission |
| `ADGUARD_FIREWALL_ENDPOINTS` | 빈 값 | 식별된 gateway 트래픽에 추가 허용할 신뢰 VPN IPv4/IPv6 주소. 쉼표로 구분 |
| `ADGUARD_FIREWALL_DOH` | 빈 값 | 선택 DoH resolver `https://host/path#bootstrap-IP`. TUN 또는 SOCKS 경로로 전송 |
| `ADGUARD_AUTO_RECONNECT` | `false` | 일시적 연결 실패 후 제한된 재연결. 누출 또는 무결성 실패는 재시도하지 않음 |
| `ADGUARD_RECONNECT_MAX_ATTEMPTS` | `3` | 재연결 최대 시도 수 `1–10` |
| `ADGUARD_RECONNECT_BACKOFF_SECONDS` | `5` | 기본 재시도 대기 `1–60`초. 지수 증가하며 60초 상한 |

기존 `ADGUARD_TUN_ROUTING_MODE=TUN_ONLY` 또는 `PROXY_ONLY` 값은 배포의 라우팅 책임에 맞춰 `AUTO`, `SCRIPT`, `NONE` 중 하나로 바꾼다. 일반 TUN 설치 예제는 `AUTO`를 사용한다.

예방 방화벽은 Linux Docker 엔진의 cgroup v2와 nftables `socket cgroupv2`, gateway의 host cgroup namespace와 `NET_ADMIN`이 필요하다. TUN은 추가로 앱 사용자가 열 수 있는 `/dev/net/tun`이 필요하다.

ARMv7 후보의 TUN IPv4 검증은 두 환경에서 통과했다. 첫 번째는 32비트 ARM 바이너리를 직접 실행하는 ARM64 호스트의 AArch32 Docker 환경이다. 두 번째는 32비트 ARM 커널이 부팅된 QEMU+TAP 게스트다. QEMU 게스트에서는 `/dev/net/tun`이 앱 사용자에게 열려 있는 상태에서 통과했다. 물리 ARMv7 장비 검증과 세 아키텍처 CI 빌드는 남아 있다. [플랫폼별 검증 현황](README.md#uat-and-platform-status)

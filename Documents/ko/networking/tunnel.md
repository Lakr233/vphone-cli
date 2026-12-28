# 터널 모드

게스트의 연결을 SOCKS5 프록시로 보내 Mac의 도구가 그 연결을 관찰하거나 걸러 내게 하려면 `tunnel` 모드를 사용하세요. 그 밖에는 `nat`와 같게 동작합니다. 게스트에서 보이는 것, 제한 사항, 동작 원리에 관한 섹션은 두 모드에 모두 적용됩니다.

## 켜기

머신을 중지한 뒤 다음을 실행합니다.

```sh
vphone-cli vm config <name> --network tunnel
```

Launchpad에서는 머신의 Settings…에 있는 Network 섹션에서 `tunnel`을 선택합니다.

## 동작 확인하기

1. 머신을 시작하고 부팅이 끝날 때까지 기다립니다.
2. 게스트의 주소를 확인합니다.

   ```sh
   vphone-launchpad-cli guest rpc <name> device.network
   ```

   `en0`에 `192.168.127.3`(같은 서브넷에 다른 머신이 이미 실행 중이면 `vphone-cli vm network <name> --json`의 `leased_ipv4`, 예: `192.168.127.4`)이 표시되어야 합니다. `fe80::` 주소만 표시되면 DHCP가 아직 끝나지 않은 것입니다. 몇 초 기다린 뒤 다시 시도하세요.
3. 게스트에서 페이지를 엽니다.

   ```sh
   vphone-launchpad-cli guest rpc <name> apps.open_url '{"url":"https://example.com"}'
   ```

4. Mac에서 연결이 `vphone-hv`에 속하고 VPN의 주소를 사용하는지 확인합니다.

   ```sh
   lsof -nP -a -i -p "$(pgrep -f 'vphone-hv.*<name>')"
   ```

## 게스트에서 보이는 것

| 항목 | 값 |
| --- | --- |
| 게스트 주소 | DHCP로 받는 `192.168.127.3/24`(다른 머신이 실행 중이면 `192.168.127.0/24`의 다음 빈 주소), 또는 [고정 주소](addresses.md#고정-주소) |
| 게이트웨이와 DNS | `192.168.127.1`, 또는 고정 주소 서브넷의 첫 번째 주소 |
| MTU | 1500 |
| DNS | `192.168.127.1`로 보낸 질의는 Mac의 확인자로 전달됩니다 |
| 게이트웨이로의 다른 연결 | Mac의 루프백 `127.0.0.1`(TCP 및 UDP) |

프록시 앱에서 게스트는 머신 이름을 딴 별도의 클라이언트로 표시되며, 앱의 규칙은 다른 앱과 마찬가지로 게스트에도 적용됩니다.

## 게스트 TCP를 SOCKS5 프록시로 가로채기

머신을 정지한 다음 실행하세요.

```sh
vphone-cli vm config <name> --intercept socks5://host:1080
```

이 설정은 `tunnel` 모드에서만 적용됩니다. 가상 머신이 실행 중일 때 `tunnel`로 전환하면 현재 설정이 사용되며, `tunnel`에서 다른 모드로 전환하면 저장된 가로채기 설정이 지워집니다. 그렇지 않으면 다음 시작 시 반영됩니다. 게스트의 각 TCP 연결은 원래 목적지에 대한 SOCKS5 CONNECT로 프록시를 통해 열립니다. 게이트웨이로 향하는 트래픽은 여전히 Mac의 루프백(`127.0.0.1`)으로 직접 연결되며 프록시를 거치지 않습니다. 같은 서브넷에서 실행 중인 다른 가상 머신으로 가는 직접 게스트 간 트래픽도 로컬 피어 스위치에 머물며 `--intercept`(및 `--intercept-udp`)를 거치지 않습니다. 그 경로를 닫으려면 `--nat-peers off`를 지정하세요.

QUIC는 프록시가 전달하지 않는 UDP 위에서 동작하므로 QUIC 앱은 프록시를 우회합니다. `--intercept-block-quic`를 추가하면 게스트의 443 포트 UDP를 버려, 그런 앱이 프록시가 전달할 수 있는 TCP로 폴백하게 만듭니다.

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-block-quic
```

`vphone-cli vm info <name>`는 활성 프록시와 QUIC 차단 여부를 보여 줍니다. 비밀번호는 여기서도, `vm info --json`과 `vm list --json`에서도 가려집니다. `--no-intercept`는 프록시를 제거하지만 QUIC 차단은 켜진 채로 둡니다. 끄려면 `--no-intercept-block-quic`을 사용하세요.

### UDP와 DNS

기본적으로 게스트의 UDP는 프록시를 거치지 않습니다. `--intercept-udp`를 추가하면 SOCKS5 UDP ASSOCIATE로 프록시를 통해 전달합니다. 프록시가 이 명령을 지원해야 합니다. 게스트 DNS는 `--intercept-dns <ipv4>`를 함께 지정하지 않으면 Mac의 리졸버를 사용합니다. 지정하면 DNS가 프록시를 통해 해당 리졸버로 전달됩니다.

```sh
vphone-cli vm config <name> --intercept socks5://host:1080 --intercept-udp --intercept-dns 1.1.1.1
```

두 플래그 모두 `tunnel` 모드에서 `--intercept`가 필요합니다. 게스트의 UDP 플로 하나마다 프록시 어소시에이션이 하나씩 사용됩니다. 실패 시 차단(fail-closed)으로 동작하여, 프록시가 어소시에이션을 거부하거나 연결할 수 없으면 데이터그램을 버리며 직접 소켓으로는 절대 보내지 않습니다. 활성화되면 `vphone-cli vm info <name>`에 `udp`와 `dns <ip>`가 표시됩니다. 끄려면 `--no-intercept-udp`와 `--no-intercept-dns`를 사용하세요. `--no-intercept`는 둘 다 함께 해제합니다.

### 자격 증명

사용자 이름과 비밀번호가 필요한 프록시는 이를 URL로 받습니다. 비밀번호를 명령줄에 그대로 넣지 마세요. `ps`에 보이고 셸 기록에 남으며, 디스크의 VM 매니페스트에도 평문으로 저장됩니다. 대신 `vphone-cli`가 VM을 시작할 때마다 해석하는 `${env:NAME}` 토큰으로 환경에서 읽으세요. 작은따옴표는 셸이 토큰을 확장하지 못하게 합니다.

```sh
vphone-cli vm config <name> --intercept 'socks5://user:${env:PROXY_PASS}@host:1080'
```

변수는 VM을 시작하는 프로세스의 환경에서 읽히므로 `vm config`가 아니라 `vm launch`에 설정하세요. 비밀번호를 직접 입력하면 셸 기록에 남으므로 키체인에서 가져옵니다.

```sh
PROXY_PASS="$(security find-generic-password -s <item> -w)" vphone-cli vm launch <name>
```

Launchpad에서 시작한 VM은 Launchpad의 환경을 받으며, 여기에는 이 변수가 없습니다. 그러면 토큰이 정의되지 않아 가로채기가 fail-closed로 동작하고, 변수가 있는 프로세스에서 VM을 다시 시작할 때까지 게스트 TCP가 리셋됩니다.

## 제한 사항

- **인터넷 연결은 IPv4만 지원합니다.** 게스트에는 IPv6 인터넷 경로가 없지만, `--nat-peers off`가 설정되지 않은 한 IPv6 링크 로컬(`fe80::`)과 멀티캐스트 프레임(mDNS `ff02::fb` 포함)은 같은 서브넷의 실행 중인 머신 간에 직접 전달됩니다.
- **Mac과 LAN에서는 포워딩된 포트와 호스트 링크를 제외하면 아웃바운드만 가능합니다.** [포트 포워딩](port-forwarding.md)에 나열된 포트와 [호스트 링크](host-link.md) 외에는 Mac이나 LAN에서 이 네트워크로 게스트에 접근할 수 없지만, 같은 서브넷에서 실행 중인 다른 가상 머신끼리는(`--nat-peers off`를 설정하지 않은 한) 서로 직접 통신합니다. USB 접근(`iproxy`, `ideviceinstaller`)과 `vphone.sock`은 게스트 네트워크를 사용하지 않으므로 계속 동작합니다. 게스트는 [macOS에 연결](../machines/xcode-and-finder.md)된 동안에만 Mac 자체의 usbmuxd에 나타납니다. 그 밖의 경우에는 머신이 실행되는 동안 `vphone-cli vm info <name>`이 출력하는 `USBMUXD_SOCKET_ADDRESS=UNIX:<machine folder>/vphone-usbmuxd.sock`으로 이 도구들이 머신의 usbmuxd를 사용하도록 지정하세요.
- **ping은 게이트웨이까지만 도달합니다.** 인터넷으로의 ICMP는 전달되지 않으므로, TCP와 UDP가 동작하더라도 게스트에서 `ping 1.1.1.1`은 실패합니다.
- **처리량은 `vphone-hv`에 의해 제한됩니다.** 모든 패킷이 그 프로세스에서 처리됩니다. 다운로드와 동영상은 동작합니다.

## 동작 원리

`nat`와 `tunnel` 모드에서는 게스트의 네트워크 카드가 `vphone-hv` 안에 구현됩니다. 게이트웨이에 대한 DHCP, ARP, ping에 응답하고, 게스트의 각 TCP 연결과 UDP 흐름을 Mac의 일반 소켓으로 바꿉니다. 이 소켓은 다른 앱과 마찬가지로 Mac의 라우팅 테이블을 따르므로, Mac의 기본 경로를 차지한 VPN(WireGuard, Cloudflare WARP, 또는 Surge나 Clash처럼 TUN 모드로 동작하는 프록시 앱)이 이를 전달합니다. root 권한, 새 네트워크 인터페이스, Mac의 네트워크 설정 변경이 모두 필요하지 않습니다.

## 함께 보기

- [네트워크](overview.md)
- [MAC 및 IP 주소](addresses.md)
- [포트 포워딩](port-forwarding.md)

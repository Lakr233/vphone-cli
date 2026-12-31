# 네트워크

각 가상 머신에는 네트워크 모드가 하나 있습니다. 이 페이지에서는 모드를 고르는 방법, 실행 중인 가상 머신에서 모드를 바꾸는 방법, 네트워크를 분리하는 방법을 설명합니다. 이 섹션의 다른 페이지에서는 터널 모드, 주소, 포트 포워딩, 이름을 다룹니다.

## 네트워크 모드

| 모드 | 게스트가 인터넷에 연결되는 방식 | 사용하는 경우 |
| --- | --- | --- |
| `nat` | `vphone-hv`가 Mac에서 여는 일반 연결을 통해 | 기본값입니다. |
| [`tunnel`](tunnel.md) | 같은 방식이며, 게스트의 연결을 SOCKS5 프록시로 보낼 수도 있음 | Mac의 도구가 게스트의 연결을 관찰하거나 걸러 내야 할 때. |
| `bridged` | 호스트 인터페이스에 직접 붙고 그 LAN에서 자기 주소를 받음 | LAN의 다른 컴퓨터가 게스트 자신의 주소로 접근해야 할 때. |
| `none` | 네트워크 없음: 카드는 남고 링크는 끊김 | 게스트를 오프라인으로 유지해야 할 때. |

`nat`와 `tunnel`에서는 게스트의 네트워크 카드가 `vphone-hv` 안에 구현되며, 게스트의 연결은 다른 앱과 마찬가지로 Mac의 라우팅 테이블을 따르므로 Mac의 VPN이나 프록시 앱이 이를 전달합니다. [동작 원리](tunnel.md#동작-원리)를 참고하세요.

`bridged`에서는 Launchpad helper가 root로 `vphone-vmnet-relay`를 시작합니다. 릴레이는 게스트를 호스트 인터페이스에 붙입니다(`--bridge-interface`가 없으면 현재 네트워크 서비스의 첫 인터페이스). `vphone-hv`는 권한을 올리지 않습니다.

가상 머신이 실행 중일 때 **기능 → 네트워크 → 네트워크 모드**에서 모드를 고를 수 있습니다. 게스트는 네트워크 장치를 그대로 유지하고 다시 시작하지 않아도 새 네트워크로 옮겨집니다. 선택은 다음 시작을 위해서도 저장됩니다. Launchpad나 `vm config`에서 설정한 모드는 다음에 시작할 때 적용됩니다.

`none`에서는 게스트가 네트워크 카드를 유지한 채 링크만 끊습니다. `none`에서는 포트 포워딩과 [호스트 링크](host-link.md)가 제공되지 않으며 `nat`나 `tunnel`로 다시 바꾸면 복원됩니다.

## 모드 선택하기

Launchpad에서는 다음과 같이 합니다.

1. 머신을 중지합니다.
2. `⋯` 메뉴나 오른쪽 클릭 메뉴에서 Settings…를 선택합니다.
3. Network 섹션에서 모드를 선택합니다.

New Machine에서는 Advanced Options에서 모드를 설정합니다. 머신을 하나 선택하면 Settings…에 Address와 Port Forwarding 섹션도 있습니다.

명령줄에서는 다음과 같습니다.

```sh
vphone-cli vm config <name> --network tunnel
# or through Launchpad
vphone-launchpad-cli exec vm config <name> --network tunnel
```

## 가상 머신 간 상호 연결

`nat`와 `tunnel` 모드에서는 같은 서브넷에서 실행 중인 가상 머신이 `vphone-hv` 내부의 사용자 공간 L2 스위치를 통해 Bonjour(mDNS)와 IPv6 링크 로컬(`fe80::`)을 포함해 서로 직접 통신합니다. 가상 Apple Watch와 가상 iPhone의 페어링도 이 경로를 사용합니다. DHCP를 사용하는 각 머신에는 서브넷 내에서 겹치지 않는 주소(`192.168.127.3`, `.4`, `.5`, …)가 자동으로 할당되며 중지 시 해제됩니다.

다른 가상 머신으로부터 격리하려면 끌 수 있습니다.

```sh
vphone-cli vm config <name> --nat-peers off   # 다른 가상 머신으로부터 격리
vphone-cli vm config <name> --nat-peers on    # 기본값
```

Launchpad에서는 머신 Settings…의 Network 섹션에 있는 **다른 머신에 접근**(Reach other machines)입니다. 다음 시작부터 적용됩니다.

## 실행 중인 가상 머신의 네트워크 분리하기

`vm network`는 실행 중인 가상 머신에 작용합니다. `--mode` 선택은 다음 시작을 위해 저장되며, 링크와 네트워크 조절기 변경은 저장되지 않습니다:

```sh
vphone-cli vm network <name>               # state of the NIC
vphone-cli vm network <name> --mode tunnel # 네트워크 모드 전환, 다음 시작을 위해 저장
vphone-cli vm network <name> --link down   # unplug the cable
vphone-cli vm network <name> --link up     # plug it back in
```

게스트에서는 링크가 끊겼다가 다시 연결되는 것으로 보입니다. 같은 요청을 `vphone.sock`에서 `{"t":"network"}`에 `"link":"down"` 또는 `"link":"up"`을 붙여 보낼 수도 있습니다. `"mode":"tunnel"`은 모드를 전환하고 저장합니다.

> [!NOTE]
> `vm network --link`와 네트워크 조절기 옵션은 실행 중인 상태만 바꾸며 네트워크 모드는 바꾸지 않습니다. `vm network --mode`나 위의 메뉴를 사용하세요. `vm config`로 설정한 모드는 다음에 시작할 때 적용됩니다.

## 네트워크 조절기

실행 중인 NAT 또는 터널 가상 머신에서 **기능 → 네트워크 → 네트워크 조절기…**를 엽니다. **기능 → 네트워크**에는 **셀룰러 서비스…**와 네트워크 모드 선택도 있습니다. 설정은 DNS와 DHCP를 포함해 해당 가상 머신의 양방향 이더넷 트래픽에 적용됩니다. Mac, 다른 가상 머신, 게스트 제어 소켓은 계속 연결할 수 있습니다. 설정은 가상 머신이 중지될 때까지 유지되며, 네트워크 모드를 바꾸면 새 네트워크에도 적용됩니다.

```sh
vphone-cli vm network Clementine --profile poor-wifi
vphone-cli vm network Clementine --download 5 --upload 1 --latency 100 --jitter 20
vphone-cli vm network Clementine --inbound-loss 2 --outbound-loss 1
vphone-cli vm network Clementine --json
vphone-cli vm network Clementine --offline
vphone-cli vm network Clementine --online
vphone-cli vm network Clementine --disable-conditioner
vphone-cli vm network Clementine --enable-conditioner
vphone-cli vm network Clementine --reset-conditioner
```

프로필은 모든 제한 값을 대체하고 오프라인 모드를 해제합니다. 개별 옵션은 해당 프로필을 덮어쓰거나 현재 제한 값을 갱신합니다. 속도는 Mbps 단위(0은 무제한)이며, 지연 시간은 편도 밀리초 단위입니다. `--latency`를 방향별로 덮어쓰려면 `--inbound-latency` 또는 `--outbound-latency`를 사용하고, 양방향에 같은 패킷 손실률을 적용하려면 `--loss`를 사용하세요. 프로필 ID는 `vm network --help`에서 확인할 수 있습니다.

`--offline`은 링크를 유지한 채 프레임을 버립니다. 어댑터를 분리하려면 `--link down`을 별도로 사용하세요. 조절을 비활성화해도 값은 유지되며, 재설정하면 초기화됩니다. 설정을 바꾸더라도 큐에 대기 중인 프레임의 전달 시각은 유지되지만, 연결을 끊거나 비활성화하면 큐가 비워집니다.

Launchpad에서는 `vphone-launchpad-cli exec --bundle <version> vm network Clementine --profile edge`를 사용합니다. 자동화 클라이언트는 `vphone.sock`으로 `{"t":"network.conditioner","settings":{"profile":"edge","enabled":true,"offline":false}}`를 보낼 수 있으며, `settings`를 생략하면 현재 값을 읽어 옵니다.

## 함께 보기

- [선택 사항인 게스트 SOCKS5 서버](../../../Addons/SOCKS5/README.md): NAT 게스트를 거치는 TCP 연결과 UDP 데이터그램
- [터널 모드](tunnel.md): SOCKS5 프록시를 거치는 게스트 연결
- [MAC 및 IP 주소](addresses.md): 저장된 MAC과 고정 주소
- [포트 포워딩](port-forwarding.md): Mac의 포트를 게스트로 전달하기
- [호스트 링크](host-link.md): Mac을 게스트의 서브넷에 참여시키기
- [네트워크상의 이름](names.md): 게스트의 `.local` 이름과 게스트에서의 Mac 이름

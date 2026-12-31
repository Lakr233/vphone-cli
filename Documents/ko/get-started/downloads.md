# 다운로드

내려받을 Launchpad 버전과 그에 맞는 `VPhone.bundle`을 고릅니다. 최신 릴리스에 공증된 Launchpad가 없거나 버전을 직접 맞춰야 할 때 이 페이지를 사용하세요.

## 릴리스에 포함된 파일

각 [릴리스](https://github.com/Lakr233/vphone-cli/releases)에는 최대 네 개의 파일이 있습니다.

| 파일 | 내용 |
| --- | --- |
| `vphone-launchpad-<version>-notarized.zip` | Apple의 서명과 공증을 거친 Launchpad입니다. 있으면 이 파일을 내려받으세요. |
| `vphone-launchpad-<version>.zip` | 공증되지 않은 Launchpad입니다. 처음 열 때 macOS가 차단합니다. |
| `VPhone-<version>.zip` | `VPhone.bundle`(애드혹 서명, 미공증). Launchpad가 대신 내려받아 설치합니다. [Launchpad 없이 `vphone-cli`를 사용](host-setup.md#관리자-암호)하려는 경우에만 직접 내려받으세요. |
| `vphone-skills-<version>.zip` | `vphone-guest-control` 에이전트 스킬입니다. Claude Code나 Codex 같은 코딩 에이전트가 vphone을 다룰 수 있게 합니다. |

공증되지 않은 버전을 열려면 한 번 연 뒤 **시스템 설정 > 개인정보 보호 및 보안**으로 이동하여 **그래도 열기**를 클릭합니다.

## 공증된 Launchpad 버전

| 시리즈 | 공증됨 | 공증되지 않음 |
| --- | --- | --- |
| 3.6 | 3.6.0 | — |
| 3.5 | 3.5.1 | 3.5.0 |
| 3.4 | 3.4.0, 3.4.3, 3.4.6, 3.4.7 | 3.4.1, 3.4.2, 3.4.4, 3.4.5 |
| 3.3 | 3.3.0, 3.3.1, 3.3.2, 3.3.3 | — |
| 3.2 | 3.2.0 | 3.2.2 |
| 3.1 | 3.1.1 | 3.1.0 |
| 3.0 | 3.0.0, 3.0.1 | — |

1.x와 2.x는 지원이 중단되었습니다. [레거시 버전](../legacy/versions.md)을 참고하세요.

## Launchpad와 VPhone.bundle 버전 맞추기

Launchpad와 같은 시리즈의 `VPhone.bundle`을 사용하세요. 시리즈는 버전의 앞 두 숫자입니다. Launchpad 3.5.0은 모든 `VPhone.bundle` 3.5.x와 함께 동작하며, 이전이든 이후든 다른 시리즈는 모두 거부합니다.

같은 시리즈 안에서는 가장 최신의 `VPhone.bundle`을 설치하세요. 패치 릴리스는 Launchpad와 번들이 함께 동작하는 방식을 바꾸지 않고 문제만 고칩니다.

### Launchpad 업데이트하기

3.4.3부터 공증된 Launchpad는 스스로를 업데이트할 수 있습니다. 앱 메뉴에서 **업데이트 확인…**을 선택한 다음 **업데이트 및 다시 열기**를 클릭하세요. Launchpad는 이 항목을 선택할 때만 확인하며 자동으로 확인하지 않습니다. 새 버전은 공증되었고 지금 쓰는 앱과 같은 Developer ID로 서명된 경우에만 설치됩니다.

3.4.2 이하 버전이나 공증되지 않은 Launchpad를 쓰고 있다면 릴리스 페이지에서 새 버전을 내려받아 기존 앱을 직접 교체하세요.

### 머신을 새 시리즈로 옮기기

Launchpad를 새 시리즈로 교체해도 머신과 데이터는 그대로 남아 있습니다. 하지만 모든 머신이 이전 시리즈의 `VPhone.bundle`에 연결되어 있으므로 Launchpad가 바로 시작하지 않습니다.

1. **Core Bundle**(코어 번들)에서 새 `VPhone.bundle`을 설치합니다.
2. **Machines**(머신)에서 정지된 머신을 하나 이상 선택하고 메뉴의 **Maintenance**(유지 관리)에서 **Change Core Bundle…**(코어 번들 변경…)을 선택합니다.
3. 새 버전을 고르고 **Update guest environment**(게스트 환경 업데이트)를 켜 둔 채 **Apply**(적용)를 클릭합니다. 게스트 내부의 수정 사항은 이 업데이트를 해야 반영됩니다.

명령줄에서는 정지된 머신마다 `vphone-launchpad-cli vm set-bundle <name> <version> --update-environment`를 실행합니다.

3.4는 3.3 이하에서 저장한 게스트 상태를 불러올 수 없으므로 머신을 일반적인 방법으로 시작하세요.

## 최근 시리즈에서 추가된 기능

| 시리즈 | 추가된 기능 |
| --- | --- |
| 3.7 | `bridged` 네트워킹을 되돌립니다. 게스트는 Launchpad helper가 시작한 root `vphone-vmnet-relay`를 통해 호스트 LAN에 들어갑니다. `vphone-hv`는 권한을 올리지 않습니다. |
| 3.5 | 같은 서브넷에서 실행 중인 머신끼리 직접 통신할 수 있게 합니다(Bonjour와 IPv6 링크 로컬 포함, 가상 Apple Watch와 가상 iPhone 페어링 지원). 충돌 없는 자동 DHCP 임대와 `--nat-peers off` / **다른 머신에 접근** 격리 스위치를 추가합니다. |
| 3.4 | `VPhone.bundle`을 업데이트하면 머신 [템플릿](../storage/templates.md)을 다운로드나 복원 없이 그 자리에서 업그레이드합니다. 저장된 게스트 상태를 여러 CPU 코어로 동시에 불러옵니다. |
| 3.3 | M1을 포함한 모든 Apple Silicon Mac에서 실행됩니다. Xcode와 Finder에서 쓸 수 있도록 [실행 중인 머신을 USB로 Mac에 연결](../launchpad/usb-connection.md)하고, [디스크가 다른 컴퓨터에 있는](../storage/remote-disks.md) 머신을 실행합니다. Mac 키보드가 다시 동작하며, iOS 27.3 화면이 창에 표시됩니다. |
| 3.2 | M2에서 실행됩니다. 웜 스냅샷, 네트워크 컨디셔닝, 셀룰러, 기압계, WebGPU 지원을 추가합니다. |
| 3.1 | `vphone-cli`가 `sudo` 없이 사용자 권한으로 머신을 만들고 업데이트합니다. |
| 3.0 | 모든 머신을 SIP가 완전히 활성화된 상태에서 `vphone-hv`로 실행합니다. M3 이상의 Mac이 필요합니다. |

## 함께 보기

- [빠른 시작](quick-start.md)
- [코어 번들](../launchpad/core-bundles.md)
- [Launchpad 명령줄](../launchpad/launchpad-cli.md)

# 호스트 설정

Mac에서 vphone을 실행할 수 있는지 확인합니다. 3.0부터 vphone은 Apple의 공개 `Hypervisor.framework`를 사용하는 `vphone-hv`로 게스트를 실행하므로, 시스템 무결성 보호(SIP)가 완전히 활성화된 상태로 유지됩니다.

## 요구 사항

- M3 칩 이상을 탑재한 Apple Silicon Mac. vphone은 M3, M4, M5, M6에서 확인되었습니다. M1과 M2는 테스트되지 않았습니다.
- macOS 15.2 이상.
- 물리 Mac. `vphone-hv`는 macOS 가상 머신 안에서 실행되지 않습니다.

호스트 보안 설정은 하나도 바꾸지 않습니다. macOS 복구, `csrutil`, boot-args, AMFI 허용 목록이 모두 필요하지 않습니다. Research Guests는 꺼 둔 채로 두어도 됩니다.

## 기본 백엔드

`vphone-hv`는 `VPhone.bundle/Contents/MacOS`에 포함되어 있으며 공개 권한 `com.apple.security.hypervisor`만 가집니다. 다음 작업의 기본 백엔드(`--backend hypervisor`)입니다.

- `vphone-cli vm create`와 `vphone-cli vm launch`
- DFU 복원: `vphone-cli vm launch --dfu` 실행 후 `vphone-cli restore`
- 템플릿 준비
- Launchpad의 **New Machine**(새 머신)

이 Mac에서 시작할 수 있는지 확인합니다.

```sh
vphone-cli host preflight
```

Mac 자체가 가상 머신이거나 `vphone-hv`에 권한이 없으면 사전 점검이 실패합니다.

## 관리자 암호

IPSW에서 머신을 만들 때는 `cfw install`이 게스트 디스크를 root로 마운트하므로 관리자 암호를 한 번 묻습니다. Launchpad는 이 작업을 도우미를 통해 수행합니다. 기존 템플릿에서 머신을 복제할 때는 root 권한이 필요하지 않습니다. 두 단계 모두 SIP와는 관계가 없습니다.

## vphone-hv 단독 빌드

`VPhoneHypervisor`는 Xcode 워크스페이스 밖에서도 빌드할 수 있습니다. Xcode Command Line Tools(`xcode-select --install`)만 있으면 됩니다.

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

표시되는 권한은 다음 하나뿐입니다.

```xml
com.apple.security.hypervisor = true
```

준비한 펌웨어로 단독 바이너리를 실행하려면 [`VPhoneHypervisor` README](../../../VPhoneHypervisor/README.md)를 참고하세요. 테스트 매트릭스는 [Full-SIP 검증 보고서](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md)에 있습니다.

## PV=3 백엔드

PV=3 백엔드인 `vphone-vm`은 Apple 비공개 `Virtualization.framework` 권한을 사용합니다. macOS 복구에서의 SIP 완화, Research Guests 활성화, `vphone-escalator` 허용 목록이 필요한 것은 이 백엔드뿐입니다. 머신 하나에 이 백엔드를 사용하려면 다음을 실행합니다.

```sh
vphone-cli vm config myphone --backend pv3        # vphone-vm 사용
vphone-cli vm config myphone --backend hypervisor # vphone-hv로 복귀
```

먼저 [구버전 호스트 설정(SIP 완화 / PV=3, 보관됨)](legacy-sip-host-setup.md)에 설명된 대로 호스트를 설정하세요.

## 함께 보기

- [구버전 호스트 설정(SIP 완화 / PV=3, 보관됨)](legacy-sip-host-setup.md)
- [빠른 시작](quick-start.md)
- [가상 머신 생성 및 실행](../machines/create-and-run.md)
- [문제 해결](../help/troubleshooting.md)

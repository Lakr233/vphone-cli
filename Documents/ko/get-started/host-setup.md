# 호스트 설정

Mac에서 vphone을 실행할 수 있는지 확인합니다. vphone은 Apple의 공개 `Hypervisor.framework`를 사용하는 `vphone-hv`로 게스트를 실행하므로, 시스템 무결성 보호(SIP)가 완전히 활성화된 상태로 유지됩니다.

## 요구 사항

- M3 칩 이상을 탑재한 Apple Silicon Mac. vphone은 M3, M4, M5, M6에서 확인되었습니다.
- macOS 15.2 이상.
- 물리 Mac. `vphone-hv`는 macOS 가상 머신 안에서 실행되지 않습니다.

호스트 보안 설정은 하나도 바꾸지 않습니다. macOS 복구, `csrutil`, boot-args가 모두 필요하지 않습니다.

## M1 또는 M2 Mac

vphone 3.0은 M1이나 M2에서 실행되지 않습니다. 이러한 Mac에서는 2.x 릴리스를 계속 사용하세요. 2.x 릴리스는 계속 다운로드할 수 있습니다. [다운로드](downloads.md#2x-버전)를 참고하세요. 2.x 릴리스에는 SIP 완화가 필요하며, 방법은 [2.21 설명서의 호스트 설정](https://github.com/Lakr233/vphone-cli/blob/2.21.0/Documents/ko/get-started/host-setup.md)에 있습니다.

## Mac 확인

`vphone-hv`는 `VPhone.bundle/Contents/MacOS`에 포함되어 있으며 공개 권한 `com.apple.security.hypervisor`만 가집니다. 모든 머신이 이 프로그램으로 실행됩니다. `vm create`, `vm launch`, DFU 복원, 템플릿 준비, Launchpad의 **New Machine**(새 머신)이 모두 해당합니다.

이 Mac에서 시작할 수 있는지 확인합니다.

```sh
vphone-cli host preflight
```

Mac이 M1 또는 M2 칩을 탑재했거나, macOS가 15.2보다 오래되었거나, Mac 자체가 가상 머신이거나, `vphone-hv`에 권한이 없으면 사전 점검이 실패합니다.

## 관리자 암호

IPSW에서 머신을 만들 때는 `cfw install`이 게스트 디스크를 root로 마운트하므로 관리자 암호를 한 번 묻습니다. Launchpad는 이 작업을 도우미를 통해 수행합니다. 기존 템플릿에서 머신을 복제할 때는 게스트 패치를 재정의하지 않는 한 root 권한이 필요하지 않으며, 머신을 실행할 때도 필요하지 않습니다.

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

## 함께 보기

- [빠른 시작](quick-start.md)
- [다운로드](downloads.md)
- [가상 머신 생성 및 실행](../machines/create-and-run.md)
- [문제 해결](../help/troubleshooting.md)

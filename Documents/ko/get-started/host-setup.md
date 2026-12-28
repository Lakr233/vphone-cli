# 호스트 설정

Mac에서 vphone을 실행할 수 있는지 확인합니다. 호스트 보안 설정은 바꾸지 않습니다. 시스템 무결성 보호(SIP)는 완전히 활성화된 상태로 유지되며, macOS 복구 단계, `csrutil`, boot-args가 모두 필요하지 않습니다.

## 요구 사항

- Apple Silicon Mac. vphone은 M1, M2, M3, M4, M5, M6에서 확인되었습니다.
- macOS 26 이상(테스트 및 지원 대상이며, 이전 macOS 버전의 오류는 지원되지 않습니다).
- 물리 Mac. `vphone-hv`는 macOS 가상 머신 안에서 실행되지 않습니다.

## M1 Mac

M1에서는 vphone 3.3.0 이상이 필요합니다. 그 이전의 3.x 릴리스는 M1에서 시작을 거부합니다.

메모리는 16GB를 권장합니다. 8GB Mac에서는 머신에 4GB를 할당하고(`--memory 4096`) 한 번에 하나만 실행하세요. 부하가 높으면 iOS가 앱을 종료할 수 있습니다.

## Mac 확인

모든 머신은 `vphone-hv`에서 실행됩니다. `vphone-hv`는 `VPhone.bundle/Contents/MacOS`에 포함되어 있으며 공개 권한 `com.apple.security.hypervisor`만 가집니다. 이 Mac에서 시작할 수 있는지 확인합니다.

```sh
vphone-cli host preflight
```

Mac의 macOS가 15.2보다 오래되었거나, Mac 자체가 가상 머신이거나, `vphone-hv`에 권한이 없으면 사전 점검이 실패하며, 지원되지 않는 macOS 26 미만 버전에서는 경고를 출력합니다. Launchpad도 macOS 26 미만에서는 실행할 때마다 안내 알림을 표시합니다.

## 관리자 암호

`vphone-cli`는 `sudo` 없이 사용자 권한으로 머신을 만들고, 업데이트하고, 실행합니다. 관리자 암호나 Touch ID 확인 없이 작업하려면 `VPhone.bundle`을 내려받아 `VPhone.bundle/Contents/MacOS/vphone-cli`를 직접 실행하세요([가상 머신 생성 및 실행](../machines/create-and-run.md) 참고).

Launchpad는 권한 도우미를 설치하거나 권한이 필요한 작업을 승인할 때 관리자 암호나 Touch ID를 요청합니다. 이유는 다음과 같습니다.

- Launchpad가 시작한 게스트는 Launchpad의 마이크, 카메라, 위치 권한을 사용합니다. 그래서 Launchpad는 사용자 권한으로 실행되는 다른 프로그램이 번들을 바꿔치기해 그 권한을 빌려 쓰지 못하도록 코어 번들을 root 소유 폴더 `/Library/Application Support/vphone-launchpad/Bundles`에 보관합니다.
- 대신 Developer ID 서명을 확인하려면 공증된 `VPhone.bundle`이 필요합니다. 이 번들에는 펌웨어와 시스템 구성 요소를 수정하는 코드가 들어 있어 백신 소프트웨어가 오탐할 수 있으므로, 애드혹 서명 상태를 유지합니다.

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

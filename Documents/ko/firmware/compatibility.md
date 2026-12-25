# 펌웨어 호환성

어떤 게스트 펌웨어와 cloudOS 조합이 부팅되는 것으로 확인되었는지 정리합니다. 새 머신에 사용할 릴리스를 고르기 전에, 또는 생성에 실패해서 그 조합이 테스트된 적이 있는지 알고 싶을 때 확인하세요. 현재 번들로 얻은 결과만 보려면 [3.x 결과](#3x-결과)를 참고하세요.

현재 카탈로그가 이 Mac에서 제공하는 항목을 보려면 다음을 실행합니다.

```sh
vphone-cli fw catalog
```

## 테스트된 환경

다음은 네이티브 JB 파이프라인으로 처음부터 끝까지 실행한 기록입니다. 날짜가 없거나 2026-12-19 이전인 행은 3.0보다 앞선 결과입니다. 그 시기의 다른 결과는 [레거시 펌웨어 결과](../legacy/firmware-results.md)에 있습니다.

| 검증 | iPhone 복원 IPSW | PCC/cloudOS IPSW | 관찰된 결과 |
| --- | --- | --- | --- |
| PR #486 | `17,3_26.6.2_23G90` | `26.4-23E5207q` | JB 패치, 복원, CFW, 부팅, vphoned ping |
| PR #486 | `17,3_27.0_24A435` | `26.4-23E5207q` | JB 패치, 복원, CFW, 부팅, vphoned ping |
| Launchpad CLI | `17,3_27.3_24C69` | `27.2-24B115` | standard 프리셋(2026-12-16): cloudOS 27.2 시드 커널 기반 kernelcache 믹스, 복원, CFW, 초기 설정, 부팅, vphoned; 홈 화면, 설정, Safari 및 SplashBoard `type 16` `.ktx` 읽기를 게스트 스크린샷으로만 확인(`26.4-23E5207q`에서도 `dyld-boot-iomfb_swapend` 및 `system-backboardd-boot-wirelessperception_lookup`과 함께 확인) |
| Launchpad CLI | `17,3_27.0.1_24A446` | `27.2-24B115` | standard 프리셋(2026-12-01): cloudOS 27.2 시드 커널 기반 kernelcache 믹스, 복원, CFW, 부팅, vphoned; 556개의 type 16 파일 열기 및 SplashBoard 스냅샷 `files.read` 확인; standard 프리셋 전용 |
| 연구용 보드 | `17,3_26.6_23G71` | `26.6-23G71` | CLI에서 standard 및 Minimal 프리셋, Launchpad에서 standard(2026-10-20): 디바이스 트리와 SEP 변환, kernelcache 믹스, 복원, CFW, 부팅, vphoned ping |
| 연구용 보드 | `17,3_26.5_23F77` | `26.5-23F75` | CLI에서 standard 프리셋(2026-10-20): 임시 cloudOS 복원으로 얻은 GPU 드라이버, kernelcache 믹스, 복원, CFW, 부팅, vphoned ping |
| 연구용 보드 | `17,3_26.4_23E246` | `26.4-23E244` | CLI에서 standard 프리셋(2026-10-20): 임시 cloudOS 복원으로 얻은 GPU 드라이버, kernelcache 믹스, 복원, CFW, 부팅, vphoned ping |
| 연구용 보드 | `Apple_Vision_Pro_27.2.1_24N124` | `27.2-24B115` | CLI에서 `visionos` 프리셋(2026-12-23): cloudOS 27.2 커널 기반 kernelcache 믹스, 복원, CFW, 부팅, vphoned. VM 윈도우에 홈 보기가 표시되고, 설정에서 클릭과 드래그 스크롤이 작동함. cloudOS 26.4에서는 윈도우에 아무것도 표시되지 않음 |
| 연구용 보드 | `Watch7,18_27.2_24S116` | `27.2-24B115` | Launchpad의 CLI에서 `watchos` 프리셋(2026-11-24): cloudOS 27.2 커널 기반 watch kernelcache 믹스, 복원, CFW, 부팅, vphoned ping |
| 연구용 보드 | `Watch7,18_26.4_23T240` | `26.4-23E244` | CLI와 Launchpad에서 `watchos` 프리셋(2026-10-20): watch kernelcache 믹스, 복원, 부팅, vphoned ping |
| 연구용 보드 | `11,6_18.7.2_22H124` | `18.7.2-22H43` | CLI에서 Minimal 프리셋(2026-10-21): 임시 cloudOS 복원으로 얻은 GPU 드라이버, macOS 15.6.1의 kmutil이 ssh로 링크한 iOS 18 kernelcache 믹스, 복원, 부팅, vphoned ping. 화면, 잠금 화면, 잠금 해제, 홈 스와이프 확인. 2026-12-23에 macOS 27.3.1 호스트에서도 확인: `vphone-cli`가 macOS 15.6.1의 kmutil을 직접 받아 ssh 없이 믹스를 링크, 복원, 부팅, vphoned. 설정 지원, 설정 앱, Safari 확인 |
| 연구용 보드 | `11,6_18.1_22B83` | `18.1-22B83` | CLI에서 Minimal 프리셋(2026-10-21): 임시 cloudOS 복원으로 얻은 GPU 드라이버, macOS 15.6.1의 kmutil이 ssh로 링크한 kernelcache 믹스, 복원, 부팅, vphoned. Hello 화면, 잠금 화면, 잠금 해제, 홈 스와이프 확인 |
| 연구용 보드 | `11,6_18.5_22F76` | `18.5-22F76` | CLI에서 Minimal 프리셋(2026-10-21): 임시 cloudOS 복원으로 얻은 GPU 드라이버, macOS 15.6.1의 kmutil이 ssh로 링크한 kernelcache 믹스, 복원, 부팅, vphoned. 잠금 화면, 잠금 해제, 홈 스와이프 확인 |
| 연구용 보드 | `11,6_18.6_22G86` | `18.6-22G86` | Launchpad CLI에서 standard 프리셋(2026-10-24): kernelcache 믹스(캐시 사용), 복원, CFW, 부팅, vphoned, Hello 화면. 두 Frida 패치를 허용한 상태에서 Frida 17.24.3 attach, spawn, Interceptor, Stalker |

### 사용할 cloudOS

해당 릴리스에 대해 `fw catalog`가 권장하는 cloudOS를 사용하세요.

| 게스트 릴리스 | cloudOS |
| --- | --- |
| iOS 18.6.2, 26.0, 26.1 | 26.1 |
| iOS 26.2 | 26.2 |
| iOS 26.3 | 26.3 |
| iOS 26.4 이상과 그 밖의 대부분의 게스트 | 26.4 베타(`26.4-23E5207q`) |
| iOS 27.0 이상의 iPhone17,3(27.0 베타와 RC 제외) | 27.2(`27.2-24B115`) |
| 27.2 이상의 Apple Vision Pro와 Apple Watch | 27.2(`27.2-24B115`) |
| watchOS 26(26.4 이상)의 Apple Watch | 26.4(`26.4-23E244`) |
| HomePod 소프트웨어 26.5 | 26.5(`26.5-23F75`) |
| iPhone11,6 | 해당 릴리스 자체의 cloudOS |

26.4 베타는 게스트의 커널, SEP, 디바이스 트리가 유래하는 식별 정보인 `vphone600ap`를 포함한 가장 최신 cloudOS이며, `vphone-cli` 외에는 아무것도 필요하지 않습니다. 다음 세 게스트에는 대신 27.2가 필요합니다.

- iOS 27은 SplashBoard 스냅샷과 같은 decmpfs `type 16`(LZ4) 파일을 쓰는데, 26.4 커널은 이를 열지 못합니다(`EIO`). 26.4 커널로 만든 iPhone17,3은 이를 읽으려면 다시 만들어야 합니다.
- visionOS 27.2의 Apple Vision Pro는 cloudOS 26.4에서 윈도우에 아무것도 표시되지 않습니다.
- Apple Watch는 watchOS kext로 다시 빌드한 커널로만 부팅하며, 레시피는 cloudOS 26.4(23E244)와 27.2의 커널에 있습니다. 이후 watchOS는 같은 메이저 버전에서 가장 최신 것을 사용합니다.

그 이후의 모든 cloudOS에는 PCC 보드와 `vresearch101ap`만 있습니다. `SupportedProductTypes`에서 `iPhone99,11`이 빠졌고, `kernelcache.*.vphone600`, `sep-firmware.vphone600`, `DeviceTree.vphone600ap`도 없습니다. 이런 cloudOS에서는 연구용 보드가 그 역할을 대신합니다(Research Board 패치 세트).

- `fw patch`는 연구용 보드의 디바이스 트리와 SEP를 vphone600용으로 바꾸고, 해당 kernelcache의 레시피에 따라 vphone600 가상화 kext를 넣어 kernelcache를 다시 빌드합니다.
- KDK 추출과 링크 모두 사용자 권한으로 실행되며, 링크에는 그 kernelcache를 빌드할 때 사용된 kmutil을 씁니다(`vphone-cli fw kernelcache`). [kernelcache 레시피](../../../VPhoneExecutable/VPhoneVirtualization/Resources/kernelcache_recipes/README.md)와 [펌웨어 준비](firmware-preparation.md)를 참고하세요.
- `fw prepare`는 레시피가 없는 cloudOS를 거부합니다.
- `fw catalog`는 iPhone 릴리스 자체의 cloudOS(릴리스보다 새롭지 않으면서 레시피가 있는 가장 최신 cloudOS)를 권장 cloudOS 옆에 표시하며, Launchpad는 이를 **Firmware** 아래에서 제공합니다.

iOS 또는 iPadOS 27 이상의 Minimal 프리셋은 cloudOS 26 커널에서 동작하지 않으며, `fw prepare`와 `fw patch`가 이를 거부합니다. 카탈로그에 릴리스 자체의 cloudOS가 있으면(iPhone, iOS 27.2 이상) Launchpad가 그것을 사용하고, 없으면 standard 프리셋만 동작한다고 New Machine이 경고합니다. `vphone-cli vm create`는 권장 cloudOS를 그대로 사용하며, 자체 cloudOS가 있으면 거부 메시지가 이를 알려 줍니다.

| cloudOS | `vresearch101ap` | `vphone600ap` | kernelcache 레시피 |
| --- | --- | --- | --- |
| `26.4-23E5207q`(베타) | 예 | 예 | 필요 없음 |
| `26.4-23E244` | 예 | 아니요 | 예 |
| `26.4.1-23E254` | 예 | 아니요 | 아니요 |
| `26.5-23F75` | 예 | 아니요 | 예 |
| `26.5.2-23F83` | 예 | 아니요 | 아니요 |
| `26.6-23G71` | 예 | 아니요 | 예 |
| `26.6.1-23G82` | 예 | 아니요 | 아니요 |
| `26.7-23H20` | 예 | 아니요 | 예 |
| `27.2-24B115` | 예 | 아니요 | 예 |

cloudOS 26.7은 동작하지 않습니다. 마지막으로 시도했을 때 CFW 패치 `_vm_fault_enter_prepare`가 그 커널에서 적용 위치를 찾지 못했습니다. 아직 부팅된 적이 없습니다.

### iOS 18 게스트

iOS 18.1~18.7.2는 해당 릴리스 자체의 cloudOS에서, iPhone XS 계열 IPSW의 사용자 영역으로 실행됩니다.

- `vm create --device iPhone11,6`으로 만듭니다. 기본 프리셋은 Minimal이며, `--preset standard`는 18.6에서 확인했습니다.
- `fw catalog --device iPhone11,6`으로 릴리스 목록을 볼 수 있습니다.
- 이 커널은 kernel-first 레이아웃이며, 어떤 macOS에서든 macOS 15의 kmutil로 링크합니다([펌웨어 준비](firmware-preparation.md#믹스를-링크하는-kmutil) 참고).
- Launchpad는 이를 iPhone XS Max로 제공합니다.

18.7.2는 3.x에서 부팅되었습니다. 나머지 릴리스는 2.x에서 마지막으로 확인했습니다.

### iPhone17,3의 iOS 27.3

iOS 27.3은 각 프레임을 더 큰 구조체로 디스플레이 드라이버에 넘기는데, cloudOS 27.2의 커널은 이를 거부합니다. `VPhone.bundle` 3.3.0 이상은 모든 프레임을 변환합니다. 게스트 환경이 그보다 오래된 머신은 업데이트할 때까지 창이 검게 보입니다. [문제 해결](../help/troubleshooting.md#ios-273에서-가상-머신-창이-계속-검게-보임)을 참고하세요.

iOS 27.3.1도 같은 구조체를 사용하며 3.4.6에서 실행되었습니다. 27.4 베타도 동작할 것으로 보이지만 아직 실행해 보지 않았습니다.

watchOS, tvOS, visionOS, HomePod 소프트웨어, HomeView의 27.3.1도 이 구조체를 사용합니다. `VPhone.bundle` 3.4.6 이상은 이들의 프레임과 `minimal` 프리셋의 프레임도 변환합니다. Apple Watch 머신과 `minimal` 머신은 다시 만들어야 적용됩니다. 게스트 환경을 업데이트해도 시스템 파일은 바뀌지 않습니다.

### cloudOS 27.2의 iPhone19 모델

cloudOS 27.2의 iPhone19 모델은 게스트 환경이 `VPhone.bundle` 3.3.2 이하의 것이면 calaccessd 같은 시스템 서비스가 계속 충돌하면서 Apple 로고에서 멈춥니다. 3.3.3 이상으로 게스트 환경을 업데이트하세요. 머신의 데이터는 유지됩니다. 권장되는 cloudOS 26.4 베타에는 이 문제가 없습니다.

iOS 27.2의 iPhone19,4로 확인했습니다. 다른 iPhone19 모델은 수정 후 아직 실행해 보지 않았습니다.

## 3.x 결과

각 버전의 릴리스 노트에서 가져온 결과입니다. 3.3.3과 3.4.0은 macOS 27.3.1을 실행하는 M4 및 M1 Mac에서 실행했고, 3.4.6은 macOS 27.3.1을 실행하는 M4 Mac에서 실행했습니다. 모두 macOS 26 이하에서는 테스트하지 않았습니다.

| 게스트 | 릴리스 | 마지막으로 실행한 버전 |
| --- | --- | --- |
| iPhone17,3 | cloudOS 27.2의 iOS 27.3.1 | 3.4.6 |
| iPhone17,3 | iOS 26.6.2 | 3.4.6 |
| iPhone19,4 (iPhone Duo) | iOS 27.3.1 | 3.4.6 |
| iPhone19,4 (iPhone Duo) | cloudOS 27.2의 iOS 27.2 | 3.4.0 |
| iPhone19,4 (iPhone Duo) | cloudOS 26.4의 iOS 27.1 | 3.3.3 |
| iPhone17,2 | iOS 26.5 | 3.3.3 |
| iPhone(모델 기록 없음) | iOS 18.6.2, 27.0.1, 27.2 | 3.3.2 |
| iPad (iPad16,1) | iPadOS 27.3.1 | 3.4.6 |
| Apple TV 4K | tvOS 26.6 | 3.4.0 |
| Apple TV 4K (AppleTV14,1) | tvOS 27.3.1 | 3.4.6 |
| Apple TV HD (AppleTV5,3) | tvOS 26.6.1 | 3.4.6 |
| HomePod mini (AudioAccessory5,1) | HomePod 소프트웨어 27.3.1 | 3.4.6 |
| HomeView (HomeAccessory17,1) | 27.3.1, 초기 설정은 건너뜀 | 3.4.6 |
| Apple Watch (Watch7,18) | cloudOS 27.2의 watchOS 27.3.1, 페어링 화면까지 | 3.4.6 |
| Apple Vision Pro | cloudOS 27.2의 visionOS 27.3.1 | 3.4.6 |

## 다른 iPhone 모델

iPhone17,3 이외의 모델은 [다른 iPhone 모델](iphone-models.md)에서 설명합니다. 다음 모델은 cloudOS `26.4-23E5207q`에서 [2.x로 마지막으로 확인](../legacy/firmware-results.md#다른-iphone-모델)했으며, 3.x로 실행한 기록은 없습니다.

- iOS 26.6.2의 iPhone18,1 (iPhone 17 Pro)
- iOS 27.0.1의 iPhone18,2 (iPhone 17 Pro Max)
- iOS 27.0.1의 iPhone19,2 (iPhone 18 Pro)

### iOS 27의 iPhone18,1 및 iPhone18,2

이 기기에는 `kernel-boot-shared_region_size` 패치가 필요합니다([이슈 #596](https://github.com/Lakr233/vphone-cli/issues/596), 27.0 및 27.0.1). iOS 27 기반에서는 `standard` 프리셋이 이 패치를 켭니다. 이 기기의 dyld 공유 캐시는 cloudOS 26.4 커널의 공유 영역보다 크며, 패치가 그 영역을 넓힙니다.

패치가 없으면 `cfw install`은 launchd가 `Library not loaded: /usr/lib/libSystem.B.dylib`로 패닉하는 게스트를 남기지 않고 해당 캐시를 거부합니다. 패치를 켜 두거나, iOS 27에는 iPhone17,3을 사용하거나, 이 기기에서는 iOS 26을 사용하세요.

## iPadOS

iPad 게스트는 [iPadOS 게스트](ipados.md)에서 설명합니다. iPadOS 27.0.1은 3.4.0에서, 27.3.1은 3.4.6에서 실행되었습니다. cloudOS `26.4-23E5207q`의 iPadOS 26.6.2를 사용하는 iPad16,1은 [2.x로 마지막으로 확인](../legacy/firmware-results.md#ipados)했습니다.

## Apple TV, HomePod, HomeView

tvOS 27.0(24J361), tvOS 27.2 베타(24K120), tvOS 27.3.1(24K330), HomeView 소프트웨어 27.2(24V514)의 OTA는 페이로드를 LZRAVEN으로 압축하며, 이를 풀 수 있는 것은 macOS 27뿐입니다. 이전 Mac에서는 `fw catalog`가 이들을 제외하고, 직접 지정하면 다운로드 전에 거부됩니다. 이때 `AppleTV14,1`의 기본값은 tvOS 26.6입니다. HomePod 소프트웨어와 27.3 이상의 HomeView 소프트웨어는 IPSW로 제공되므로 이 제한이 없습니다.

Apple TV 4K(4세대), `AppleTV18,1` / `J265AP`는 초기 구동(bring-up) 용도로만 제공되며, tvOS 27.2 베타와 tvOS 27.3.1을 사용합니다. macOS 27과 `tvos-4k` 프리셋이 필요합니다. 2.x로 마지막으로 확인했을 때 언어 화면까지 부팅했지만, 설정은 완료하지 않았습니다. [초기 구동 기록](../../../Research/Firmware/tvos_support/apple-tv-4k.md)을 참고하세요.

27.0의 HomePod mini, watchOS 26.4의 Watch7,18 같은 이전 릴리스는 [2.x로 마지막으로 확인](../legacy/firmware-results.md#macos-2662-호스트)했습니다.

모든 패치와 각 패치가 적용되는 위치는 [패치 목록](../../../Research/0_binary_patch_comparison.md)을 참고하세요.

## 함께 보기

- [펌웨어 준비](firmware-preparation.md)
- [다른 iPhone 모델](iphone-models.md)
- [iPadOS 게스트](ipados.md)
- [머신 생성 및 실행](../machines/create-and-run.md)
- [레거시 펌웨어 결과 (지원 중단)](../legacy/firmware-results.md)

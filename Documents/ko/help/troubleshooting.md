# 문제 해결

보이는 증상이나 오류 메시지를 찾은 뒤 그 아래의 해결 방법을 따르세요. 네트워크 문제는 [네트워크](../networking/overview.md)를 참고하세요.

## `host preflight`가 실패하거나 가상 머신이 시작되지 않음

vphone은 M2 칩 이상과 macOS 15.2 이상을 갖춘 물리 Mac에서만 실행됩니다. 사용하는 `VPhone.bundle`에서 사전 점검을 실행하세요.

```sh
vphone-cli host preflight
```

무엇이 부족한지 알려 줍니다. `vphone-hv`는 M1 Mac 또는 macOS 가상 머신 안에서 실행할 수 없습니다. M1에서는 2.x 릴리스를 사용하세요. [다운로드](../get-started/downloads.md#2x-버전)를 참고하세요. `com.apple.security.hypervisor` 권한이 없는 `vphone-hv`는 손상되었거나 다시 서명된 번들에서 나온 것입니다. 번들을 다시 설치하세요.

## `vm create`가 vphoned 성공을 출력했지만 실행 중인 가상 머신이 없음

정상입니다. 생성 과정은 임시 GUI 부팅을 시작해 실제 ping을 보낸 뒤, 반환하기 전에 그 부팅을 중지합니다. 사용하려면 가상 머신을 시작하세요.

```sh
vphone-cli vm launch <name>
```

`--detach`를 붙이면 vphoned가 응답하는 즉시 터미널을 되돌려받습니다. 가상 머신의 출력은 `~/Library/Logs/vphone-launchpad/<name>.log`(기본값인 `~/.vphone/machines`나 `VPHONE_LIBRARY_ROOT`가 아니라 Host Setup에서 선택한 라이브러리에 있는 가상 머신은 `<name>-<digest>.log`를 사용하며, 그 가상 머신의 이전 `<name>.log`는 Launchpad가 처음 필요로 할 때 새 이름으로 자동 이동됩니다)로 기록됩니다. 가상 머신이 종료되거나 패닉하거나 `--timeout` 안에 응답하지 않으면 명령은 1로 종료합니다. 패닉하거나 시간이 초과된 가상 머신은 `vphone-cli vm stop <name>`을 실행할 때까지 계속 실행됩니다.

## "Press home to continue"에서 멈춤

가상 머신 창의 제목 막대에 있는 홈 버튼을 클릭하세요. 현재 JB 작업 흐름은 VNC 서버를 설치하지 않습니다.

## 앱이 `EXC_GUARD` / `GUARD_TYPE_MACH_PORT`로 종료됨

커널 패치 `kernel-boot-thread_guard_violation`은 치명적인 Mach 포트 가드 전달을 막습니다. 이 패치는 iOS 16, 17 또는 18 기반에서만 적용됩니다. iOS 18 기반은 부팅하는 데 이 패치가 필요하며, 그곳에서는 모든 프리셋이 이를 켭니다. 다른 기반에서는 선택할 수 없으므로, 26.x 기반에서 이 가드에 걸리는 앱은 여전히 종료됩니다. [이슈 #291](https://github.com/Lakr233/vphone-cli/issues/291)을 참고하세요.

## iOS 27.3에서 가상 머신 창이 계속 검게 보임

`VPhone.bundle` 3.2.2 이하는 기본 조합인 cloudOS 27.2에서 iOS 27.3을 표시하지 못합니다. 게스트는 실행 중이며 게스트의 스크린샷에는 화면이 나타납니다. 3.3.0에서 수정되었습니다. 기존 머신은 데이터를 그대로 유지하며 다시 만들 필요가 없습니다. 업데이트에는 약 30초가 걸리고 디스크 여유 공간 10GB가 필요합니다.

Launchpad에서는 **Update guest environment**(게스트 환경 업데이트)를 켠 상태로 [머신을 새 버전으로 옮기세요](../get-started/downloads.md#머신을-새-시리즈로-옮기기). 머신이 이미 새 버전을 사용 중이면 머신을 정지하고 메뉴에서 **Update Guest Environment**(게스트 환경 업데이트)를 선택하세요.

터미널에서는 새 번들의 `vphone-cli`를 사용합니다.

```sh
vphone-cli vm stop myphone
vphone-cli cfw update-environment myphone
vphone-cli vm launch myphone
```

## Mac의 키보드가 게스트에서 반응하지 않음

`VPhone.bundle` 3.0부터 3.2.2까지는 모든 키 입력이 사라졌습니다. 위의 방법으로 기존 머신을 3.3.0으로 업데이트하세요. 그래도 반응이 없으면 **기기 > 하드웨어 키보드 사용**이 켜져 있는지 확인하세요.

## 복원 또는 첫 부팅 실패

- 수동 흐름에서는 `restore`가 끝날 때까지 가상 머신을 DFU 상태로 유지하세요.
- 온라인 티켓 요청이 Apple에 도달할 수 있는지 확인하세요.
- 전체 파이프라인은 **새 이름**과 도구 세부 정보를 위한 `-v`로 `vm create`를 다시 실행하세요.
- 메모리나 디스크가 부족하면 가상 머신을 동시에 여러 개 만들지 마세요.
- iPhone IPSW와 PCC 이미지를 조합하기 전에 [펌웨어 호환성](../firmware/compatibility.md)을 확인하세요.

## 게스트는 부팅되지만 생성 중에 vphoned가 응답하지 않음

첫 부팅 확인은 300초 후 시간 초과됩니다. 새로 복원한 게스트는 첫 헤드리스 부팅에서 vphoned를 띄우지 못할 수 있으므로, 생성 과정에서는 GUI 부팅을 사용합니다. 성공 표시가 무엇을 확인하는지는 [생성 및 실행](../machines/create-and-run.md)을 참고하세요.

## `Mounting the guest volume … did not finish`

가상 머신 생성, `cfw install`, `cfw update-environment`는 디스크 이미지에서 게스트 볼륨을 마운트합니다. macOS는 이 이미지를 제거 가능한 볼륨으로 취급하므로, VPhone에 제거 가능한 볼륨 접근을 허용하지 않은 Mac에서는 개인정보 보호 확인 창을 띄우고 누군가 응답할 때까지 마운트를 멈춰 둡니다. vphone은 120초가 지나도 끝나지 않은 마운트를 중지하고 이 오류를 보고합니다. 확인 창에서 VPhone을 허용하거나 "시스템 설정 > 개인정보 보호 및 보안 > 파일 및 폴더"에서 VPhone의 "제거 가능한 볼륨"을 켠 다음 명령을 다시 실행하세요. 원격으로만 접근하는 Mac이라면 무인으로 실행하기 전에 그 화면 앞에서나 화면 공유로 한 번 허용해 두세요.

## Xcode나 Instruments에서 게스트가 오프라인으로 표시됨

게스트가 전혀 표시되지 않으면 먼저 연결해야 합니다. [Xcode와 Finder](../machines/xcode-and-finder.md)를 참고하세요.

CoreDevice는 게스트를 유선 기기로 페어링하지만, 어떤 프로그램이 터널을 붙잡고 있는 동안에만 터널을 유지합니다. 터널이 없으면 `xcrun xctrace list devices`는 게스트를 "Devices Offline" 아래에 표시하고, `xctrace record --device <UDID>`는 기기가 부팅되기를 기다리다가 약 30초 후 포기합니다. Instruments는 네트워크 기기에만 연결을 제안하며 유선 기기에는 제안하지 않습니다.

게스트가 실행되는 동안 `vphone-hv`가 터널을 열어 두게 하세요.

- 가상 머신 창에서 **Diagnostics > Keep Developer Tunnel Open**을 선택합니다. 바로 적용되며 머신에 저장됩니다.
- 또는 터미널에서 다음을 실행합니다.

  ```sh
  vphone-cli vm config <name> --developer-tunnel on
  ```

  다음 시작부터 적용됩니다. `vm info`는 이 설정을 `developer tunnel`로 표시합니다.

vphoned가 응답하면 `vphone-hv`가 게스트를 대상으로 `/usr/bin/devicectl`을 실행하고, 종료될 때마다 다시 시작합니다. `/usr/bin/devicectl`이 없는 Mac에서는 가상 머신 로그에 `[developer-tunnel]` 줄이 한 번 표시되고 터널은 유지되지 않습니다.

이 설정이 없는 bundle에서는 대신 터미널에서 터널을 유지할 수 있습니다. `vphone-cli vm info <name>`에서 게스트의 UDID를 확인한 뒤 다음 명령을 계속 실행해 두세요.

```sh
/usr/bin/devicectl device notification observe --device <UDID> \
  --name com.vphone.keepalive --session-timeout 3500 --timeout 3600
```

`--session-timeout`은 `--timeout`보다 작아야 합니다. 명령은 한 시간 후 종료되므로 그때 다시 실행하세요.

터널이 연결된 뒤 1분 정도는 `xctrace record --attach`가 `Cannot find process matching name` 또는 `Cannot find process for provided pid`로 실패할 수 있습니다. 잠시 기다린 뒤 다시 시도하세요.

## 함께 보기

- [호스트 설정](../get-started/host-setup.md)
- [생성 및 실행](../machines/create-and-run.md)
- [펌웨어 호환성](../firmware/compatibility.md)

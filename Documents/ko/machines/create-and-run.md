# 가상 머신 생성 및 실행

터미널에서 `vphone-cli`로 가상 머신을 만들고, 시작하고, 중지합니다. Launchpad 없이 작업하거나, 가상 머신 생성을 스크립트로 처리하거나, 과정의 한 단계를 다시 실행해야 할 때 이 페이지를 사용하세요.

가상 머신은 `~/.vphone/`에 저장됩니다. 전체 명령은 `vphone-cli <group> --help`로 확인하세요.

## 가상 머신 만들기

iPhone17,3 복원 IPSW와 호환되는 PCC/cloudOS IPSW가 로컬 경로나 URL로 필요합니다. 지금까지 검증된 조합은 [호환성](../firmware/compatibility.md)에 있습니다.

```sh
vphone-cli host preflight
vphone-cli vm create myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
```

생성은 준비, 펌웨어 패치, 온라인 DFU 복원, 호스트에서 마운트한 CFW 설치, 첫 GUI 부팅 순서로 진행됩니다.

- 복원 티켓을 받기 위해 네트워크 연결이 필요합니다.
- `vm create`는 `sudo` 없이 사용자 권한으로 실행됩니다. root 권한 없이 게스트 디스크를 마운트하고, 디스크를 마운트 해제한 뒤 게스트 파일의 소유자와 모드를 이미지에 다시 기록합니다.
- 기본 가상 디스크 크기는 64 GB입니다.

성공하면 `[+] First boot: vphoned ping succeeded.`와 `CFW VM created; vphoned connected. Guest user environment is untouched.`가 출력되며 끝납니다. 그런 다음 가상 머신은 중지됩니다.

### 옵션

| 옵션 | 효과 |
| --- | --- |
| `--iphone-version`, `--iphone-build` | `--iphone-source`를 넘기는 대신 `fw prepare`처럼 `--device`(기본값 iPhone17,3)에 맞는 iPhone IPSW를 찾습니다. |
| `--cloudos-source` 생략 | `fw catalog`에 표시되는 대로, 카탈로그가 해당 릴리스에 권장하는 cloudOS를 사용합니다. |
| `--disk-size` | 가상 디스크 크기(GB, 기본값 64). |
| `--preset` | 패치 프리셋 이름 또는 프리셋 plist 경로(기본값 `standard`). 각 프리셋이 적용하는 패치는 `fw patches`로 확인하세요. |
| `--cpu` | CPU 코어 수(기본값 8). |
| `--memory` | 메모리(MB, 기본값 8192). |
| `--network` | `nat`(기본값), `tunnel`, `none`. |
| `--unlock-at-startup` | `on` 또는 `off`(기본값). |
| `--no-template` | 템플릿에서 복제하지 않고 가상 머신을 단독으로 만듭니다. |
| `--skip-first-boot` | 마지막 부팅을 생략합니다. 호출하는 쪽에서 가상 머신을 직접 부팅할 때 사용합니다. |
| `--bootstrap roothide` | 첫 부팅 중에 패키지 환경을 설치합니다. [패키지 환경](package-environment.md)을 참고하세요. |
| `--krw` | 게스트의 프로그램이 커널 메모리를 읽고 쓸 수 있게 합니다(연구용). iPhone과 iPad만 지원합니다. [커널 읽기와 쓰기](#커널-읽기와-쓰기)를 참고하세요. |
| `--keep-artifacts` | 준비 과정에서 만든 큰 복원 트리를 보존합니다. 디스크 공간이 중요하면 생략하세요. |

`--cpu`, `--memory`, `--network`, `--unlock-at-startup`은 새 가상 머신에 같은 이름의 `vm config` 설정을 지정합니다.

### 템플릿

기본적으로 파이프라인은 [템플릿](../storage/templates.md)을 만들고 그 템플릿에서 가상 머신을 복제합니다. 이후 옵션이 같은 `vm create`는 다시 복원하지 않고 그 템플릿에서 복제합니다.

### 패치와 펌웨어 준비

펌웨어 작업 흐름에는 모드가 하나뿐입니다. 부트 체인과 게스트 시스템을 패치하고 vphoned를 설치하며, 사용자 환경은 비워 둡니다. Sileo, apt, TrollStore, SSH 서버, VNC 서버는 설치하지 않습니다. 적용할 패치는 패치 프리셋이 선택하며, `vphone-cli fw set-patches`에 `--block` 또는 `--allow`를 지정하면 개별 패치를 끄거나 켤 수 있습니다.

패치하기 전에 생성 과정에서 펌웨어를 준비합니다. 임시 cloudOS 복원으로 GPU 드라이버를 얻고, vphone600 구성 요소가 없는 cloudOS에는 다시 빌드한 kernelcache가 필요합니다. [펌웨어 준비](../firmware/firmware-preparation.md)를 참고하세요. 목록 하나로 여러 머신을 만들려면 [여러 머신 만들기](../storage/many-machines.md)를 참고하세요.

### 커널 읽기와 쓰기

`vm create --krw`는 보안 연구를 위한 옵션입니다. [libvmapplekrw](https://github.com/owngoal-dev/libvmapplekrw)를 게스트의 커널에 링크하고, 그 명령과 libkrw용 플러그인을 설치합니다.

```sh
vmapplekrw info                    # 커널의 위치와 슬라이드
vmapplekrw kr64 <address>          # 64비트 읽기
vmapplekrw kw64 <address> <value>  # 64비트 쓰기
```

이미 공격자가 장악한 커널을 가정한 것이며, 커널의 보호 기능은 하나도 끄지 않습니다. 보호된 페이지에 쓰면 실제 기기처럼 게스트에서 커널 패닉이 발생합니다. 매핑되지 않은 주소에 접근해도 마찬가지입니다.

- `standard`, `experimental`, `minimal` 프리셋과 `fw catalog`가 iPhone 또는 iPad용으로 제시하는 모든 cloudOS에서 사용할 수 있습니다.
- 커널은 Apple이 사용한 것과 같은 도구로 링크해야 합니다. Mac에 없으면 처음 한 번 약 1 GB를 다운로드합니다.
- `--krw`를 지정한 가상 머신은 이 옵션 없이 만든 템플릿에서 복제되지 않으며, 그 반대도 마찬가지입니다.
- 게스트의 다른 프로그램도 사용할 수 있습니다. 이런 가상 머신에는 개인 데이터를 두지 마세요.
- Launchpad에서 iPhone 또는 iPad 가상 머신을 만들 때는 **새로운 머신 > 고급 옵션 > 패치 > 프리셋 옵션**에서 **Kernel read and write (libvmapplekrw)**를 켤 수 있습니다.

이미 있는 가상 머신에 추가하려면 가상 머신을 중지한 뒤 다음을 실행하세요.

```sh
vphone-cli fw set-patches myphone --allow kernel-exp-vmapplekrw_kext --allow system-vmapplekrw-exp-tools
vphone-cli cfw update-kernel myphone
vphone-cli cfw update-environment myphone
```

`fw set-patches`는 해당 가상 머신의 이전 `--allow` 및 `--block` 선택을 대체하므로, 유지할 항목은 다시 지정하세요. `minimal` 프리셋을 사용하는 가상 머신은 이 방법으로 바꿀 수 없으므로 새로 만드세요.

## 시작 및 중지

```sh
vphone-cli vm launch myphone  # start the VM window and keep it running
vphone-cli vm launch myphone --detach  # start it in its own session and return once vphoned answers
vphone-cli vm stop myphone    # run from another terminal to stop it
```

`vm launch`는 vphoned를 기다리지 않습니다. 가상 머신 창과 메뉴에서 홈 버튼과 전원 버튼, 앱 설치, 파일 탐색을 사용할 수 있습니다. `vm launch --headless`는 가상 머신 창과 메뉴 막대 없이 부팅합니다.

`vm launch --enable-feature phyrw`(및 `boot --enable-feature phyrw`)는 이번 실행에 한해 옵트인 `HVC #0` 물리 메모리 인터페이스(`libvmapplephyrw`)를 켭니다. 게스트는 페이지 테이블, PPL, SPTM, KTRR을 우회해 물리 RAM과 연결된 MMIO 레지스터를 읽고 쓸 수 있으며 커널 배치 메타데이터를 조회할 수 있습니다. 기본값은 꺼짐이며 `config.plist`나 패치 매니페스트에 저장되지 않고 `--dfu`와 함께 사용할 수 없습니다. 게스트 도구는 필요할 때 `make -C VPhoneGuestComponents libvmapplephyrw`로 빌드할 수 있습니다.

Launchpad에서는 중지된 머신 인스펙터의 **일반 > 고급**에서 시작하기 전에 **물리 메모리 접근** 스위치를 켤 수 있습니다(이번 부팅에만 적용되며 `--enable-feature`를 지원하는 코어 번들이 필요하고 `config.plist`에는 저장되지 않습니다). 스위치를 켠 뒤에도 `vmapplephyrw`는 직접 빌드해 게스트로 복사해서 실행해야 합니다.

iPhone, iPad, Apple Watch 게스트를 기기 본체와 함께 보려면 **기기 > 디스플레이 > 기기 프레임 표시**를 선택하세요. 실제 기기처럼 본체의 둥근 모서리가 화면의 네 귀퉁이를 잘라 냅니다. 구형 iPhone의 무음 스위치를 제외한 본체의 버튼을 사용할 수 있으며, 실제 버튼을 누르고 있는 만큼 마우스로 누르고 있으면 됩니다. 본체를 드래그하면 창이 이동합니다.

게스트에 입력하려면 가상 머신 창을 클릭하고 Mac의 키보드를 사용하세요. 첫 키를 누르면 키보드를 연결한 iPhone처럼 게스트가 화면 키보드를 숨깁니다. **기기 > 입력 > 소프트웨어 키보드 전환**을 선택하면 다시 나타납니다. Mac의 키보드를 게스트에서 쓰지 않으려면 **기기 > 입력 > 하드웨어 키보드 사용**을 끄고 가상 머신을 다시 시작하세요.

`vm launch --detach [--timeout <seconds>]`는 가상 머신을 자체 세션에서 시작하므로 터미널을 닫아도 멈추지 않으며, vphoned를 기다립니다. `pid <n>`과 `log <path>`를 출력하고, 가상 머신의 출력을 `~/Library/Logs/vphone-launchpad/<name>.log`(기본값이 아닌 라이브러리에서는 `<name>-<digest>.log`. 시작할 때마다 비워지며, `vphone-launchpad-cli vm log <name>`가 읽는 파일입니다)에 덧붙인 뒤 `vphoned answered after <n>s`를 출력하고 0으로 종료합니다. 가상 머신이 먼저 종료되거나, 로그에 커널 패닉이 표시되거나, vphoned가 응답하기 전에 `--timeout`(기본값 300)이 지나면 1로 종료합니다. 패닉이나 타임아웃이 발생하면 가상 머신은 계속 실행되므로 `vphone-cli vm stop <name>`으로 중지하세요. 이미 사용 중인 머신은 거부되어 1로 종료하며, `--detach`는 `--dfu`와 함께 사용할 수 없습니다.

iPhone Duo 게스트에는 외장 디스플레이를 연결할 수 있습니다. **기기 > 디스플레이 > 외장 디스플레이**를 선택하세요. 외장 디스플레이에는 게스트의 화면이나 앱이 외장 디스플레이용으로 제공하는 내용이 표시됩니다. iOS 27 SDK로 빌드한 앱은 `UISceneAccessory`로 그 내용을 등록해야 하며, iOS 27.2 테스트에서는 등록해도 미러링되는 경우가 많았습니다.

다음은 모두 게스트를 정상적으로 종료합니다(vphoned `system.shutdown`).

- 가상 머신 창 닫기
- ⌘Q
- `vm stop`
- `vm launch`를 실행한 터미널에서 Control-C

가상 머신은 게스트가 멈추면 종료되며, 15초가 지나도 멈추지 않으면 그때 종료됩니다. DFU 상태이거나 아직 시작 중인 게스트처럼 vphoned가 응답할 수 없는 게스트는 전원을 뽑은 것처럼 즉시 꺼집니다. Control-C를 한 번 더 누르면 기다리지 않고 끕니다.

`vm stop`은 머신 자신의 프로세스인 `vphone-hv`만 종료합니다. 크기를 측정하는 Launchpad, Spotlight, 백업 도구처럼 디스크를 열고 있는 다른 프로그램은 이름만 표시하고 그대로 둡니다. 그런 다음 `vm stop`은 머신의 파일, 제어 소켓, 시작 잠금이 해제될 때까지 약 3초 기다립니다. `stopped`를 출력하고 0으로 종료하거나, 아직 해제되지 않은 것을 표준 오류에 표시하고 1로 종료합니다.

## SSH Ramdisk

중지된 머신을 영구 가상 디스크와 SEP가 연결된 독립 SSH Ramdisk(`rd=md0`)로 부팅하면 iOS가 실행되지 않은 상태에서 System(`/mnt1`), Data(`/mnt2`), Preboot(`/mnt6`), xART(`/mnt7`)를 확인하거나 수정할 수 있습니다.

```sh
vphone-cli vm launch myphone --ramdisk [--ipsw /path/to/Restore.ipsw] [--ssh-port <port>] [--headless] [--detach]
```

- Ramdisk 이미지는 `~/.vphone/ipsws`에 있는 일치하는 로컬 IPSW(또는 `--ipsw`로 지정한 경로)에서 필요 시 추출되어 `~/.vphone/ramdisks/`에 캐시됩니다.
- `--headless`를 지정하지 않으면 `vphone-hv`가 Ramdisk에 연결된 내장 터미널 창을 엽니다. `--detach`를 지정하면 SSH 배너를 기다린 뒤 접속 명령을 출력합니다.
- Launchpad에서도 **SSH Ramdisk로 시작**(`⇧⌘↩`)으로 동일한 흐름을 실행할 수 있으며, 로컬 IPSW가 없으면 파일 선택 창이 열리고 준비가 완료되면 내장 SSH 터미널이 열립니다.
- 인증에는 자동 생성된 Ed25519 키 `~/.vphone/ssh/id_ed25519`(및 `~/.ssh/id_*.pub`)가 사용되며, 대체 비밀번호로 `alpine`을 사용할 수 있습니다.
- Ramdisk 셸에서 `mount_filesystems`를 실행해 `/mnt1`, `/mnt2`, `/mnt6`, `/mnt7`을 마운트하고 `snaputil -l /mnt1`로 APFS 스냅샷을 확인할 수 있으며, VM을 중지하기 전에 `unmount_filesystems`를 실행하세요. 포워딩된 루프백 SSH 포트를 통해 `scp`와 `sftp`를 모두 사용할 수 있습니다.

## 제어 소켓

실행 중인 각 가상 머신은 자신의 폴더에 제어 소켓 `vphone.sock`(`~/.vphone/machines/<name>/vphone.sock`)을 둡니다. JSON 한 줄을 보내면 JSON 한 줄이 돌아옵니다. 연결은 동시에 처리되며, 창이 없는 가상 머신에도 소켓이 있습니다. 이 경우 `tap`과 `swipe`는 vphoned의 터치 주입으로 처리되고 화면 이미지는 게스트에서 가져옵니다.

`tap`, `swipe`, `key`, `screenshot` 외에도 `rpc` 요청으로 [API 레퍼런스](../../../Research/vphoned_http_api.md)에 있는 모든 vphoned 메서드를 호출할 수 있습니다.

```sh
printf '%s\n' '{"t":"rpc","method":"device.info","params":{}}' | nc -U ~/.vphone/machines/myphone/vphone.sock
```

예를 들어 `input.key`에 `{"name":"cmd+v"}`를 보내면 붙여 넣고, `input.type`은 텍스트를 입력합니다. HTTP와 WebSocket으로 접근하려면 [자동화 API](automation-api.md)를 참고하세요. 게스트의 메모리를 저장하려면 `memory.dump`를 보냅니다. [메모리 덤프](memory-dumps.md)를 참고하세요.

앱에 메모리 경고를 보내려면 메모리 경고 패치가 있는 iOS 18 이상의 게스트에서 UIKit 앱을 연 다음 **진단 > 메모리 경고 시뮬레이션**을 선택합니다. 스크립트에서는 앱이 응답할 때까지 기다린 후 `vphone-cli vm memory-warning myphone --json`을 실행하거나 `vphone.sock`으로 `memory.warning`을 보냅니다. 응답에는 경고를 처리한 앱의 이름이 들어 있습니다. 메모리 부하를 높이거나 jetsam을 시뮬레이션하지 않습니다. iOS 27.2에서 확인했습니다.

## 일시 정지 및 재개

일시 정지하면 게스트가 그 자리에서 멈춥니다. 앱, 시계, 네트워크 연결은 재개할 때까지 기다리며, 그동안 Mac의 프로세서는 쓰이지 않습니다. 게스트는 메모리를 유지하지만 가상 머신이 실행되는 동안에만 그렇습니다. 일시 정지 상태는 저장되지 않습니다.

- 가상 머신 창에서 **Device > Pause Guest**를 선택하고, 계속하려면 **Device > Resume Guest**를 선택합니다.
- 터미널에서는 `vphone-cli vm pause myphone`과 `vphone-cli vm resume myphone`을 사용합니다.
- [제어 소켓](#제어-소켓)에서는 `{"t":"pause"}`와 `{"t":"resume"}`을 보냅니다.

게스트가 일시 정지된 동안에는 다음과 같습니다.

- 화면이 어두워지고 창의 부제목에 '일시 정지됨'이 표시됩니다. 탭, 키, 포인터는 게스트에 전달되지 않으므로 재개할 때 늦게 도착하는 입력이 없습니다.
- `rpc`, `screenshot`, `push`처럼 vphoned가 필요한 요청은 실패하며 게스트가 일시 정지되었다고 알립니다.
- 일시 정지할 때 이미 진행 중이던 요청(파일 `push` 등)은 게스트를 기다립니다. 일시 정지가 2분을 넘으면 실패하므로 재개한 뒤 다시 보내세요.
- [메모리 덤프](memory-dumps.md)는 그대로 저장할 수 있습니다. 게스트는 일시 정지된 채로 있고, 덤프에는 일시 정지한 시점의 게스트가 담깁니다.

게스트가 재개되면 시계가 다시 Mac의 시간으로 맞춰집니다. 일시 정지된 가상 머신을 위의 방법 중 하나로 중지하면 먼저 재개하므로, 게스트는 정상적으로 종료됩니다. 일시 정지가 길어지면 iPhone이 오래 잠자기 상태였을 때처럼 게스트가 연결해 있던 서버의 시간 제한을 넘을 수 있습니다.

## 각 단계를 직접 실행하기

한 단계를 조사하거나 다시 실행할 때 사용합니다. `restore`가 통신하는 동안 DFU 부팅을 계속 실행해 두세요.

```sh
vphone-cli vm new myphone
vphone-cli fw prepare myphone \
  --iphone-source /path/to/iPhone17,3_Restore.ipsw \
  --cloudos-source /path/to/cloudOS.ipsw
vphone-cli fw patch myphone

vphone-cli vm launch myphone --dfu &
vphone-cli restore myphone
vphone-cli vm stop myphone

vphone-cli cfw install myphone
vphone-cli vm launch myphone
```

온라인 복원은 프로세스 안에서 티켓을 받습니다. 오프라인 복원은 `vphone-cli restore --help`에서 `--get-shsh`와 `--offline`을 확인하세요. 수동 흐름에서는 `vm create`가 수행하는 첫 부팅 ping 확인을 실행하지 않습니다.

## 함께 보기

- [템플릿](../storage/templates.md)
- [기기 이름과 시계](device-name-and-clock.md)
- [보관함과 백업](../storage/library-and-backups.md)
- [디스크 공간 공유](../storage/sharing-disk-space.md)

# Bluetooth HCI 전송

하드웨어 Bluetooth는 게스트의 `bluetoothd`에 실제 Bluetooth 컨트롤러를 제공합니다. Mac에 꽂은 USB Bluetooth 동글을 실행 중인 가상 머신 한 대에 넘겨줍니다. 게스트는 그 동글의 무선으로 검색, 페어링, 연결을 합니다. Mac의 내장 Bluetooth는 사용할 수 없습니다. 헤드셋으로의 음악 스트리밍(A2DP)은 동작합니다. 통화나 헤드셋 마이크처럼 SCO 또는 아이소크로너스 링크를 쓰는 음성 오디오는 전달하지 않습니다.

게스트의 shim은 root로 실행되는 `vphoned`만 접근할 수 있는 게스트 소켓에서 대기합니다. `vphone-hv`는 `--api-listen`과 무관하게 게스트 터널을 통해 연결하고, 게스트와 동글 사이의 모든 패킷을 전달합니다. 게스트 앱은 이 소켓에 접근할 수 없으며, 호스트 네트워크에도 아무것도 노출되지 않습니다.

iOS 26 이상의 iPhone 게스트와 표준 USB Bluetooth 동글이 필요합니다. 기본값은 꺼짐이며, 사용하지 않는 게스트는 바뀌지 않습니다.

`system-bluetoothd-cfw-btvc_le_connection`과 함께 선택할 수 없습니다. 설치 프로그램이 그 조합을 거부하므로, 필요 없는 쪽을 `fw set-patches`로 차단하세요.

## 켜기

1. 머신의 패치를 선택합니다. 충돌하는 Bluetooth 패치를 차단하고 이 전송을 허용합니다.

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-cfw-btvc_le_connection --allow system-bluetoothd-exp-hci_transport
   ```

2. 게스트 디스크에 기록합니다.

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. 머신의 하드웨어 Bluetooth를 켭니다. 만들 때 `vm create`에 `--hardware-bluetooth`를 넘겨도 됩니다.

   ```sh
   vphone-cli vm config myphone --hardware-bluetooth
   ```

동글을 꽂고 머신을 시작합니다. `vm info myphone`에 `hardware bluetooth: on`이 표시됩니다.

## 부팅할 때 동글 선택

머신이 시작되기 전에 `vphone-hv`가 USB Bluetooth 동글을 찾습니다. USB 레지스트리만 읽으며, macOS나 드라이버 또는 다른 프로세스가 사용 중인 동글은 절대 가져가지 않습니다.

- 사용 가능한 동글이 하나: 그 동글로 부팅합니다.
- 동글이 여러 개이고 하나 이상 사용 가능: 어느 것을 쓸지 창에서 묻습니다. 사용 중인 동글은 표시되지만 고를 수 없습니다.
- 동글이 없거나 모두 사용 중: Bluetooth 없이 부팅할지 창에서 묻습니다. 취소하면 머신이 시작되지 않습니다.

`--headless`로 시작한 머신은 묻지 않습니다. 정해진 순서에서 첫 번째로 사용 가능한 동글을 쓰고, 없으면 이유를 알리며 실행에 실패합니다.

Bluetooth 없이 부팅하려면 `vphone-cli vm config myphone --no-hardware-bluetooth`로 끕니다.

## 테스트한 어댑터

| 어댑터 | USB ID | Bluetooth | 테스트 내용 |
| --- | --- | --- | --- |
| UGREEN USB Bluetooth 5.3 어댑터(Actions 컨트롤러) | `10d7:b012` | 5.3 | 헤드셋 검색, 페어링, 연결 |
| 일반 CSR8510 A10 | `0a12:0001` | 4.0 | 헤드셋 검색, 페어링, 연결 |

다른 표준 USB Bluetooth 동글도 동작할 수 있지만, 실제 게스트에서 확인한 것은 이 두 가지입니다.

## 동글을 뽑았을 때

동글을 뽑으면 게스트의 Bluetooth가 멈추고 연결이 닫힙니다. 같은 동글을 다시 꽂으면 머신을 다시 시작하지 않아도 게스트가 다시 연결될 때 그 동글을 다시 사용합니다.

## TCP로 연결된 컨트롤러 사용하기

동글 대신 TCP로 H4를 주고받는 컨트롤러를 사용할 수도 있습니다. 위와 같이 하드웨어 Bluetooth를 켠 다음, 머신을 시작할 때 컨트롤러를 지정합니다.

```sh
vphone-cli vm launch myphone --bluetooth-tcp 127.0.0.1:6402
```

이 옵션은 이번 시작에만 적용됩니다. IPv6 주소는 `[::1]:6402`처럼 대괄호로 묶습니다.

> [!WARNING]
> 이 연결은 암호화되지 않으며 페어링 키도 전송됩니다. 이 Mac이나 신뢰하는 네트워크에 있는 컨트롤러를 사용하세요.

컨트롤러에 연결할 수 없어도 게스트는 Bluetooth 없이 시작되며, `vphone-hv`가 계속 연결을 시도합니다. 창으로 알려 주지는 않습니다. 이유는 `vm launch`의 출력에 있으며, `--detach`를 사용하면 출력된 경로의 로그 파일에 있습니다.

```text
[bluetooth-hci] TCP H4 127.0.0.1:6402 closed: POSIXErrorCode(rawValue: 61): Connection refused
```

iOS 27.2 iPhone 게스트와 같은 Mac에서 실행한 모의 컨트롤러로 테스트했으며, 패킷이 양방향으로 전달됩니다. 실제 컨트롤러로는 아직 테스트하지 않았습니다. RootCanal은 그대로는 사용할 수 없습니다.

## 캡처 파일

통신을 기록하려면 캡처를 켭니다. 다음 시작부터 적용됩니다.

```sh
vphone-cli vm config myphone --bluetooth-capture
```

머신이 실행되는 동안 `vphone-hv`는 게스트와 동글 사이의 모든 패킷을 머신 폴더의 `bluetooth-hci.btsnoop`에 기록합니다. Wireshark로 열 수 있습니다. 이 파일에는 페어링 키와 암호화 키를 포함한 모든 HCI 트래픽이 담기므로, 머신을 시작한 사용자만 읽을 수 있습니다(모드 0600). 파일은 머신을 시작할 때마다 새로 만들어지고, 같은 실행 중 게스트를 재부팅해도 이어서 기록됩니다. 캡처는 `--no-bluetooth-capture`로 끕니다. 캡처가 꺼져 있으면 파일을 쓰지 않습니다.

## 끄기

1. 원래 패치로 되돌리고 이 전송을 차단합니다.

   ```sh
   vphone-cli fw set-patches myphone --block system-bluetoothd-exp-hci_transport --allow system-bluetoothd-cfw-btvc_le_connection
   ```

2. 게스트에 기록합니다.

   ```sh
   vphone-cli cfw update-environment myphone
   ```

3. 하드웨어 Bluetooth를 끕니다.

   ```sh
   vphone-cli vm config myphone --no-hardware-bluetooth
   ```

원본 `bluetoothd`가 복원되고 전송 라이브러리가 게스트에서 제거됩니다.

구현은 [`Research/Guest/bluetooth_hci_transport.md`](../../../Research/Guest/bluetooth_hci_transport.md)를 참고하세요.

## 함께 보기

- [가상 머신 생성 및 실행](create-and-run.md)
- [패키지 환경](package-environment.md)

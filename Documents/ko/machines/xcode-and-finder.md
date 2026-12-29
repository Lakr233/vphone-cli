# Xcode와 Finder

실행 중인 게스트를 USB/IP로 Mac에 연결하면 macOS는 케이블로 연결한 iPhone처럼 게스트를 다루며, Finder, Xcode, `xcrun devicectl list devices`에서 사용할 수 있습니다. 게스트의 USB 포트는 `vphone-hv` 안에만 있으므로, 연결하지 않으면 게스트가 그곳에 나타나지 않습니다.

Launchpad에서는 클릭 한 번이면 됩니다. [USB 연결](../launchpad/usb-connection.md)을 참고하세요. 이 페이지는 터미널에서 하는 방법과 두 방법에 모두 해당하는 내용을 설명합니다.

## 필요한 것

- 정상적으로 시작된 게스트. DFU 모드나 복원 중에는 사용할 수 없습니다.
- USB/IP 클라이언트. vphone에는 포함되어 있지 않습니다. vphone과 함께 테스트한 버전인 [usbip-macos](https://github.com/karstx/usbip-macos) 0.1.0을 사용하세요. 다른 개발자가 만든 서명된 앱이며 root나 커널 확장이 필요하지 않습니다.
- 게스트를 연결할 때 Mac의 잠금이 해제되어 있어야 합니다. 화면이 잠겨 있는 동안 macOS는 Xcode와 `devicectl`이 사용하는 네트워크 인터페이스를 설정하지 않습니다. 게스트를 찾지 못하면 Mac의 잠금을 해제한 다음 게스트의 연결을 해제하고 다시 연결하세요.
- Xcode에서 앱을 실행하려면 게스트의 개발자 모드. Restricted Execution Mode를 적용하는 게스트에서는 사용할 수 없습니다. [Cryptex](cryptexes.md)를 참고하세요.
- `devicectl`이나 Xcode가 개발자 디스크 이미지를 마운트하지 못하고 `0xe800010f`를 표시하면 `VPhone.bundle` 3.4 이상. 새 번들로 머신을 시작하기만 하면 됩니다. 이 수정은 iOS 26.6.2를 위한 것입니다. `ideviceimagemounter`를 사용하려면 3.5.1 이상이 필요하며, iOS 26.4와 27.3에서 테스트했습니다.

## 게스트 연결하기

1. 게스트의 USB 기기를 사용할 수 있게 합니다. 이 명령은 포트와 클라이언트용 명령을 출력합니다.

   ```sh
   vphone-cli vm usbip myphone --state on
   ```

2. 30초 안에 클라이언트를 실행하고 계속 실행해 둡니다.

   ```sh
   /path/to/usbip.app/Contents/MacOS/usbip-macos -r 127.0.0.1 -p <port> attach --busid 1-1
   ```

3. Finder, Xcode 또는 `xcrun devicectl manage pair --device <UDID>`가 요청하면 게스트를 페어링합니다. 게스트의 잠금을 해제하고 게스트 화면에서 **신뢰**를 탭합니다. 아직 설정 지원 단계에 있는 게스트는 묻지 않고 바로 페어링됩니다.

연결을 해제하려면 Control-C로 클라이언트를 중지하거나 `vphone-cli vm usbip myphone --state off`를 실행합니다. `vphone-cli vm usbip myphone`은 현재 상태를 출력합니다.

## 게스트가 연결된 동안

- 머신 자체의 usbmuxd(`vphone-usbmuxd.sock`)는 게스트가 분리되었다고 보고하며, 이를 통한 연결은 끝납니다. `USBMUXD_SOCKET_ADDRESS`를 사용하는 도구는 연결을 해제한 뒤 다시 게스트를 찾습니다. `vphone.sock`과 Launchpad는 영향을 받지 않습니다.
- iPhone을 연결할 때와 마찬가지로 macOS에 게스트의 USB 네트워크 인터페이스가 추가됩니다.
- 게스트가 재시동되거나 중지되면 연결이 끊어집니다. 게스트는 자동으로 다시 연결되지 않습니다.

연결된 게스트로 Mac의 usbmuxd, `devicectl`, `xctrace`를 테스트했습니다. Finder와 Xcode의 창은 아직 테스트하지 않았습니다.

## 보안

USB/IP에는 암호가 없습니다. 그래서 `vphone-hv`는 요청할 때만, `127.0.0.1`에서만, 최대 30초 동안, 클라이언트 하나만 기다립니다. 같은 사용자로 실행되는 프로그램만 받아들입니다.

## 함께 보기

- [USB 연결](../launchpad/usb-connection.md)
- [생성 및 실행](create-and-run.md)
- [Xcode나 Instruments에서 게스트가 오프라인으로 표시됨](../help/troubleshooting.md#xcode나-instruments에서-게스트가-오프라인으로-표시됨)
- [포트 포워딩](../networking/port-forwarding.md)

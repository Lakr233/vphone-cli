# USB 연결

Launchpad는 실행 중인 가상 머신을 USB로 Mac에 연결할 수 있습니다. 연결하면 Finder와 Xcode에서 케이블로 연결한 iPhone처럼 사용할 수 있습니다. Xcode에서 앱을 실행하는 데 필요한 것, 연결된 동안 달라지는 점, 터미널에서 같은 작업을 하는 방법은 [Xcode와 Finder](../machines/xcode-and-finder.md)를 참고하세요.

## 연결과 연결 해제

1. 가상 머신을 시작하고 홈 화면이 나타날 때까지 기다립니다. 연결할 때 Mac의 잠금이 해제되어 있어야 합니다.
2. Launchpad에서 가상 머신의 메뉴에 있는 **USB로 연결**을 선택하거나, 인스펙터의 **USB 연결** 옆에 있는 **연결**을 클릭합니다.
3. 처음에는 아래에서 설명하는 USB 클라이언트를 설치하라는 안내가 나타납니다. **설치**를 클릭하면 설치가 끝난 뒤 가상 머신이 연결됩니다.
4. 게스트에서 이 Mac을 신뢰할지 물으면 잠금을 해제하고 **신뢰**를 탭합니다.

연결을 끝내려면 **USB 연결 해제**를 선택합니다. 게스트가 재시동되거나 중지될 때, 그리고 Launchpad를 종료할 때도 연결이 해제됩니다. Launchpad가 자동으로 다시 연결하지는 않습니다. 여러 가상 머신을 동시에 연결할 수 있습니다.

## USB 클라이언트

macOS에서는 Apple이 개별 개발자에게 부여하는 권한이 있는 프로그램만 USB 컨트롤러를 추가할 수 있습니다. Karolis Stasaitis가 만든 앱 [usbip](https://github.com/karstx/usbip-macos)에 이 권한이 있습니다. usbip는 별도의 프로젝트이며 vphone에 포함되지 않습니다.

**설치**를 클릭하면 Launchpad가 개발자의 GitHub 릴리스에서 usbip 0.1.0을 내려받습니다. 파일의 SHA-256 다이제스트, 개발자의 서명, Apple의 공증을 확인한 뒤 사용자 계정에만 `~/Library/Application Support/vphone-launchpad/USBClient`에 설치합니다. 관리자 암호는 필요하지 않습니다. 응용 프로그램 폴더에 usbip 0.1.0이 이미 있으면 그 사본을 사용합니다.

Launchpad는 시작할 때마다 서명을 다시 확인합니다. usbip는 가상 머신이 연결된 동안에만 실행되며 로그인할 때 열리지 않습니다.

Launchpad가 설치한 사본을 제거하려면 모든 가상 머신의 연결을 해제한 다음, 호스트 설정의 **USB 클라이언트** 옆에 있는 **제거**를 클릭하세요.

## 연결되지 않을 때

- **"최신 코어 번들 필요"가 표시됨:** [가상 머신의 코어 번들을 변경](core-bundles.md)한 다음 가상 머신을 재시동하세요.
- **"USB로 연결"이 흐리게 표시됨:** 게스트 시동이 끝나지 않았거나, 일시 정지되었거나, DFU 모드입니다. 항목 위에 포인터를 올리면 이유가 표시됩니다.
- **macOS에서 USB 클라이언트 실행을 허용하지 않음:** "시스템 설정 > 개인정보 보호 및 보안"에서 usbip를 허용한 다음 다시 연결하세요.
- **연결되었지만 Xcode나 `devicectl`이 게스트를 찾지 못함:** [필요한 것](../machines/xcode-and-finder.md#필요한-것)을 참고하세요. 대개는 가상 머신을 연결할 때 Mac의 화면이 잠겨 있었기 때문입니다.
- **그 밖의 경우:** 클라이언트의 출력은 `~/Library/Logs/vphone-launchpad/<name>-usb.log`에 있습니다.

## 함께 보기

- [Xcode와 Finder](../machines/xcode-and-finder.md)
- [코어 번들과 로컬 빌드](core-bundles.md)

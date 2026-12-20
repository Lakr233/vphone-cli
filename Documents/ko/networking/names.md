# 네트워크상의 이름

이 페이지에서는 두 가지 이름을 다룹니다. 게스트 자신의 `.local` 이름, 그리고 게스트가 확인하는 이 Mac의 `.local` 이름입니다.

## 게스트의 이름(mDNS)

기본적으로 꺼져 있습니다. 게스트가 알리는 이름을 설정합니다.

```sh
vphone-cli vm config <name> --mdns on
```

| 설정 | 효과 |
| --- | --- |
| `--mdns on` | 게스트가 `<vm-name>.local`에 응답합니다. 가상 머신 이름에서 영문자와 숫자가 아닌 문자는 하이픈이 됩니다. `ipad_pro.13`은 `ipad-pro-13.local`이 됩니다. |
| `--mdns <name>` | 게스트가 직접 고른 다른 이름에 응답합니다. |
| `--mdns off` | 게스트 자신의 이름으로 돌아갑니다. |

게스트는 `vphone-hv` 안에 있는 자체 네트워크에서만 이름을 알리며, Mac은 이 네트워크에 참여하지 않으므로 Mac에서는 `<name>.local`이 확인되지 않습니다. Mac에서 게스트의 서비스에 접근하려면 [포트 포워딩](port-forwarding.md)을 사용하세요. `iproxy` 같은 USB 도구는 머신 자체의 usbmuxd를 통해 게스트에 접근합니다. [터널 모드](tunnel.md#제한-사항)를 참고하세요.

`vm rename`은 `--mdns on`이 가상 머신 이름에서 만든 이름을 바꿉니다. 직접 고른 이름은 유지됩니다.

vphoned는 `vphone-hv`가 연결할 때마다 게스트의 네트워크 설정(`LocalHostName`)에 이름을 설정하며, 게스트의 mDNSResponder가 게스트의 네트워크에서 이 이름을 알립니다.

## 게스트에서의 이 Mac의 이름

기본적으로 켜져 있습니다. `nat`와 `tunnel` 모드에서 게스트는 이 Mac의 mDNS 이름(`scutil --get LocalHostName`에 `.local`을 붙인 것)을 게이트웨이(기본값 `192.168.127.1`)로 즉시 확인합니다. QEMU와 VirtualBox의 `10.0.2.2`처럼, 이 주소로의 연결은 Mac의 루프백(`127.0.0.1`)에 도달합니다.

철회하려면 다음을 실행합니다.

```sh
vphone-cli vm config <name> --mac-name off
```

게스트의 확인자가 무엇을 반환하는지, 각 주소에 연결되는지 확인하려면 다음을 실행합니다.

```sh
vphone-launchpad-cli guest rpc <name> network.resolve '{"host":"<Mac>.local","family":"ipv4","port":8000}'
```

### 필요한 이유

mDNS만으로는 게스트가 이 Mac의 이름을 확인할 수 없습니다. 게스트의 유일한 네트워크는 `vphone-hv` 안의 네트워크이며, Mac은 그곳에서 자신의 이름을 알리지 않습니다.

vphoned는 `/etc/hosts`의 한 줄처럼 게스트 자체의 mDNSResponder에 이 이름을 로컬 레코드로 등록합니다. 그러면 네트워크에 묻지 않고, 캐시된 응답도 쓰지 않고, IPv4 조회에 그 주소 하나로 즉시 응답합니다. `vphone-hv`가 연결할 때마다, 그리고 vphoned가 시작될 때 다시 등록하므로, 재시동 후 앱이 실행되기 전에 이름이 준비됩니다. 게스트의 시스템 볼륨은 읽기 전용이므로 `/etc/hosts` 자체는 수정하지 않으며, 어떤 네트워크에도 알리지 않습니다. IPv6 조회는 여전히 mDNS로 갑니다.

## 함께 보기

- [네트워크](overview.md)
- [MAC 및 IP 주소](addresses.md)
- [터널 모드](tunnel.md)

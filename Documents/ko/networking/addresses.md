# MAC 및 IP 주소

이 페이지에서는 게스트에 저장된 MAC 주소와 게스트에 고정 IPv4 주소를 지정하는 방법을 다룹니다.

## MAC 주소

처음 시작할 때 게스트의 네트워크 카드에 무작위로 생성한 로컬 관리 MAC 주소를 부여하고, 머신 식별자와 마찬가지로 `config.plist`에 저장합니다. 그러면 게스트는 시작할 때마다 같은 식별 정보와 같은 DHCP 임대를 유지합니다.

설정하거나 교체하려면 다음을 실행합니다.

```sh
vphone-cli vm config <name> --mac 02:11:22:33:44:55
vphone-cli vm config <name> --mac random   # a new one now
vphone-cli vm config <name> --mac auto     # a new one at the next launch
```

복제한 머신은 머신 식별자처럼 원본의 MAC을 유지합니다. 둘을 동시에 실행하려면 사본에 새 식별 정보와 MAC을 부여하는 `vm clone --new-identity`로 복제하거나, 사본에 새 MAC을 지정하세요. `--new-identity`는 사본의 고정 주소, 포트 포워딩, [호스트 링크](host-link.md), mDNS 이름도 지웁니다.

## 고정 주소

`--ip`는 게스트에 고정 IPv4 주소를 지정합니다. 접두사 길이를 생략하면 `/24`로 간주합니다. `--gateway`와 `--dns`는 선택 사항이며, `auto`를 지정하면 기본값으로 돌아갑니다. `--ip dhcp`는 고정 주소를 제거합니다.

```sh
vphone-cli vm config <name> --ip 192.168.70.10
vphone-cli vm config <name> --network tunnel --ip 10.20.0.5/16 --dns 1.1.1.1
vphone-cli vm config <name> --ip dhcp
```

`nat`와 `tunnel` 모드에서는 주소가 어느 사설 서브넷(`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`)에 있어도 됩니다. 네트워크 자체의 DHCP가 이 주소를 나누어 줍니다. DNS 리졸버를 겸하는 게이트웨이는 `--gateway`로 다른 주소를 지정하지 않는 한 서브넷의 첫 번째 주소입니다. 고정 주소가 없으면 `192.168.127.0/24`에서 처음 실행되는 머신이 `192.168.127.3/24`를 받고, 동시에 실행되는 추가 머신은 다음 빈 주소(`192.168.127.4/24`, `192.168.127.5/24`, …)를 받아 각 머신이 중지될 때 자동으로 해제됩니다. [게스트에서 보이는 것](tunnel.md#게스트에서-보이는-것)을 참고하세요.

## 함께 보기

- [네트워크](overview.md)
- [포트 포워딩](port-forwarding.md)
- [터널 모드](tunnel.md)

# 원격 디스크

머신의 디스크로 폴더 안의 `Disk.img` 대신 NBD(Network Block Device) 서버의 익스포트를 사용할 수 있습니다. 스토리지 시스템이 여러 머신의 디스크를 제공할 때 사용합니다. 템플릿의 디스크를 스토리지로 복사한 다음, 복사본마다 머신을 만듭니다. vphone은 익스포트를 만들거나 복사하거나 삭제하지 않습니다.

여기서 NBD에는 암호화와 인증이 없습니다. 신뢰할 수 있는 네트워크에서만 제공하세요.

## 상태 파일 준비

디스크만으로는 부팅할 수 없습니다. 머신 폴더를 직접 만들고 그 안에 `MachineState/`만 두세요. 이 디렉터리는 마운트된 볼륨이어도 됩니다. 익스포트의 원본인 템플릿의 폴더(`~/.vphone/machines/.templates/<id>/`)에서 다음 항목을 복사합니다.

| `MachineState/`의 항목 | 필요 여부 | 설명 |
| --- | --- | --- |
| `SEPStorage` | 필수 | Secure Enclave 상태. 디스크와 일치해야 합니다 |
| `nvram.bin` | 필수 | 부트 펌웨어와 게스트의 NVRAM |
| `hv-fw/` | 필수. 숨김 파일 `.staged-manifest`를 포함한 폴더 전체 | 커널과 부팅 펌웨어, 약 45 MB. 로컬 디스크를 쓰는 머신은 디스크에서 읽습니다. |
| `PatchPlan.plist`, `PatchReceipt.plist`, `restore-info.json` | 권장 | 게스트의 패치와 버전. 없으면 메모리 벌룬이 꺼진 상태로 유지되고 `vm info`에 버전이 표시되지 않습니다. |
| `PatchSelection.plist`, `PatchPreset.plist` | 템플릿에 있는 경우 | 템플릿의 패치 선택 |

이전 버전의 vphone으로 만든 템플릿에는 완전한 `hv-fw/`가 없을 수 있습니다. 이때는 템플릿에서 머신을 복제해 한 번 시작하고 중지한 다음, 복제본의 `hv-fw/`를 복사하세요.

한 번 부팅한 뒤에는 머신마다 `SEPStorage`가 다릅니다. `hv-fw/`는 읽기만 하며 바뀌지 않습니다.

## 머신 만들기

```sh
vphone-cli vm create phone1 \
  --remote-disk nbd://192.0.2.10:10809/phone1 \
  --from-manifest template-config.plist \
  --nbd-timeout 120 --disk-epoch "$epoch" \
  --skip-first-boot --cpu 4 --memory 6144
```

- `--from-manifest`는 템플릿의 `config.plist`입니다. 머신은 그 설정을 이어받습니다. [식별 정보를 유지](#다른-mac으로-옮기기)하지 않으면 `--new-identity`로 만든 복제본처럼 처음 시작할 때 새 기기가 됩니다.
- `--nbd-timeout`(60~600초)은 서버가 사라졌을 때 게스트의 디스크가 기다리는 시간입니다. 이 시간이 지나면 디스크는 복구되지 않고 완전히 실패합니다.
- 한 볼륨의 주소 두 개는 쉼표로 구분합니다: `nbd://192.0.2.10/phone1,nbd://192.0.2.11/phone1`. 한 서버가 사라지거나, 연결은 되지만 I/O 오류를 보고하거나 응답을 멈추면 머신은 다른 서버로 옮겨 확인되지 않은 쓰기를 다시 보냅니다. 서버가 정상으로 동작하거나 첫 오류 이후 `--nbd-timeout`이 지날 때까지 번갈아 시도합니다. 주소가 하나뿐이면 쓰기에서 I/O 오류가 나는 즉시 디스크가 실패합니다.
- 아무것도 복사하거나 다운로드하거나 부팅하지 않습니다. 명령이 실패하면 폴더는 원래 상태로 남습니다.

`--json`은 새 머신의 정보를 출력합니다. `identity_kept`가 포함되며, 권장 파일 중 없는 것은 `missing_records`에 나옵니다.

시작, 중지, 목록 보기는 다른 머신과 같습니다. `vm stop`은 NBD 제한 시간에 20초(주소가 두 개면 80초)를 더한 만큼까지 기다립니다. 서버가 아직 확인하지 않은 데이터를 먼저 다시 써야 하기 때문이며, 그 전에 강제 종료하면 해당 쓰기를 잃습니다. 다시 쓸 수 없으면 머신은 `DATA LOSS`를 출력하고 3으로 종료합니다.

## 읽기 캐시와 epoch

게스트가 읽은 내용은 머신 폴더의 `RemoteDisk.cache`에 캐시됩니다. 최대 크기는 4096 MB 또는 `--disk-cache-mb` 값입니다.

`--disk-epoch`는 볼륨과 그 쓰기 세대를 나타내는 최대 255바이트의 텍스트입니다(예: `<volume>/<generation>`). epoch가 같으면 URL, 익스포트 이름, 두 주소의 순서가 달라도 다음 시작에서 캐시를 다시 사용합니다. 지정하지 않으면 캐시는 매번 빈 상태로 시작합니다.

> [!WARNING]
> vphone은 epoch를 그대로 믿으며 올바른지 확인할 수 없습니다. 두 볼륨에 같은 epoch를 쓰지 마세요. 또한 이 머신이 아닌 다른 것이 볼륨에 썼을 가능성이 있으면 반드시 epoch를 바꾸세요. 다른 Mac에서 실행했거나, 백업을 복원했거나, 롤백한 경우가 그렇습니다. 그러지 않으면 게스트가 잘못되거나 오래된 블록을 읽게 되고 파일 시스템이 손상될 수 있습니다.

머신이 강제 종료된 경우에도 캐시를 버립니다.

## 다른 익스포트로 바꾸기

```sh
vphone-cli vm storage phone1              # 또는 --json
vphone-cli vm storage phone1 --disk nbd://192.0.2.11/phone1 --nbd-timeout 120 --disk-epoch "$new_epoch"
```

머신은 중지되어 있어야 합니다. 또한 `SEPStorage`는 다른 볼륨에 맞지 않으므로 익스포트에는 같은 볼륨이 있어야 합니다. `--disk-epoch` 없이 `--disk`를 지정하면 epoch가 지워집니다. 나머지 옵션은 생략하면 기존 값을 유지합니다. epoch가 같으면 캐시도 유지됩니다.

## 다른 Mac으로 옮기기

처음 시작할 때 머신의 식별 정보인 ECID(UDID는 여기서 정해집니다)와 MAC 주소가 만들어지고, 게스트가 실행되기 전에 `MachineState/identity.plist`에 기록됩니다. 다른 Mac에서 같은 기기로 실행하려면:

1. 머신을 중지하고 `MachineState`의 마운트를 해제합니다.
2. 다른 Mac에서 빈 머신 폴더를 만들고 같은 `MachineState`를 그 안에 마운트합니다.
3. 같은 `vm create` 명령을 `--keep-identity`와 새 epoch를 붙여 실행합니다.

`identity.plist`가 없거나 손상되었으면 `--keep-identity`는 거부합니다. 이 파일은 머신을 한 번도 시작하지 않은 경우에만 없으므로, 그때는 옵션을 빼세요. 옵션이 없으면 `vm create`가 기존 `identity.plist`를 삭제하고 머신은 새 기기가 됩니다.

`config.plist`와 `identity.plist`가 다르면 잘못된 상태가 마운트된 것이므로 머신이 시작되지 않습니다. 식별 정보가 기록된 뒤에는 `vm config --mac`도 거부합니다.

> [!WARNING]
> 한 머신을 두 Mac에서 동시에 실행하지 마세요. vphone은 다른 Mac의 상황을 알 수 없습니다.

## 삭제

`vm delete`는 머신의 폴더와 캐시를 삭제하며 서버에는 연결하지 않습니다. `MachineState`가 마운트된 볼륨이면 아무것도 바꾸지 않고 거부하므로 먼저 마운트를 해제하세요. 이때 `vm rename`도 거부합니다.

## 로컬 디스크가 필요한 작업

다음 작업은 메시지를 표시하고 거부합니다: `vm clone`, `vm snapshot`, `vm rebase`, `vm export`, `vm template setup`, `adopt`, `trim`, `vm launch --dfu`, 웜 스냅샷, `restore`, `cfw install`과 `cfw update-` 명령들, `fw prepare`, `patch`, `set-patches`, `kernelcache` 및 독립 실행형 OTA 설치. 스냅샷과 복사는 머신을 중지한 상태에서 스토리지 쪽에서 볼륨과 `MachineState`를 함께 처리하세요. 펌웨어를 바꾸려면 템플릿을 변경한 다음 그 디스크를 다시 복사합니다.

외부 스토리지 관리 도구는 `fw ota`에 `--operation-id`를 지정하고 checkpoint 단계에서 `--external-snapshot`을 전달할 수 있습니다. 이 도구는 스토리지의 독점 사용권을 확보하고 디스크와 `MachineState`의 스냅샷을 함께 만들고 복원하며 별도 임시 디렉터리에서 다시 기록한 데이터를 검증해야 합니다. CLI만으로는 이 업데이트를 수행할 수 없습니다. 읽기 전용인 `fw ota-preflight`와 `fw ota status`는 원격 디스크에서도 사용할 수 있습니다.

## 함께 보기

- [템플릿](templates.md)
- [보관함과 백업](library-and-backups.md)

# 호스트 설정

**완전한 시스템 무결성 보호(Full SIP, `csrutil status: enabled`)**를 유지한 채 Apple Silicon Mac에서 `vphone-hv`로 기존 가상 머신이나 템플릿 기반 가상 머신을 부팅할 수 있습니다(`vm create --template`, `vm launch`). macOS 복구 변경, `csrutil` 옵션, `nvram boot-args`, AMFI 허용 목록 설정이 필요하지 않습니다. 원본 IPSW에서 새 가상 머신을 처음부터 복원하는 작업(`vphone-vm --dfu`를 통한 DFU 복원)은 현재도 구버전 PV=3 백엔드를 사용하므로 [구버전 호스트 설정(SIP 완화 / PV=3, 보관됨)](legacy-sip-host-setup.md)을 참고하세요.

macOS 15 이상을 실행하는 Apple Silicon Mac(M3 / M4 / M5 / M6 검증 완료)이 필요합니다.

## 권장: Full SIP 방식 `VPhoneHypervisor`(`vphone-hv`, 기본 백엔드)

`VPhoneHypervisor`는 `VPhone.bundle/Contents/MacOS/vphone-hv`에 포함되어 `vphone-cli` 기본 백엔드(`--backend hypervisor`)로 동작하며 단독 빌드도 지원합니다. Apple의 공개 `Hypervisor.framework` 위에서 수정되지 않은 Apple `vresearch1` / `vphone600`(`SPTM -> TXM -> XNU -> arm64e EL0`) 스택을 직접 실행하며, **공개 권한 `com.apple.security.hypervisor`만** 사용합니다. 기존 가상 머신 및 템플릿 기반 가상 머신 부팅은 전 과정이 Full SIP 환경에서 동작하며, 원본 IPSW에서의 DFU 복원은 계속해서 `vphone-vm --dfu`(`--backend pv3`)를 사용합니다.

### 요구 사항

- **Full SIP 활성화**(`csrutil status` 출력이 `System Integrity Protection status: enabled.`).
- 단독 빌드 시 **Xcode Command Line Tools**(`xcode-select --install`)만 필요하며, 런타임에는 전체 Xcode, Python, Homebrew가 필요하지 않습니다.

### Full SIP 환경에서 `vphone-cli` 사용하기

```sh
vphone-cli host preflight                         # Full SIP 환경에서 vphone-hv(hypervisor) 사전 점검
vphone-cli vm create myphone --template <id>      # Full SIP 환경에서 템플릿 복제 및 첫 부팅
vphone-cli vm launch myphone                      # 기본 vphone-hv 백엔드로 실행
vphone-cli vm config myphone --backend pv3        # 고급 보안 연구 모드로 PV=3 백엔드 전환
vphone-cli vm config myphone --backend hypervisor # Full-SIP hypervisor 백엔드로 복귀
```

### 단독 빌드 및 권한 확인

```sh
cd VPhoneHypervisor
make clean && make
codesign -d --entitlements - ./vphone-hv
```

서명된 바이너리에는 다음 권한만 포함됩니다.

```xml
com.apple.security.hypervisor = true
```

### Full SIP 환경에서 게스트 실행

펌웨어 파일(`.im4p`, `.img4` 또는 압축 해제된 `.raw` 자동 인식)과 `OpenSEP.bin`을 디렉터리(예: `./fw`)에 준비한 뒤 실행합니다.

```sh
# 듀얼 코어 CloudOS 부팅(VirtIO-PCI + Metal ParavirtualizedGraphics + OpenSEP)
./vphone-hv --fw-dir ./fw --smp 2 --png frame.png --wd 16

# 쿼드 코어 AP SMP(4 AP vCPU + OpenSEP = 5개 동시 vCPU)
./vphone-hv --fw-dir ./fw --smp 4 --png frame.png --wd 14

# 듀얼 코어 XNU와 TZ0 내 실제 Apple SEPOS 동시 실행
./vphone-hv --fw-dir ./fw --smp 2 --sepos-preboot --png frame.png --wd 16

# PCIe VirtIO-blk 직접 APFS 루트 부팅(4 GiB DRAM, RAMDisk 없음)
./vphone-hv --fw-dir ./fw --smp 2 --dram-mb 4096 --boot-disk \
  --disk /path/to/Disk.img --boot-manifest-hash <96자리16진UUID> --wd 30
```

아키텍처 세부 사항과 Apple Silicon 세대별 검증 매트릭스는 [`VPhoneHypervisor` README](../../../VPhoneHypervisor/README.md) 및 [Full-SIP 검증 보고서](../../../Research/Host/sip_free_hypervisor_vphone600_verification.md)를 참고하세요.

## 구버전 백엔드: `Virtualization.framework` PV=3(`vphone-vm`)

기존 `VPhone.bundle`(`vphone-vm`)과 Launchpad PV=3 백엔드는 Apple 비공개 `Virtualization.framework` 권한에 의존하므로 macOS 복구에서 SIP 완화(`csrutil enable --without debug`, `csrutil allow-research-guests enable`) 및 `vphone-escalator` 허용 목록 등록이 필요합니다.

해당 안내 사항은 **[구버전 호스트 설정(SIP 완화 / PV=3, 보관됨)](legacy-sip-host-setup.md)**에 보관되어 있습니다.

## 함께 보기

- [구버전 호스트 설정(SIP 완화 / PV=3, 보관됨)](legacy-sip-host-setup.md)
- [빠른 시작](quick-start.md)
- [가상 머신 생성 및 실행](../machines/create-and-run.md)
- [문제 해결](../help/troubleshooting.md)

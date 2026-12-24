# Research library

[Project overview](../README.md) · [User documentation](../Documents/en/README.md)

This directory keeps the evidence behind firmware patches, restore and the self-contained host runtime. **The current public workflow is JB only.** Many notes record earlier experiments and command names; use the [user guides](../Documents/en/README.md) and `vphone-cli --help` for current instructions.

## Working on vphone

- `vphone-launchpad`: a Mac app that downloads and installs `VPhone.bundle` and sets up the host. Released separately.
- `vphone-cli`: prepares firmware, patches it, restores the system, and manages VMs.
- `vphone-hv`: runs the VM on `Hypervisor.framework`, with SIP fully enabled, and shows its window.
- `vphoned`: the control service inside the VM. The window's features and the API work through it.

| Path | Contents |
| --- | --- |
| [`VPhoneExecutable/`](../VPhoneExecutable/) | `vphone-cli`, `vphone-hv`, firmware patching and restore |
| [`VPhoneHypervisor/`](../VPhoneHypervisor/) | The `Hypervisor.framework` VMM inside `vphone-hv` |
| [`VPhoneKit/`](../VPhoneKit/) | Shared host libraries and API client |
| [`VPhoneDaemon/`](../VPhoneDaemon/) | `vphoned` |
| [`VPhoneGuestComponents/`](../VPhoneGuestComponents/) | Hooks and helper programs inside the VM |
| [`VPhoneLaunchpad/`](../VPhoneLaunchpad/) | The Launchpad app and its helper |
| [`VPhoneWebsite/`](../VPhoneWebsite/) | This documentation site, built with Rspress from `Documents/` and `Research/` |

- `xcodebuild -workspace VPhone.xcworkspace -scheme VPhone build` produces and validates `VPhone.bundle`. Run each project's test scheme separately.
- The user manual is `Documents/<lang>/`, one identical tree per language (`en` is the source). Every manual page is listed in its language's `README.md`; the site's sidebar is built from those tables. Research notes stay in English.
- Preview the site with `npm ci && npm run dev` in `VPhoneWebsite/`.

## Start here

1. [Patch comparison](0_binary_patch_comparison.md) is the canonical per-component inventory. Its regular/dev/exp columns are historical.
2. [Firmware manifest and origins](Firmware/firmware_manifest_and_origins.md) explains the hybrid firmware inputs.
3. [CFW kernel patch notes](Kernel/kernel_jb_patch_notes.md) and the [individual patch index](KernelCustomFirmwarePatches/README.md) lead to the kernel evidence.
4. [Native restore design](Restore/native_restore_architecture.md) and [self-contained runtime](Host/runtime_dependency_tiers.md) explain the host migration.

## By subject

Every note is listed here once; the site's sidebar is built from these lists. A long note is split into pages in a folder of its name, and its own file lists them.

### Patches

- [Patch comparison](0_binary_patch_comparison.md)
- [Changing patches after creation](Firmware/post_creation_patch_changes.md)
- [Reference capture](Patches/patch_reference_capture.md)
- [launchd jetsam](Patches/cfw_patch_launchd_jetsam.md)
- [kern.hv_vmm_present call sites](Patches/hv_vmm_present_usermode_xrefs.md)
- [RootHide loader links](roothide_loader_links.md)
- [RootHide bootstrap base](Guest/roothide_bootstrap_base.md)

### Firmware and boot chain

- [Manifest and origins](Firmware/firmware_manifest_and_origins.md)
- [iBoot patches](Firmware/iboot_patches.md)
- [OpenAVB boot ROM](Firmware/openavb_boot_rom.md)
- [OpenSEP SEP ROM](Firmware/opensep_sep_rom.md)
- [Trusted darwinOS and cryptexes](Firmware/trusted_darwinos_cryptexes.md)
- [The guest's NVRAM](Host/guest_nvram.md)

### TXM

- [TXM patches](Firmware/txm_jb_patches.md)
- [Selector 24: full chain](Firmware/txm_fullchain_analysis.md)
- [Selector 24: hash extraction](Firmware/txm_selector24_analysis.md)
- [Selector 24: CMS gate](Firmware/txm_selector24_cms_gate.md)
- [Release and research variants](Firmware/txm_variant_diff.md)
- [Executable remapping](Firmware/txm_executable_remap.md)
- [Executable remapping: caveats](Firmware/txm_executable_remap_caveats.md)
- [Missing profile association](Firmware/txm_missing_profile.md)

### Kernel

- [Kernel patch notes](Kernel/kernel_jb_patch_notes.md)
- [Individual kernel patches](KernelCustomFirmwarePatches/README.md)
- [Patcher verification](Kernel/kernel_patcher_verification.md)
- [Base patches 1–5](Kernel/kernel_patch_base_first5_validation.md)
- [Base patches 11–15](Kernel/kernel_patch_base_11_15_validation.md)
- [Base patches 16–20](Kernel/kernel_patch_base_16_20_validation.md)
- [Sandbox hooks 17–26](Kernel/kernel_patch_sandbox_hooks_17_26_validation.md)
- [FairPlay kexts](Kernel/kernel_fairplay_kexts.md)
- [Native KDK extraction](Kernel/native_kdk_export.md)

### X1 instructions

- [Lowering a page at a time](Guest/x1_page_batch_lowering.md)
- [Exception actions](Guest/x1_exception_actions.md)
- [GFNI emulation](Guest/x1_gfni_emulation.md)
- [Accessibility plug-ins](Guest/accessibility_library_x1.md)
- [Debug libraries](Guest/debug_library_x1.md)
- [Remaining standalone images](Guest/standalone_x1_remaining_24A94425.md)
- [Validation probes](Guest/duo_session_probes/README.md)

### Restore

- [In-process restore](Restore/native_restore_architecture.md)
- [DFU probe](Restore/virtual_dfu_probe.md)
- [Restore ENOMEM and indirect descriptors](Restore/hypervisor_blk_indirect_descriptors.md)
- [Data-preserving full OTA](Restore/data_preserving_full_ota.md)

### Hypervisor and host

- [Hypervisor.framework verification](Host/sip_free_hypervisor_vphone600_verification.md)
- [Accelerators and virtual USB](Host/hypervisor_paravirt_accelerators_and_usb.md)
- [Benchmarks on M3 to M6](Host/cross_silicon_benchmark_and_static_translation.md)
- [TLB flushes for shadow tables](Host/shadow_tlb_flushes.md)
- [Guest DRAM backing](Host/guest_dram_backing.md)
- [Memory balloon](Host/virtio_memory_balloon.md)
- [Graphics memory taken back](Host/graphics_released_memory.md)
- [Pausing and resuming](Host/pause_resume.md)
- [Memory dumps: Virtualization](Host/memory_dump.md)
- [Memory dumps: process and physical](Host/process_memory_dump.md)
- [Network addresses and names](Host/network_fixed_address.md)
- [Machine identity and clones](Host/machine_identity_and_clone.md)
- [Host binary split](Host/host_binary_split.md)
- [Runtime dependency tiers](Host/runtime_dependency_tiers.md)
- [Installation without sudo](Host/rootless_apfs_cfw_and_sudo_elimination.md)
- [macOS 27 and M6 AMFI](Host/macos27_m6_amfi.md)
- [KextRW integration study](Host/kextrw_host_integration.md)
- [Naming and shared modules](Host/naming_and_shared_module_review.md)

### Disks and storage

- [Where disk space goes](Host/disk_space.md)
- [Machine templates](Host/machine_templates.md)
- [Deleting the orig-fs snapshot](Guest/template_snapshot_deletion.md)
- [Sharing identical blocks](Host/disk_rebase.md)
- [Guest TRIM and compaction](Host/guest_discard.md)
- [Disk caching mode](Host/disk_caching_mode.md)
- [Machines on a remote disk](Host/remote_disk_machines.md)
- [Deterministic layout: not done](Host/deterministic_disk_layout.md)
- [Content-addressed store: not done](Host/content_addressed_block_store.md)
- [Archive extraction contracts](Host/archive_extraction_contracts.md)
- [libarchive validation](Host/libarchive_xcframework_validation.md)

### Control and API

- [vphoned HTTP/WebSocket API](vphoned_http_api.md)
- [Screen on and unlock](Guest/screen_unlock.md)
- [Developer Mode XPC](Guest/devmode_xpc_protocol.md)

### Graphics and display

- [GPU acceleration](Guest/gpu_acceleration.md)
- [GLES depth clipping](Guest/gles_depth_clip.md)
- [iOS 18 GPU transport](Guest/ios18_gpu_transport.md)
- [Video decoder stalls](Guest/hevc_paravirtual_decoder_stall.md)
- [Display refresh rate](Guest/display_refresh_rate.md)
- [DeviceHub screen viewing](Guest/devicehub_screen_viewing.md)
- [iPad pointer in landscape](Guest/ipad_pointer_landscape_scanout.md)
- [Orientation stuck after a language change](Guest/springboard_orientation_stuck.md)
- [Virtual external display](Guest/virtual_external_display.md)
- [Three displays](Guest/three_display_research.md)

### Audio and camera

- [Guest audio](Guest/virtio_sound.md)
- [Microphone](Guest/virtio_sound_microphone.md)
- [VirtualAudio speaker route](Guest/virtualaudio_speaker_route_throws.md)
- [Control Center volume on iOS 27](Guest/ios27_cc_volume_sandbox.md)
- [Capture sources on iOS 27](Guest/ios27_capture_microphone_source.md)
- [Virtual camera](Guest/virtual_camera_transport.md)

### Input, sensors and location

- [Hardware keyboard](Guest/hardware_keyboard.md)
- [Keyboard events in 2.x](Guest/keyboard_event_pipeline.md)
- [Trackpad gestures](Guest/trackpad_gesture_mapping.md)
- [Device attitude](Guest/virtual_attitude.md)
- [Gyroscope](Guest/virtual_gyroscope.md)
- [Location on iOS 26.4](Guest/location_simulation_26_4_failure.md)
- [locationd startup deadlock](Guest/locationd_startup_deadlock.md)
- [locationd startup race](Guest/locationd_27_0_1_startup_race.md)
- [Bluetooth HCI transport](Guest/bluetooth_hci_transport.md)
- [CarPlay connection](Guest/carplay_connection_diagnosis.md)

### Development and app installation

- [Developer disk images](Guest/developer_disk_images.md)
- [Xcode signature gates](Guest/xcode_install_signature_gate.md)
- [Xcode persona lookup on iOS 27](Guest/ios27_xcode_persona_lookup.md)
- [installd and Store downloads](Guest/installd_and_store_download_repair.md)
- [Instruments symbolication](Guest/instruments_symbolication.md)
- [Flutter AOT remapping](Guest/flutter_aot_remap_compatibility.md)

### System behavior

- [Trimming system services](Guest/service_trimming.md)
- [Skipping Setup Assistant](Guest/setup_assistant_skip.md)
- [Sign-in after setup and the App Store](Guest/post_setup_signin_and_appstore.md)
- [Hiding sign-in and unavailable features](Guest/signin_and_vm_feature_hiding.md)
- [Hiding Settings rows](Guest/settings_app_row_hiding.md)
- [Settings rows: verification](Guest/2026-10-07_reverse-settings-rows-report.md)
- [Settings rows: tools](Guest/SettingsRows/README.md)
- [Blocking software updates](Guest/ota_software_update_block.md)
- [Auto-Lock on the Lock Screen](Guest/lock_screen_idle_timer.md)
- [Device name pinning](Guest/device_name_pinning.md)
- [Machine identifier storage](Guest/machine_identifier_storage_analysis.md)
- [The Mac's .local name](Guest/mac_name_resolution.md)
- [Host clock sync](Guest/host_clock_sync.md)
- [Photos Spatial Scene](Guest/photos_spatial_scene.md)
- [Apple Intelligence eligibility](Guest/apple_intelligence_eligibility.md)
- [Poster helper](Guest/poster_instrumented_helper.md)

### iPhone Duo

- [Bring-up](Guest/iphone_duo_bringup.md)
- [Simulator reference values](Guest/iphone_duo_simulator_reference.md)
- [Simulator baseline](Guest/Evidence/duo-sim-baseline/README.md)
- [Handoff: goals](Guest/duo_goal_handoff_20261028.md)
- [Handoff: fixes and peripherals](Guest/duo_session_handoff.md)

### iPhone SE and older iOS

- [iPhone SE 3](Guest/iphone_se3_bringup.md)
- [iPhone SE 3 on iOS 18](Guest/iphone_se3_ios18.md)
- [iOS 17](Guest/ios17_bringup.md)
- [iOS 16](Guest/ios16_bringup.md)

### Apple Watch

- [Audio](Guest/watch_audio.md)
- [Pairing with a virtual iPhone](Guest/watch_pairing.md)

### Apple TV

- [tvOS support](Firmware/tvos_support.md)
- [tvOS 27.2 Setup input](Firmware/tvos_27_setup_input.md)

### HomePod mini

- [Virtualization](Firmware/homepod_mini_support.md)
- [SoundBoard controls and setup](Firmware/homepod_soundboard_controls.md)
- [First-boot welcome](Firmware/homepod_welcome.md)
- [Sound Glow](Firmware/homepod_sound_glow.md)
- [Audio](Guest/homepod_audio.md)
- [AirPlay](Guest/homepod_airplay.md)

### HomeView

- [Bring-up](Firmware/homeview_bringup.md)
- [Distance-adaptive UI](Firmware/homeview_distance.md)
- [Distance: native consumers](Firmware/homeview_distance_consumers.md)

### Apple Vision Pro

- [Bring-up](Firmware/visionos_bringup.md)
- [Environments](Firmware/visionos_environments.md)
- [Frame pacing](Firmware/visionos_frame_pacing.md)

### Project history

- [Migration ledger](History/intg_update_status.md)
- [Manifest refactoring](History/manifest_and_refactoring_summary.md)

`KernelSymbols/` holds symbol datasets and indexes; `Reference/` holds source references when present. They are evidence inputs, not steps for running the distributed app. The files in `History/` are preserved snapshots and may describe scripts or variants that have since been removed.

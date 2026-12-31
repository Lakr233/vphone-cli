# Sibling guest components compile with the iPhoneOS SDK.
# The GPU driver comes from firmware; its compiler plugin is built here.

OUT := $(abspath ../.build/siblings)
STAGE := $(OUT)/stage
ARCHIVE := $(OUT)/siblings.tar
CLANG := xcrun --sdk iphoneos clang
MACOS_SDK := $(shell xcrun --sdk macosx --show-sdk-path)
MACH_EXC_DEFS := $(MACOS_SDK)/usr/include/mach/mach_exc.defs
LAUNCHHOOK_GENERATED := $(OUT)/generated/launchhook
MACHPORTS_GENERATED := $(OUT)/generated/machports
MACHPORTS_STAMP := $(MACHPORTS_GENERATED)/.stamp
GUEST_C_FLAGS := -arch arm64e -miphoneos-version-min=18.0 -Os
COMMON_FLAGS := $(GUEST_C_FLAGS) -fobjc-arc

# Sources and headers are discovered under a component's folders at any
# depth, so adding, splitting or nesting files needs no Makefile change.
# The folders themselves are prerequisites too: their timestamps catch
# files removed from the discovered inputs.
find_sources = $(sort $(shell find $(1) -type f \( -name '*.m' -o -name '*.mm' -o -name '*.c' \)))
find_headers = $(sort $(shell find $(1) -type f \( -name '*.h' -o -name '*.hpp' -o -name '*.inc' \)))
find_folders = $(sort $(shell find $(1) -type d))

# Both camera dylibs compile the shared data plane and read the frame
# protocol header, which lives with vcamcaptured. Headers resolve through
# -I, never through relative paths.
VCAM_SHARED_DIRS := VCamDataPlane
VCAM_HEADER_DIRS := VCamDataPlane VCamCaptured

CAMFIX := $(STAGE)/camfix/libcamfix.dylib
CAMFIX_DIRS := CamFix $(VCAM_SHARED_DIRS)
CAMFIX_SOURCES := $(call find_sources,$(CAMFIX_DIRS))
CAMFIX_INPUTS := $(call find_headers,CamFix $(VCAM_HEADER_DIRS)) \
	$(call find_folders,CamFix $(VCAM_HEADER_DIRS))
CAMFIX_INCLUDE_FLAGS := $(addprefix -I,$(call find_folders,CamFix) $(VCAM_HEADER_DIRS))
VCAMCAPTURED := $(STAGE)/vcamcaptured/libvcamcaptured.dylib
VCAMCAPTURED_DIRS := VCamCaptured $(VCAM_SHARED_DIRS)
VCAMCAPTURED_SOURCES := $(call find_sources,$(VCAMCAPTURED_DIRS))
VCAMCAPTURED_INPUTS := $(call find_headers,$(VCAM_HEADER_DIRS)) \
	$(call find_folders,$(VCAM_HEADER_DIRS))
VCAMCAPTURED_INCLUDE_FLAGS := $(addprefix -I,$(call find_folders,VCamCaptured) $(VCAM_SHARED_DIRS))
LAUNCHHOOK := $(STAGE)/launchhook/launchdhook-vphone.dylib
LAUNCHHOOK_SOURCES := $(wildcard LaunchHook/*.c) Shared/RootHideDylibSignature.c Shared/RootHideLoaderLinks.c Shared/VPhoneX1Spawn.c Shared/VPhoneMachPortsCompat.c
LAUNCHHOOK_INCLUDES := $(wildcard LaunchHook/*.h LaunchHook/*.inc Shared/*.h)
SYSTEMHOOK := $(STAGE)/systemhook/SystemHook-vphone.dylib
SYSTEMHOOK_SOURCES := $(wildcard SystemHook/*.c) $(wildcard FlutterRemapFix/*.c) Shared/RootHideDylibSignature.c Shared/RootHideLoaderLinks.c Shared/VPhoneX1Spawn.c Shared/VPhoneMachPortsCompat.c LaunchHook/VPhoneMachMessage.c MISFix/MISFixDetour.c
SYSTEMHOOK_INCLUDES := $(wildcard SystemHook/*.h SystemHook/*.inc FlutterRemapFix/*.h Shared/*.h) MISFix/MISFixDetour.h MISFix/MISFixConditionalBranch.h MISFix/MISFixConfig.h
# libmis is not a framework and has no header; the iPhoneOS SDK does ship
# libmis.tbd, so the interposed symbols bind two-level like any other import
# rather than through flat dynamic lookup.
MISFIX := $(STAGE)/misfix/libmisfix.dylib
MISFIX_SOURCES := $(wildcard MISFix/*.c)
MISFIX_INCLUDES := $(wildcard MISFix/*.h)
# CoreHaptics is reached through the ObjC runtime at runtime, so this needs
# nothing but libobjc at link time.
HAPTICSFIX := $(STAGE)/hapticsfix/libhapticsfix.dylib
HAPTICSFIX_SOURCES := $(wildcard HapticsFix/*.c)
HAPTICSFIX_INCLUDES := $(wildcard HapticsFix/*.h)
# IOKit and MobileGestalt for the calls it interposes (notify is in libSystem),
# CoreFoundation for the descriptions it builds.
BATTERYHEALTHFIX := $(STAGE)/batteryhealthfix/libbatteryhealthfix.dylib
BATTERYHEALTHFIX_SOURCES := $(wildcard BatteryHealthFix/*.c)
BATTERYHEALTHFIX_INCLUDES := $(wildcard BatteryHealthFix/*.h)
# CoreDeviceUtilities lives on the developer disk image, not in the SDK, and
# the image is mounted only after the host enables developer services. The two
# interposed Swift getters are weak flat-namespace imports. CoreVideo, IOSurface
# and libobjc are for the avconferenced band reads it waits on the scaler for;
# Foundation and the ObjC runtime are for the CMAngleManager and
# CMDeviceStateManager stand-ins (VPCMAngleManager.m) dtdeviceinfod answers
# the hinge and device motion state streams from.
DEVICEHUBFIX := $(STAGE)/devicehubfix/libdevicehubfix.dylib
DEVICEHUBFIX_SOURCES := $(sort $(wildcard DeviceHubFix/*.c) $(wildcard DeviceHubFix/*.m))
DEVICEHUBFIX_INCLUDES := $(wildcard DeviceHubFix/*.h) Shared/CryptexDDISEPStorage.h Hinge/VPhoneHingeState.h Hinge/VPhoneHingeSweep.h
DEVICEHUBFIX_DYNAMIC_LOOKUP_SYMS := \
	'-Wl,-U,_$$s19CoreDeviceUtilities28MediaStreamSupportedFeaturesV7currentACvgZ' \
	'-Wl,-U,_$$s19CoreDeviceUtilities07CurrentB0V20isCustomerRestrictedSbvg' \
	'-Wl,-U,_cryptex_signature_lock_with_sep'
# SystemConfiguration for the imports it interposes in configd and lockdownd
# (its iOS headers mark them unavailable, so the source declares them), IOKit
# for the NVRAM read. The policy beside it is pure CoreFoundation, so the host
# tests build it too.
DEVICENAME := $(STAGE)/devicename/libdevicename.dylib
DEVICENAME_SOURCES := $(wildcard DeviceName/*.c)
DEVICENAME_INCLUDES := $(wildcard DeviceName/*.h)
# Foundation and the ObjC runtime for the Settings follow-up swizzle; CoreFollowUp
# is reached through the runtime at runtime, so it needs nothing at link time.
PREFSFIX := $(STAGE)/prefsfix/libprefsfix.dylib
PREFSFIX_SOURCES := $(wildcard PrefsFix/*.m PrefsFix/*.c)
PREFSFIX_INCLUDES := $(wildcard PrefsFix/*.h)
# Foundation + ObjC runtime for the sign-in presentation swizzles; AppleAccountUI
# etc. are reached through the runtime at runtime, so nothing is needed at link.
IOS16DESKTOP := $(STAGE)/ios16desktop/libvphoneios16desktop.dylib
IOS16MIGRATION := $(STAGE)/ios16migration/libvphoneios16migration.dylib
IOS17DESKTOP := $(STAGE)/ios17desktop/libvphoneios17desktop.dylib
SIGNINFIX := $(STAGE)/signinfix/libsigninfix.dylib
SIGNINFIX_SOURCES := $(wildcard SignInFix/*.m SignInFix/*.c)
SIGNINFIX_INCLUDES := $(wildcard SignInFix/*.h)
GYROSCOPE := $(STAGE)/gyroscope/libvphonegyro.dylib
GYROSCOPE_SOURCES := $(call find_sources,Gyroscope)
GYROSCOPE_INPUTS := $(call find_headers,Gyroscope) $(call find_folders,Gyroscope)
ACCELEROMETER := $(STAGE)/accelerometer/libvphoneaccelerometer.dylib
ACCELEROMETER_SOURCES := $(call find_sources,Accelerometer)
ACCELEROMETER_INPUTS := $(call find_headers,Accelerometer) $(call find_folders,Accelerometer)
HINGE := $(STAGE)/hinge/libvphonehinge.dylib
# The hinge detours backboardd's HID server to take a hinge value a client
# dispatches (WebDriverAgent), with libmisfix's detour.
HINGE_SOURCES := $(call find_sources,Hinge) MISFix/MISFixDetour.c MISFix/MISFixConfig.c
HINGE_INPUTS := $(call find_headers,Hinge) $(call find_folders,Hinge) MISFix/MISFixDetour.h \
	MISFix/MISFixConditionalBranch.h MISFix/MISFixConfig.h
# Raw-HCI transport for bluetoothd; see BTHCITransport/libvphonebthci.c.
BTHCI := $(STAGE)/bthci/libvphonebthci.dylib
BTHCI_SOURCES := $(call find_sources,BTHCITransport)
BTHCI_INPUTS := $(call find_headers,BTHCITransport) $(call find_folders,BTHCITransport)

# PV frame decoder compatibility lives only in videocodecd. Its private entry
# points are discovered from the selected guest cache during cfw installation.
VIDEODECODE := $(STAGE)/videodecode/libvphonevideodecode.dylib
VIDEODECODE_SOURCES := $(call find_sources,VideoDecodeFix) MISFix/MISFixDetour.c MISFix/MISFixConfig.c
VIDEODECODE_INPUTS := $(call find_headers,VideoDecodeFix) $(call find_folders,VideoDecodeFix) \
	MISFix/MISFixDetour.h MISFix/MISFixConditionalBranch.h MISFix/MISFixConfig.h
# The iPhone's product type for MGGetProductType in the processes SystemHook
# loads it into, with libmisfix's detour. See ProductType/libvphoneproducttype.c.
PRODUCTTYPE := $(STAGE)/producttype/libvphoneproducttype.dylib
PRODUCTTYPE_SOURCES := $(call find_sources,ProductType) MISFix/MISFixDetour.c MISFix/MISFixConfig.c
PRODUCTTYPE_INPUTS := $(call find_headers,ProductType) $(call find_folders,ProductType) MISFix/MISFixDetour.h \
	MISFix/MISFixConditionalBranch.h MISFix/MISFixConfig.h
# The SpringBoard guard that lets the foldable product identity survive on a
# single-display guest. See FoldGuard/libvphonefoldguard.m.
FOLDGUARD := $(STAGE)/foldguard/libvphonefoldguard.dylib
FOLDGUARD_SOURCES := $(call find_sources,FoldGuard)
FOLDGUARD_INPUTS := $(call find_headers,FoldGuard) $(call find_folders,FoldGuard)
FOLDDISPLAY := $(STAGE)/folddisplay/libvphonefolddisplay.dylib
FOLDDISPLAY_SOURCES := $(call find_sources,FoldDisplay)
FOLDDISPLAY_INPUTS := $(call find_headers,FoldDisplay) $(call find_folders,FoldDisplay) MISFix/MISFixDetour.h
CELLULAR := $(STAGE)/cellular/libvphonecellular.dylib
MEMORY_WARNING := $(STAGE)/memorywarning/libvphonememorywarning.dylib
ATTITUDE := $(STAGE)/attitude/libvphoneattitude.dylib
ATTITUDE_SOURCES := $(call find_sources,Attitude)
ATTITUDE_INPUTS := $(call find_headers,Attitude) $(call find_folders,Attitude) Shared/AttitudeProcess.h Gyroscope/VPhoneGyroscopeState.h
HOMEPODDISPLAY := $(STAGE)/homepoddisplay/libvphonehomepoddisplay.dylib
HOMEPODDISPLAY_SOURCES := $(call find_sources,HomePodDisplay)
HOMEPODDISPLAY_INPUTS := $(call find_headers,HomePodDisplay) $(call find_folders,HomePodDisplay)
CRYPTEXSTAGING := $(STAGE)/cryptexstaging/libvphonecryptexstaging.dylib
CRYPTEXSTAGING_SOURCE := CryptexStagingFix/libvphonecryptexstaging.c
HOMEPODPERSONA := $(STAGE)/homepodpersona/libvphoneinstallpersona.dylib
HOMEPODPERSONA_INPUTS := HomePodInstallPersona/libvphoneinstallpersona.c LaunchHook/InstallCoordinationPersona.h
VISIONOSIPC := $(STAGE)/visionosipc/libvphonevisionosipc.dylib
VISIONOSIPC_SOURCE := VisionOSIPC/libvphonevisionosipc.c
VISIONOSIPC_INPUTS := $(VISIONOSIPC_SOURCE) $(wildcard VisionOSIPC/*.h)
HOMEPODMISFIX := $(STAGE)/homepodmisfix/libvphonehomepodmisfix.dylib
HOMEPODMISFIX_SOURCES := MISFix/MISFixSignature.c MISFix/MISFixDetour.c MISFix/MISFixConfig.c MISFix/MISFixInstallPolicy.c
HOMEPODMISFIX_INPUTS := $(HOMEPODMISFIX_SOURCES) MISFix/MISFixDetour.h MISFix/MISFixConditionalBranch.h MISFix/MISFixConfig.h
HOMEPODSETUP := $(STAGE)/homepodsetup/vphone-homepod-setup
HOMEPODSETUP_SOURCES := $(call find_sources,HomePodSetup)
HOMEPODSETUP_INPUTS := $(call find_headers,HomePodSetup) HomePodSetup/com.vphone.homepod-setup.plist
VISIONOSPREFERENCES := $(STAGE)/visionospreferences/vphone-visionos-preferences
VISIONOSPREFERENCES_SOURCES := $(call find_sources,VisionOSPreferences) HomePodSetup/HomePodSetupProcesses.m
VISIONOSPREFERENCES_INPUTS := $(call find_headers,VisionOSPreferences) HomePodSetup/HomePodSetupProcesses.h VisionOSPreferences/com.vphone.visionos-preferences.plist
HOMEVIEW := $(STAGE)/homeview/libvphonehomeview.dylib
TVSETUPFOCUS := $(STAGE)/tvsetupfocus/libvphonetvsetupfocus.dylib
TVSETUPFOCUS_SOURCES := $(call find_sources,TVSetupFocus)
TVSETUPFOCUS_INPUTS := $(call find_headers,TVSetupFocus) $(call find_folders,TVSetupFocus)
GPU_PLUGIN := $(STAGE)/gpu/libAppleParavirtCompilerPluginIOGPUFamily.dylib
GPU_PLUGIN_SOURCES := $(wildcard GraphicLoader/*.mm)
GPU_PLUGIN_INCLUDES := $(wildcard GraphicLoader/*.h GraphicLoader/*.hpp GraphicLoader/*.inc)
# The compiler plugin resolves the guest's libLLVM.dylib and libGPUCompiler.dylib
# entry points at runtime; neither is in the iPhoneOS SDK, so those symbols are
# left for flat dynamic lookup. Naming them individually (`-U`) keeps the link
# import table identical to `-undefined dynamic_lookup` — the C++/libSystem
# symbols still bind two-level — without that flag's iOS deprecation warning.
GPU_DYNAMIC_LOOKUP_SYMS := \
	-Wl,-U,_LLVMDisposeMemoryBuffer \
	-Wl,-U,_LLVMGetBufferStart \
	-Wl,-U,_LLVMGetBufferSize \
	-Wl,-U,_LLVMGetTarget \
	-Wl,-U,_LLVMExtraMakeSharedModule \
	-Wl,-U,_LLVMExtraDisposeSharedModule \
	-Wl,-U,_LLVMGetNamedMetadataNumOperands \
	-Wl,-U,_LLVMGetNamedMetadataOperands \
	-Wl,-U,_LLVMGetMDNodeNumOperands \
	-Wl,-U,_LLVMGetMDNodeOperands \
	-Wl,-U,_LLVMGetValueName2 \
	-Wl,-U,_LLVMGetModuleContext \
	-Wl,-U,_LLVMInt32TypeInContext \
	-Wl,-U,_LLVMConstInt \
	-Wl,-U,_LLVMMDNodeInContext \
	-Wl,-U,_LLVMAddNamedMetadataOperand \
	-Wl,-U,_LLVMABIAlignmentOfType \
	-Wl,-U,_LLVMABISizeOfType \
	-Wl,-U,_LLVMCountParamTypes \
	-Wl,-U,_LLVMCountStructElementTypes \
	-Wl,-U,_LLVMCreateMemoryBufferWithMemoryRangeCopy \
	-Wl,-U,_LLVMDisposeMessage \
	-Wl,-U,_LLVMGetArrayLength \
	-Wl,-U,_LLVMGetElementType \
	-Wl,-U,_LLVMGetIntTypeWidth \
	-Wl,-U,_LLVMGetMDString \
	-Wl,-U,_LLVMGetModuleDataLayout \
	-Wl,-U,_LLVMGetParamTypes \
	-Wl,-U,_LLVMGetPointerAddressSpace \
	-Wl,-U,_LLVMGetReturnType \
	-Wl,-U,_LLVMGetStructName \
	-Wl,-U,_LLVMGetTypeKind \
	-Wl,-U,_LLVMGetVectorSize \
	-Wl,-U,_LLVMGlobalGetValueType \
	-Wl,-U,_LLVMIsAMDString \
	-Wl,-U,_LLVMParseIRInContext \
	-Wl,-U,_LLVMPrintModuleToString \
	-Wl,-U,_LLVMStructGetTypeAtIndex \
	-Wl,-U,_LLVMIsAFunction \
	-Wl,-U,_LLVMIsAConstantInt \
	-Wl,-U,_LLVMTypeOf \
	-Wl,-U,_LLVMConstIntGetZExtValue \
	-Wl,-U,_LLVMGetParam \
	-Wl,-U,_LLVMGetFirstUse \
	-Wl,-U,_LLVMGetFirstBasicBlock \
	-Wl,-U,_LLVMGetNextBasicBlock \
	-Wl,-U,_LLVMIsAReturnInst \
	-Wl,-U,_LLVMGetNumOperands \
	-Wl,-U,_LLVMGetOperand \
	-Wl,-U,_LLVMBuildFAdd \
	-Wl,-U,_LLVMBuildFMul \
	-Wl,-U,_LLVMBuildExtractValue \
	-Wl,-U,_LLVMBuildInsertValue \
	-Wl,-U,_LLVMGetFirstInstruction \
	-Wl,-U,_LLVMGetNextInstruction \
	-Wl,-U,_LLVMIsAPHINode \
	-Wl,-U,_LLVMCreateBuilderInContext \
	-Wl,-U,_LLVMPositionBuilderBefore \
	-Wl,-U,_LLVMDisposeBuilder \
	-Wl,-U,_LLVMConstReal \
	-Wl,-U,_LLVMBuildExtractElement \
	-Wl,-U,_LLVMBuildFSub \
	-Wl,-U,_LLVMBuildInsertElement \
	-Wl,-U,_LLVMReplaceAllUsesWith \
	-Wl,-U,_LLVMSetOperand \
	-Wl,-U,_LLVMVerifyModule \
	-Wl,-U,_LLVMDisposeModule \
	-Wl,-U,_MTLGPUCompilerCreate \
	-Wl,-U,_MTLGPUCompilerDestroy \
	-Wl,-U,_MTLDowngradeAIRModule \
	-Wl,-U,_MTLMetalLibCreateExecutableWithTriple \
	-Wl,-U,_MTLMetalFunctionCreate \
	-Wl,-U,_MTLMetalLibInsertFunction \
	-Wl,-U,_MTLWriteMetalLibToMemoryBuffer
# The HAL plugin audiomxd loads for the virtio-snd device. AudioServerDriver
# is private and not in the SDK, so its classes link against the stub beside
# the sources. The bundle is flat, as iOS HAL plugins are, and signed whole.
VIRTIOSOUND := $(STAGE)/virtiosound/VPhoneVirtIOSound.driver
VIRTIOSOUND_SOURCES := $(wildcard VirtIOSound/*.m VirtIOSound/*.c)
VIRTIOSOUND_INCLUDES := $(wildcard VirtIOSound/*.h) VirtIOSound/Info.plist VirtIOSound/AudioServerDriver.tbd
ARTIFACTS := $(IOS16DESKTOP) $(IOS16MIGRATION) $(IOS17DESKTOP) $(CAMFIX) $(VCAMCAPTURED) $(LAUNCHHOOK) $(SYSTEMHOOK) $(MISFIX) $(HAPTICSFIX) $(BATTERYHEALTHFIX) $(DEVICEHUBFIX) $(DEVICENAME) $(PREFSFIX) $(SIGNINFIX) $(GYROSCOPE) $(ACCELEROMETER) $(HINGE) $(BTHCI) $(PRODUCTTYPE) $(FOLDGUARD) $(FOLDDISPLAY) $(ATTITUDE) $(MEMORY_WARNING) $(CELLULAR) $(VIDEODECODE) $(HOMEPODDISPLAY) $(CRYPTEXSTAGING) $(HOMEPODPERSONA) $(HOMEPODMISFIX) $(HOMEPODSETUP) $(TVSETUPFOCUS) $(HOMEVIEW) $(GPU_PLUGIN) $(VIRTIOSOUND) $(VISIONOSIPC) $(VISIONOSPREFERENCES)
RAMDISK_BUILD := $(OUT)/ramdisk-build
RAMDISK_STAGE := $(STAGE)/ramdisk
RAMDISK_ARTIFACTS := $(RAMDISK_STAGE)/ramdisk-init $(RAMDISK_STAGE)/ramdisk-dropbear $(RAMDISK_STAGE)/ramdisk-sftp-server $(RAMDISK_STAGE)/ramdisk-sh $(RAMDISK_STAGE)/ramdisk-box
ARTIFACTS += $(RAMDISK_ARTIFACTS)
RAMDISK_INPUTS := $(sort $(shell find Ramdisk Vendor/dropbear -type f))

$(RAMDISK_STAGE)/.built: $(RAMDISK_INPUTS)
	@mkdir -p $(RAMDISK_BUILD) $(RAMDISK_STAGE)
	$(MAKE) -C Ramdisk BUILD_DIR="$(abspath $(RAMDISK_BUILD))" STAGE_DIR="$(abspath $(RAMDISK_STAGE))" all
	@touch $@

$(RAMDISK_ARTIFACTS): $(RAMDISK_STAGE)/.built
	@:

ifneq ($(wildcard libvmapplekrw/Makefile),)
VMAPPLEKRW_BUILD := $(OUT)/libvmapplekrw-build
VMAPPLEKRW_STAGE := $(STAGE)/libvmapplekrw
VMAPPLEKRW_KEXT := $(VMAPPLEKRW_STAGE)/libvmapplekrw.kext
VMAPPLEKRW_CLI := $(VMAPPLEKRW_STAGE)/vmapplekrw
VMAPPLEKRW_LIBKRW := $(VMAPPLEKRW_STAGE)/libkrw-vmapplekrw.dylib
VMAPPLEKRW_ARTIFACTS := $(VMAPPLEKRW_KEXT) $(VMAPPLEKRW_CLI) $(VMAPPLEKRW_LIBKRW) $(VMAPPLEKRW_STAGE)/LICENSE $(VMAPPLEKRW_STAGE)/README.md
ARTIFACTS += $(VMAPPLEKRW_ARTIFACTS)
endif
PLISTS := $(STAGE)/camfix/libcamfix.plist $(STAGE)/vcamcaptured/libvcamcaptured.plist \
	$(STAGE)/misfix/libmisfix.plist
GPU_PROVENANCE := $(STAGE)/gpu/README.md

# Directory timestamps also catch files removed from the wildcard inputs.

.PHONY: all gpu package test-loader-links test-roothide-dylib-signature test-injection-environment test-devicename test-vcam-dataplane test-virtiosound test-x1-lowering test-x1-emulation clean

all: $(ARTIFACTS) $(PLISTS) $(GPU_PROVENANCE)

.PHONY: test-homepod-display
test-homepod-display:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -DVP_HOMEPOD_DISPLAY_TESTING \
		-o $(OUT)/HomePodDisplayIdentityTests Tests/HomePodDisplayIdentityTests.m $(HOMEPODDISPLAY_SOURCES) -framework Foundation
	@$(OUT)/HomePodDisplayIdentityTests

.PHONY: test-homepod-welcome
test-homepod-welcome:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IHomePodDisplay \
		-o $(OUT)/HomePodWelcomeStateTests Tests/HomePodWelcomeStateTests.m HomePodDisplay/VPHomePodWelcomeState.m -framework Foundation
	@$(OUT)/HomePodWelcomeStateTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IHomePodDisplay \
		-o $(OUT)/HomePodWelcomeTests Tests/HomePodWelcomeTests.m HomePodDisplay/VPHomePodWelcomeState.m -framework Foundation
	@$(OUT)/HomePodWelcomeTests

.PHONY: test-homepod-siri-speech
test-homepod-siri-speech:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
		-o $(OUT)/HomePodSiriSpeechTests Tests/HomePodSiriSpeechTests.m -framework Foundation
	@$(OUT)/HomePodSiriSpeechTests

.PHONY: test-homepod-sound-glow
test-homepod-sound-glow:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
		-o $(OUT)/HomePodSoundGlowTests Tests/HomePodSoundGlowTests.m -framework Foundation
	@$(OUT)/HomePodSoundGlowTests

gpu: $(GPU_PLUGIN)

package: all
	@rm -f $(ARCHIVE)
	@/usr/bin/tar -cf $(ARCHIVE) -C $(STAGE) ios16desktop ios16migration ios17desktop camfix vcamcaptured launchhook systemhook misfix hapticsfix batteryhealthfix devicehubfix devicename prefsfix signinfix gyroscope accelerometer hinge bthci producttype foldguard attitude memorywarning cellular videodecode homepoddisplay cryptexstaging homepodpersona homepodmisfix homepodsetup tvsetupfocus homeview gpu virtiosound folddisplay visionosipc visionospreferences ramdisk
	@echo "Packaged $(ARCHIVE)"

test-loader-links:
	@mkdir -p $(OUT)
	/usr/bin/clang -Wall -Wextra -Werror -o $(OUT)/RootHideLoaderLinksTests \
		Tests/RootHideLoaderLinksTests.c Shared/RootHideLoaderLinks.c
	@$(OUT)/RootHideLoaderLinksTests

test-roothide-dylib-signature:
	@mkdir -p $(OUT)
	/usr/bin/clang -Wall -Wextra -Werror -fsanitize=address,undefined -o $(OUT)/RootHideDylibSignatureTests \
		Tests/RootHideDylibSignatureTests.c Shared/RootHideDylibSignature.c
	@$(OUT)/RootHideDylibSignatureTests

test-injection-environment:
	@mkdir -p $(OUT)
	/usr/bin/clang -Wall -Wextra -Werror -Wno-unused-function -Wno-write-strings \
		-DVP_TEST_LIBRARY_DIR='"$(OUT)/injection-libraries"' \
		-o $(OUT)/InjectionEnvironmentTests Tests/InjectionEnvironmentTests.c
	@$(OUT)/InjectionEnvironmentTests

test-x1-lowering:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -ILaunchHook \
		-o $(OUT)/X1LoweringTests Tests/X1LoweringTests.c LaunchHook/VPhoneX1Lowering.c
	@$(OUT)/X1LoweringTests

test-x1-emulation:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -fsanitize=address,undefined -ILaunchHook \
		-o $(OUT)/X1EmulationTests Tests/X1EmulationTests.c LaunchHook/VPhoneX1Emulation.c
	@$(OUT)/X1EmulationTests

# Host proof harness for the compiler plugin's OpenGL ES path: the AIR modules
# AppleMetalGLRenderer hands it, through the plugin and into the host's Metal.
# The plugin resolves libLLVM and libGPUCompiler at load, so it and the tests
# are one dylib the runner loads after them.
.PHONY: test-gles-air
test-gles-air:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -O1 -Wall -Wextra -IGraphicLoader -dynamiclib -Wl,-undefined,dynamic_lookup \
		-o $(OUT)/GLESAIRTests.dylib Tests/GLESAIRTests.mm $(GPU_PLUGIN_SOURCES) -framework Foundation -framework Metal
	xcrun --sdk macosx clang -Wall -Wextra -Werror -o $(OUT)/GLESAIRTestRunner Tests/GLESAIRTestRunner.c
	@$(OUT)/GLESAIRTestRunner $(OUT)/GLESAIRTests.dylib Tests/GLESAIRFixtures

# Host proof harness for libdevicename's name decoding, configd publication
# rewrite and lockdownd rename decision.
test-devicename:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IDeviceName \
		-o $(OUT)/DeviceNameTests \
		Tests/DeviceNameTests.c DeviceName/DeviceNamePolicy.c \
		-framework CoreFoundation
	@$(OUT)/DeviceNameTests

# Host proof harness for the virtio-snd format choice, the rings, the input
# reader, the capture's low cut, the clock, the capture rate converter and the
# speaker's reported latency.
test-virtiosound:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IVirtIOSound \
		-o $(OUT)/VirtIOSoundTests \
		Tests/VirtIOSoundTests.c VirtIOSound/VPVirtIOSoundProtocol.c VirtIOSound/VPVirtIOSoundRing.c \
		VirtIOSound/VPVirtIOSoundFilter.c
	@$(OUT)/VirtIOSoundTests
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IVirtIOSound \
		-o $(OUT)/VirtIOSoundClockTests \
		Tests/VirtIOSoundClockTests.c VirtIOSound/VPVirtIOSoundClock.c
	@$(OUT)/VirtIOSoundClockTests
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IVirtIOSound \
		-o $(OUT)/VirtIOSoundConverterTests \
		Tests/VirtIOSoundConverterTests.c VirtIOSound/VPVirtIOSoundConverter.c
	@$(OUT)/VirtIOSoundConverterTests
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IVirtIOSound \
		-o $(OUT)/VirtIOSoundLatencyTests \
		Tests/VirtIOSoundLatencyTests.c VirtIOSound/VPVirtIOSoundLatency.c
	@$(OUT)/VirtIOSoundLatencyTests

# Host proof harness for the camera data plane the guest hooks share.
test-vcam-dataplane:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
		$(addprefix -I,$(VCAM_SHARED_DIRS)) \
		-o $(OUT)/VCamDataPlaneTests \
		Tests/VCamDataPlaneTests.c $(call find_sources,$(VCAM_SHARED_DIRS)) \
		-framework CoreMedia -framework CoreVideo -framework CoreFoundation \
		-framework CoreGraphics
	@$(OUT)/VCamDataPlaneTests

$(STAGE)/camfix $(STAGE)/vcamcaptured $(STAGE)/launchhook $(STAGE)/systemhook $(STAGE)/misfix $(STAGE)/hapticsfix $(STAGE)/batteryhealthfix $(STAGE)/devicehubfix $(STAGE)/devicename $(STAGE)/prefsfix $(STAGE)/signinfix $(STAGE)/gyroscope $(STAGE)/accelerometer $(STAGE)/hinge $(STAGE)/bthci $(STAGE)/producttype $(STAGE)/foldguard $(STAGE)/folddisplay $(STAGE)/attitude $(STAGE)/memorywarning $(STAGE)/cellular $(STAGE)/gpu $(STAGE)/virtiosound:
	@mkdir -p $@

$(CAMFIX): $(CAMFIX_SOURCES) $(CAMFIX_INPUTS) | $(STAGE)/camfix
	$(CLANG) $(COMMON_FLAGS) -Wall -Wextra -Wno-unused-parameter $(CAMFIX_INCLUDE_FLAGS) -dynamiclib \
		-install_name @rpath/libcamfix.dylib \
		-o $@ $(CAMFIX_SOURCES) \
		-framework Foundation -framework AVFoundation -framework ImageIO \
		-framework IOSurface -framework CoreMedia -framework CoreVideo \
		-framework CoreGraphics -framework QuartzCore -framework Accelerate
	@codesign --force --sign - $@

$(VCAMCAPTURED): $(VCAMCAPTURED_SOURCES) $(VCAMCAPTURED_INPUTS) | $(STAGE)/vcamcaptured
	$(CLANG) $(COMMON_FLAGS) -Wall -Wextra -Wno-unused-parameter $(VCAMCAPTURED_INCLUDE_FLAGS) -dynamiclib \
		-install_name @rpath/libvcamcaptured.dylib \
		-o $@ $(VCAMCAPTURED_SOURCES) \
		-framework Foundation -framework CoreMedia -framework CoreVideo \
		-framework CoreGraphics
	@codesign --force --sign - $@

$(MACHPORTS_STAMP): Shared/VPhoneMachPorts.defs $(MACOS_SDK)/usr/include/mach/task.defs
	@mkdir -p $(MACHPORTS_GENERATED)
	xcrun --sdk macosx mig -arch arm64 -isysroot $(MACOS_SDK) \
		-server /dev/null -sheader /dev/null \
		-user $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c \
		-header $(MACHPORTS_GENERATED)/VPhoneMachPortsRPC.h Shared/VPhoneMachPorts.defs
	/usr/bin/sed -i '' 's/msg_result = mach_msg(/msg_result = vp_mach_msg_kobject(/g' $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c
	@/usr/bin/grep -q 'msg_result = vp_mach_msg_kobject(' $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c
	@! /usr/bin/grep -q 'msg_result = mach_msg(' $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c
	@touch $@

$(LAUNCHHOOK): $(LAUNCHHOOK_SOURCES) $(LAUNCHHOOK_INCLUDES) LaunchHook Shared $(MACH_EXC_DEFS) $(MACHPORTS_STAMP) | $(STAGE)/launchhook
	@mkdir -p $(LAUNCHHOOK_GENERATED)
	xcrun --sdk macosx mig -arch arm64 -isysroot $(MACOS_SDK) \
		-server $(LAUNCHHOOK_GENERATED)/mach_excServer.c \
		-sheader $(LAUNCHHOOK_GENERATED)/mach_excServer.h \
		-user $(LAUNCHHOOK_GENERATED)/mach_excUser.c \
		-header $(LAUNCHHOOK_GENERATED)/mach_exc.h $(MACH_EXC_DEFS)
	/usr/bin/sed -i '' 's/msg_result = mach_msg(/msg_result = vp_mach_msg_kobject(/g' \
		$(LAUNCHHOOK_GENERATED)/mach_excUser.c
	@/usr/bin/grep -q 'msg_result = vp_mach_msg_kobject(' $(LAUNCHHOOK_GENERATED)/mach_excUser.c
	@! /usr/bin/grep -q 'msg_result = mach_msg(' $(LAUNCHHOOK_GENERATED)/mach_excUser.c
	$(CLANG) $(GUEST_C_FLAGS) -dynamiclib \
		-I$(LAUNCHHOOK_GENERATED) -I$(MACHPORTS_GENERATED) -ILaunchHook -include VPhoneMachMessage.h \
		-install_name /usr/lib/launchdhook-vphone.dylib \
		-o $@ $(LAUNCHHOOK_SOURCES) $(LAUNCHHOOK_GENERATED)/mach_excServer.c \
		$(LAUNCHHOOK_GENERATED)/mach_excUser.c $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(SYSTEMHOOK): $(SYSTEMHOOK_SOURCES) $(SYSTEMHOOK_INCLUDES) SystemHook Shared $(MACHPORTS_STAMP) | $(STAGE)/systemhook
	$(CLANG) $(GUEST_C_FLAGS) -dynamiclib \
		-I$(MACHPORTS_GENERATED) -ILaunchHook -include VPhoneMachMessage.h \
		-install_name /usr/lib/SystemHook-vphone.dylib \
		-o $@ $(SYSTEMHOOK_SOURCES) $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c -framework IOKit -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(MISFIX): $(MISFIX_SOURCES) $(MISFIX_INCLUDES) MISFix | $(STAGE)/misfix
	$(CLANG) $(GUEST_C_FLAGS) -dynamiclib \
		-install_name /usr/lib/libmisfix.dylib \
		-o $@ $(MISFIX_SOURCES) \
		-framework CoreFoundation -lmis -lMobileGestalt -lobjc \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(HAPTICSFIX): $(HAPTICSFIX_SOURCES) $(HAPTICSFIX_INCLUDES) HapticsFix | $(STAGE)/hapticsfix
	$(CLANG) $(GUEST_C_FLAGS) -dynamiclib \
		-install_name /usr/lib/libhapticsfix.dylib \
		-o $@ $(HAPTICSFIX_SOURCES) -lobjc \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(STAGE)/videodecode:
	@mkdir -p $@

$(VIDEODECODE): $(VIDEODECODE_SOURCES) $(VIDEODECODE_INPUTS) Makefile | $(STAGE)/videodecode
	# Admission follows the guest cache, including older compatible userlands.
	$(CLANG) -arch arm64e -miphoneos-version-min=16.0 -Os -DNDEBUG -fobjc-arc -fblocks -Wall -Wextra -Werror -IMISFix -dynamiclib \
		-install_name /usr/lib/libvphonevideodecode.dylib -o $@ $(VIDEODECODE_SOURCES) \
		-framework Foundation -framework VideoToolbox -framework CoreMedia -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(PRODUCTTYPE): $(PRODUCTTYPE_SOURCES) $(PRODUCTTYPE_INPUTS) | $(STAGE)/producttype
	$(CLANG) $(GUEST_C_FLAGS) -Wall -Wextra -Werror -dynamiclib \
		-install_name /usr/lib/libvphoneproducttype.dylib -o $@ $(PRODUCTTYPE_SOURCES) \
		-framework CoreFoundation -lMobileGestalt -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

.PHONY: test-product-type
test-product-type:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -fsanitize=address,undefined -IProductType \
		-o $(OUT)/ProductTypeConfigTests Tests/ProductTypeConfigTests.c ProductType/VPhoneProductTypeConfig.c \
		-framework CoreFoundation
	@$(OUT)/ProductTypeConfigTests

.PHONY: test-video-decode-flow test-video-decode-hooks
test-video-decode-flow:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fblocks -Wall -Wextra -Werror -IVideoDecodeFix \
		-o $(OUT)/VideoDecodeFlowTests Tests/VideoDecodeFlowTests.c VideoDecodeFix/VPVideoDecodeFlow.c
	@$(OUT)/VideoDecodeFlowTests

test-video-decode-hooks:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Os -fobjc-arc -fblocks -Wall -Wextra -Werror -IMISFix \
		-o $(OUT)/VideoDecodeHooksTests Tests/VideoDecodeHooksTests.m VideoDecodeFix/VPVideoDecodeFlow.c \
		-framework Foundation -framework VideoToolbox -framework CoreMedia
	@$(OUT)/VideoDecodeHooksTests

$(BATTERYHEALTHFIX): $(BATTERYHEALTHFIX_SOURCES) $(BATTERYHEALTHFIX_INCLUDES) BatteryHealthFix | $(STAGE)/batteryhealthfix
	$(CLANG) $(GUEST_C_FLAGS) -dynamiclib \
		-install_name /usr/lib/libbatteryhealthfix.dylib \
		-o $@ $(BATTERYHEALTHFIX_SOURCES) \
		-framework CoreFoundation -framework IOKit -lMobileGestalt \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(DEVICEHUBFIX): $(DEVICEHUBFIX_SOURCES) $(DEVICEHUBFIX_INCLUDES) DeviceHubFix | $(STAGE)/devicehubfix
	$(CLANG) $(COMMON_FLAGS) -dynamiclib \
		-install_name /usr/lib/libdevicehubfix.dylib \
		-o $@ $(DEVICEHUBFIX_SOURCES) $(DEVICEHUBFIX_DYNAMIC_LOOKUP_SYMS) \
		-framework Foundation -framework CoreVideo -framework IOSurface -lMobileGestalt \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(DEVICENAME): $(DEVICENAME_SOURCES) $(DEVICENAME_INCLUDES) DeviceName | $(STAGE)/devicename
	$(CLANG) $(GUEST_C_FLAGS) -Wall -Wextra -Werror -dynamiclib \
		-install_name /usr/lib/libdevicename.dylib \
		-o $@ $(DEVICENAME_SOURCES) \
		-framework CoreFoundation -framework SystemConfiguration \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(PREFSFIX): $(PREFSFIX_SOURCES) $(PREFSFIX_INCLUDES) PrefsFix | $(STAGE)/prefsfix
	$(CLANG) $(COMMON_FLAGS) -dynamiclib \
		-install_name /usr/lib/libprefsfix.dylib \
		-o $@ $(PREFSFIX_SOURCES) \
		-framework Foundation -lobjc \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(SIGNINFIX): $(SIGNINFIX_SOURCES) $(SIGNINFIX_INCLUDES) SignInFix | $(STAGE)/signinfix
	$(CLANG) $(COMMON_FLAGS) -dynamiclib \
		-install_name /usr/lib/libsigninfix.dylib \
		-o $@ $(SIGNINFIX_SOURCES) \
		-framework Foundation -lobjc \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(GYROSCOPE): $(GYROSCOPE_SOURCES) $(GYROSCOPE_INPUTS) | $(STAGE)/gyroscope
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonegyro.dylib -o $@ $(GYROSCOPE_SOURCES) \
		-framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(ACCELEROMETER): $(ACCELEROMETER_SOURCES) $(ACCELEROMETER_INPUTS) | $(STAGE)/accelerometer
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphoneaccelerometer.dylib -o $@ $(ACCELEROMETER_SOURCES) \
		-framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(HINGE): $(HINGE_SOURCES) $(HINGE_INPUTS) | $(STAGE)/hinge
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonehinge.dylib -o $@ $(HINGE_SOURCES) \
		-framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(BTHCI): $(BTHCI_SOURCES) $(BTHCI_INPUTS) | $(STAGE)/bthci
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonebthci.dylib -o $@ $(BTHCI_SOURCES) \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(FOLDGUARD): $(FOLDGUARD_SOURCES) $(FOLDGUARD_INPUTS) | $(STAGE)/foldguard
	$(CLANG) $(COMMON_FLAGS) -Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonefoldguard.dylib -o $@ $(FOLDGUARD_SOURCES) \
		-framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(FOLDDISPLAY): $(FOLDDISPLAY_SOURCES) $(FOLDDISPLAY_INPUTS) | $(STAGE)/folddisplay
	$(CLANG) $(COMMON_FLAGS) -Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonefolddisplay.dylib -o $@ $(FOLDDISPLAY_SOURCES) \
		-framework Foundation -framework CoreGraphics -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

.PHONY: test-gyroscope test-accelerometer test-hinge
test-accelerometer:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAccelerometer \
		-o $(OUT)/AccelerometerTests Tests/AccelerometerTests.m Accelerometer/VPhoneOrientationSink.m \
		Accelerometer/VPhoneSpringBoardOrientation.m -framework Foundation
	@$(OUT)/AccelerometerTests

.PHONY: test-springboard-orientation
test-springboard-orientation:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAccelerometer \
		-o $(OUT)/SpringBoardOrientationTests Tests/SpringBoardOrientationTests.m \
		Accelerometer/VPhoneSpringBoardOrientation.m -framework Foundation
	@$(OUT)/SpringBoardOrientationTests

.PHONY: test-orientation-sink
test-orientation-sink:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAccelerometer \
		-o $(OUT)/OrientationSinkTests Tests/OrientationSinkTests.m \
		Accelerometer/VPhoneOrientationSink.m -framework Foundation
	@$(OUT)/OrientationSinkTests

# What every process is told about the Duo's render displays, and what the Mac
# is shown of the external one.
.PHONY: test-external-display
test-external-display:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function \
		-o $(OUT)/ExternalDisplayTests Tests/ExternalDisplayTests.m FoldDisplay/FoldDisplaySupport.m \
		-framework Foundation -framework CoreGraphics
	@$(OUT)/ExternalDisplayTests
	@$(OUT)/ExternalDisplayTests not-listed
	xcrun --sdk macosx clang -arch arm64 -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -Wno-unused-function \
		-o $(OUT)/ExternalPictureTests Tests/ExternalPictureTests.m FoldDisplay/FoldDisplaySupport.m \
		-framework Foundation -framework CoreGraphics -framework QuartzCore
	@$(OUT)/ExternalPictureTests

# The hinge's transport and, on a Mac whose IOKit has them, the host-control
# dictionaries serialized, read back and wrapped in a vendor-defined event as
# the guest library does.
test-hinge: test-hinge-sweep test-hinge-startup test-external-display
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IHinge \
		-o $(OUT)/HingeTests Tests/HingeTests.m -framework Foundation
	@$(OUT)/HingeTests

.PHONY: test-hinge-startup
test-hinge-startup:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -fblocks -Wall -Wextra -Werror -Wno-unused-parameter -IHinge \
		-o $(OUT)/HingeStartupTests Tests/HingeStartupTests.m Hinge/VPhoneHingeSweep.c -framework Foundation
	@$(OUT)/HingeStartupTests

.PHONY: test-hinge-sweep
test-hinge-sweep:
	@mkdir -p $(OUT)
	$(CC) -std=c11 -Wall -Wextra -Werror -o $(OUT)/HingeSweepTests \
		Tests/HingeSweepTests.c Hinge/VPhoneHingeSweep.c -lm
	@$(OUT)/HingeSweepTests

.PHONY: test-bthci
test-bthci:
	@mkdir -p $(OUT)
	$(CC) -std=c11 -Wall -Wextra -Werror -o $(OUT)/BTHCITransportTests -IBTHCITransport \
		Tests/BTHCITransportTests.c BTHCITransport/VPhoneBTHCILocator.c \
		BTHCITransport/VPhoneBTHCIQueue.c -lm
	@$(OUT)/BTHCITransportTests
	$(CC) -std=c11 -Wall -Wextra -Werror -o $(OUT)/BTHCIShimTests -IBTHCITransport \
		Tests/BTHCIShimTests.c BTHCITransport/VPhoneBTHCILocator.c \
		BTHCITransport/VPhoneBTHCIQueue.c -lm
	@$(OUT)/BTHCIShimTests

$(MEMORY_WARNING): MemoryWarning/VPhoneMemoryWarning.m | $(STAGE)/memorywarning
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
	    -Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
	    -install_name /usr/lib/libvphonememorywarning.dylib -o $@ $^ \
	    -framework Foundation -framework UIKit -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(CELLULAR): Cellular/VPhoneCellular.m Cellular/VPhoneCellularStatus.m Cellular/VPhoneCellularSettings.m Cellular/VPhoneCellularState.h | $(STAGE)/cellular
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -dynamiclib -install_name /usr/lib/libvphonecellular.dylib \
		-o $@ $(filter %.m,$^) -framework UIKit -framework Foundation -framework CoreTelephony -lMobileGestalt -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(ATTITUDE): $(ATTITUDE_SOURCES) $(ATTITUDE_INPUTS) | $(STAGE)/attitude
	$(CLANG) -arch arm64e -miphoneos-version-min=18.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphoneattitude.dylib -o $@ $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(HOMEPODDISPLAY): $(HOMEPODDISPLAY_SOURCES) $(HOMEPODDISPLAY_INPUTS)
	@mkdir -p $(STAGE)/homepoddisplay
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -dynamiclib -install_name /usr/lib/libvphonehomepoddisplay.dylib \
		-o $@ $(HOMEPODDISPLAY_SOURCES) -framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(HOMEPODMISFIX): $(HOMEPODMISFIX_INPUTS)
	@mkdir -p $(STAGE)/homepodmisfix
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.0 -Os -dynamiclib \
		-install_name /usr/lib/libvphonehomepodmisfix.dylib \
		-DVPHONE_MIS_SIGNATURE_ONLY=1 -o $@ $(HOMEPODMISFIX_SOURCES) -framework CoreFoundation -lmis -lobjc \
		-Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(HOMEPODPERSONA): $(HOMEPODPERSONA_INPUTS)
	@mkdir -p $(STAGE)/homepodpersona
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.0 -Os \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphoneinstallpersona.dylib \
		-o $@ $< -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

# Pure libSystem imports are shared with visionOS. Build with the installed iOS
# SDK and retag only LC_BUILD_VERSION before signing the staged library.
.PHONY: visionos-ipc test-visionos-ipc
visionos-ipc: $(VISIONOSIPC)

$(VISIONOSIPC): $(VISIONOSIPC_INPUTS)
	@mkdir -p $(STAGE)/visionosipc
	$(CLANG) $(GUEST_C_FLAGS) -Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonevisionosipc.dylib \
		-o $@ $(VISIONOSIPC_SOURCE) -Wl,-not_for_dyld_shared_cache -Wl,-no_adhoc_codesign
	xcrun vtool -set-build-version 11 26.4 26.4 -replace -output $@ $@
	@codesign --force --sign - $@

test-visionos-ipc:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
		-o $(OUT)/VisionOSIPCTests VisionOSIPC/Tests/VisionOSIPCTests.c
	@$(OUT)/VisionOSIPCTests

$(CRYPTEXSTAGING): $(CRYPTEXSTAGING_SOURCE) Shared/CryptexDDISEPStorage.h
	@mkdir -p $(STAGE)/cryptexstaging
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.0 -Os \
		-Wall -Wextra -Werror -Wno-unused-parameter -dynamiclib \
		-install_name /usr/lib/libvphonecryptexstaging.dylib \
		-o $@ $< -framework CoreFoundation -lcryptex_core -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

.PHONY: test-cryptex-staging
test-cryptex-staging:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
		-o $(OUT)/CryptexStagingTests Tests/CryptexStagingTests.c -framework CoreFoundation
	@$(OUT)/CryptexStagingTests

$(HOMEVIEW): HomeView/libvphonehomeview.m
	@mkdir -p $(STAGE)/homeview
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -dynamiclib -install_name /usr/lib/vphome \
		-o $@ $< -framework Network -framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

.PHONY: test-homeview-network
test-homeview-network:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -fobjc-arc -Wall -Wextra -Werror \
		-o $(OUT)/HomeViewNetworkTests Tests/HomeViewNetworkTests.m -framework Network -framework Foundation
	@$(OUT)/HomeViewNetworkTests

$(TVSETUPFOCUS): $(TVSETUPFOCUS_SOURCES) $(TVSETUPFOCUS_INPUTS)
	@mkdir -p $(STAGE)/tvsetupfocus
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.2 -Os -fobjc-arc \
		-Wall -Wextra -Werror -dynamiclib -install_name /usr/lib/libvphonetvsetupfocus.dylib \
		-o $@ $(TVSETUPFOCUS_SOURCES) -framework UIKit -framework Foundation -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(HOMEPODSETUP): $(HOMEPODSETUP_SOURCES) $(HOMEPODSETUP_INPUTS)
	@mkdir -p $(STAGE)/homepodsetup
	xcrun --sdk appletvos clang -arch arm64e -mtvos-version-min=27.0 -Os -fobjc-arc \
		-Wall -Wextra -Werror -o $@ $(HOMEPODSETUP_SOURCES) -framework Foundation
	@cp HomePodSetup/com.vphone.homepod-setup.plist $(STAGE)/homepodsetup/
	@codesign --force --sign - $@

.PHONY: visionos-preferences test-visionos-preferences
visionos-preferences: $(VISIONOSPREFERENCES)

$(VISIONOSPREFERENCES): $(VISIONOSPREFERENCES_SOURCES) $(VISIONOSPREFERENCES_INPUTS)
	@mkdir -p $(STAGE)/visionospreferences
	$(CLANG) $(GUEST_C_FLAGS) -fobjc-arc -fblocks \
		-Wall -Wextra -Werror -o $@ $(VISIONOSPREFERENCES_SOURCES) -framework Foundation
	# Built against the iOS SDK, like the IPC adapter, so a bundle build needs no
	# visionOS platform; the guest still loads it only as a visionOS executable.
	xcrun vtool -set-build-version 11 26.4 26.4 -replace -output $@ $@
	@cp VisionOSPreferences/com.vphone.visionos-preferences.plist $(STAGE)/visionospreferences/
	@codesign --force --sign - $@

test-visionos-preferences:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -fblocks -Wall -Wextra -Werror -IVisionOSPreferences \
		Tests/VisionOSPreferencesTests.m VisionOSPreferences/VisionOSBuddyPreferences.m \
		-framework Foundation -o $(OUT)/visionos-preferences-tests
	$(OUT)/visionos-preferences-tests

.PHONY: test-homepod-setup
test-homepod-setup:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IHomePodSetup \
		-o $(OUT)/HomePodSetupTests Tests/HomePodSetupTests.m HomePodSetup/HomePodSetupState.m -framework Foundation
	@$(OUT)/HomePodSetupTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IHomePodSetup \
		-o $(OUT)/HomePodSetupProcessTests Tests/HomePodSetupProcessTests.m HomePodSetup/HomePodSetupProcesses.m -framework Foundation
	@$(OUT)/HomePodSetupProcessTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IHomePodSetup \
		-o $(OUT)/HomePodAirPlayTests Tests/HomePodAirPlayTests.m HomePodSetup/HomePodSetupState.m HomePodSetup/HomePodSetupProcesses.m -framework Foundation
	@$(OUT)/HomePodAirPlayTests

.PHONY: test-cellular
test-cellular:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror \
		-o $(OUT)/CellularTests Tests/CellularTests.m -framework Foundation
	@$(OUT)/CellularTests
	xcrun --sdk macosx swiftc -o $(OUT)/CellularPanelTests Tests/CellularPanelTests.swift \
		../VPhoneExecutable/VPhoneVirtualization/UI/UserInterface/Panels/VPhoneCellularConfiguration.swift
	@$(OUT)/CellularPanelTests

.PHONY: test-memory-warning
test-memory-warning:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter \
		-o $(OUT)/MemoryWarningTests Tests/MemoryWarningTests.m -framework Foundation
	@$(OUT)/MemoryWarningTests

.PHONY: test-attitude test-raw-motion
test-attitude:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-o $(OUT)/AttitudeTests Tests/AttitudeTests.m Attitude/VPhoneAttitudeSample.m \
		-framework Foundation -framework CoreMotion
	@$(OUT)/AttitudeTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.attitude.host-test"' \
		-DVP_GYRO_NOTIFICATION='"com.vphone.motion.gyroscope.attitude-host-test"' \
		-o $(OUT)/AttitudeHookTests Tests/AttitudeHookTests.m $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion
	@$(OUT)/AttitudeHookTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.attitude.lock-order-test"' \
		-DVP_GYRO_NOTIFICATION='"com.vphone.motion.gyroscope.attitude-lock-order-test"' \
		-o $(OUT)/AttitudeLockOrderTests Tests/AttitudeLockOrderTests.m $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion
	@$(OUT)/AttitudeLockOrderTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.attitude.lifecycle-test"' \
		-DVP_GYRO_NOTIFICATION='"com.vphone.motion.gyroscope.attitude-lifecycle-test"' \
		-DVP_ATTITUDE_MANAGER_CLASS='"VPhoneTestMotionManager"' \
		-o $(OUT)/AttitudeLifecycleTests Tests/AttitudeLifecycleTests.m $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion
	@$(OUT)/AttitudeLifecycleTests
	@mkdir -p $(OUT)/attitude-scope/System/Library/CoreServices/SpringBoard.app
	@cp $(OUT)/AttitudeLifecycleTests $(OUT)/attitude-scope/System/Library/CoreServices/SpringBoard.app/SpringBoard
	@$(OUT)/attitude-scope/System/Library/CoreServices/SpringBoard.app/SpringBoard

test-raw-motion:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.altimeter.host-test"' \
		-o $(OUT)/AltimeterTests Tests/AltimeterTests.m Attitude/VPhoneAltimeter.m \
		-framework Foundation -framework CoreMotion
	@$(OUT)/AltimeterTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-o $(OUT)/RawMotionTests Tests/RawMotionTests.m Attitude/VPhoneAttitudeSample.m Attitude/VPhoneRawMotionSample.m \
		-framework Foundation -framework CoreMotion
	@$(OUT)/RawMotionTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.raw.attitude-host-test"' \
		-DVP_GYRO_NOTIFICATION='"com.vphone.motion.raw.gyro-host-test"' \
		-o $(OUT)/RawMotionHookTests Tests/RawMotionHookTests.m $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion
	@$(OUT)/RawMotionHookTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.raw.attitude-lock-order-test"' \
		-DVP_GYRO_NOTIFICATION='"com.vphone.motion.raw.gyro-lock-order-test"' \
		-o $(OUT)/RawMotionLockOrderTests Tests/RawMotionLockOrderTests.m $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion
	@$(OUT)/RawMotionLockOrderTests
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -Wno-unused-parameter -IAttitude \
		-DVP_ATTITUDE_NOTIFICATION='"com.vphone.motion.raw.attitude-lifecycle-test"' \
		-DVP_GYRO_NOTIFICATION='"com.vphone.motion.raw.gyro-lifecycle-test"' \
		-DVP_RAW_MOTION_MANAGER_CLASS='"VPhoneTestRawMotionManager"' \
		-o $(OUT)/RawMotionLifecycleTests Tests/RawMotionLifecycleTests.m $(ATTITUDE_SOURCES) \
		-framework Foundation -framework CoreMotion
	@$(OUT)/RawMotionLifecycleTests
	@mkdir -p $(OUT)/raw-motion-scope/System/Library/CoreServices/SpringBoard.app
	@cp $(OUT)/RawMotionLifecycleTests $(OUT)/raw-motion-scope/System/Library/CoreServices/SpringBoard.app/SpringBoard
	@$(OUT)/raw-motion-scope/System/Library/CoreServices/SpringBoard.app/SpringBoard

# With the other library on backboardd's HID services, so CI runs them together.
test-gyroscope: test-accelerometer test-springboard-orientation test-orientation-sink
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -IGyroscope \
		-o $(OUT)/GyroscopeTests Tests/GyroscopeTests.m -framework Foundation
	@$(OUT)/GyroscopeTests

$(STAGE)/misfix/libmisfix.plist: MISFix/libmisfix.plist | $(STAGE)/misfix
	@cp $< $@

$(GPU_PLUGIN): $(GPU_PLUGIN_SOURCES) $(GPU_PLUGIN_INCLUDES) GraphicLoader | $(STAGE)/gpu
	xcrun --sdk iphoneos clang++ -arch arm64e -miphoneos-version-min=26.1 \
		-std=c++17 -O2 -dynamiclib $(GPU_DYNAMIC_LOOKUP_SYMS) \
		-Wl,-not_for_dyld_shared_cache \
		-install_name /System/Library/Extensions/AppleParavirtGPUMetalIOGPUFamily.bundle/libAppleParavirtCompilerPluginIOGPUFamily.dylib \
		-o $@ $(GPU_PLUGIN_SOURCES)
	@codesign --force --sign - $@

$(VIRTIOSOUND): $(VIRTIOSOUND_SOURCES) $(VIRTIOSOUND_INCLUDES) VirtIOSound | $(STAGE)/virtiosound
	@rm -rf $@
	@mkdir -p $@
	$(CLANG) $(COMMON_FLAGS) -Wall -Wextra -Werror -fvisibility=hidden -bundle \
		-o $@/VPhoneVirtIOSound $(VIRTIOSOUND_SOURCES) \
		-framework Foundation -framework IOKit \
		VirtIOSound/AudioServerDriver.tbd -Wl,-not_for_dyld_shared_cache
	@cp VirtIOSound/Info.plist $@/Info.plist
	@codesign --force --sign - $@

$(STAGE)/camfix/libcamfix.plist: CamFix/libcamfix.plist | $(STAGE)/camfix
	@cp $< $@

$(STAGE)/vcamcaptured/libvcamcaptured.plist: VCamCaptured/libvcamcaptured.plist | $(STAGE)/vcamcaptured
	@cp $< $@

$(GPU_PROVENANCE): GraphicLoader/README.md | $(STAGE)/gpu
	@cp $< $@

clean:
	@rm -rf $(OUT)

# Host proof harness for the scan that finds cameracaptured's GPU prewarm call.
.PHONY: test-vcam-prewarm
test-vcam-prewarm:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IVCamCaptured/Prewarm \
		-o $(OUT)/VCamPrewarmScanTests \
		Tests/VCamPrewarmScanTests.c VCamCaptured/Prewarm/VCamPrewarmScan.c
	@$(OUT)/VCamPrewarmScanTests

# Host proof harness for the scan that finds the clock check of the session graph.
.PHONY: test-vcam-graph
test-vcam-graph:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -fsanitize=address,undefined -Wall -Wextra -Werror -IVCamCaptured/Graph \
		-o $(OUT)/VCamGraphScanTests \
		Tests/VCamGraphScanTests.c VCamCaptured/Graph/VCamGraphScan.c
	@$(OUT)/VCamGraphScanTests

# Host proof harness for the overrides of the synthetic camera device and stream.
.PHONY: test-vcam-overrides
test-vcam-overrides:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -fobjc-arc -fsanitize=address,undefined -Wall -Wextra -Wno-unused-parameter -Werror \
		-IVCamCaptured -IVCamCaptured/Synthetic -o $(OUT)/VCamSyntheticOverridesTests \
		Tests/VCamSyntheticOverridesTests.m VCamCaptured/Synthetic/VCamSyntheticOverrides.m -framework Foundation
	@$(OUT)/VCamSyntheticOverridesTests

# Host proof harness for the gate that runs cameracaptured's frame drive only
# while a camera client exists.
.PHONY: test-vcam-drive-gate
test-vcam-drive-gate:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -IVCamCaptured/Frames \
		-o $(OUT)/VCamDriveGateTests \
		Tests/VCamDriveGateTests.c VCamCaptured/Frames/VCamDriveGate.c
	@$(OUT)/VCamDriveGateTests

# Host proof harness for the camera identity table and the "cams" header key
# vphoned, libvcamcaptured and libcamfix share.
.PHONY: test-vcam-cameras
test-vcam-cameras:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -x objective-c -fobjc-arc -O1 -Wall -Wextra -Werror \
		-IVCamCaptured -framework Foundation \
		-o $(OUT)/VCamCameraIndexTests Tests/VCamCameraIndexTests.c
	@$(OUT)/VCamCameraIndexTests

# Host proof harness for camera-session weak registration during teardown.
.PHONY: test-camfix-session-reference
test-camfix-session-reference:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -O1 -Wall -Wextra -Werror \
		-ICamFix/Session -framework Foundation \
		-o $(OUT)/CamFixSessionReferenceTests Tests/CamFixSessionReferenceTests.m
	@$(OUT)/CamFixSessionReferenceTests

.PHONY: build-camfix-session-reproducer
build-camfix-session-reproducer:
	zsh Tests/CameraSessionReproducer/build.zsh "$(OUT)/camera-session-reproducer"

# Host proof harness for the callbacks that end a capture, failed ones too.
.PHONY: test-camfix-moment-capture
test-camfix-moment-capture:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -O1 -fsanitize=address,undefined \
		-Wall -Wextra -Wno-unused-parameter -Werror \
		-ICamFix -IVCamCaptured -IVCamDataPlane -framework Foundation \
		-o $(OUT)/CamFixMomentCaptureTests Tests/CamFixMomentCaptureTests.m CamFix/Photo/CamFixMomentCapture.m
	@$(OUT)/CamFixMomentCaptureTests

# Host proof harness for device zoom state, ramps and passthrough in libcamfix.
.PHONY: test-camfix-zoom
test-camfix-zoom:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -O1 -fsanitize=address,undefined \
		-Wall -Wextra -Wno-unused-parameter -Werror \
		-ICamFix -IVCamCaptured -IVCamDataPlane -framework Foundation \
		-o $(OUT)/CamFixZoomTests Tests/CamFixZoomTests.m CamFix/Device/CamFixZoom.m
	@$(OUT)/CamFixZoomTests

# Host proof harness for AVCaptureSession, AVCaptureInputPort and
# AVCaptureVideoPreviewLayer lifecycle hooks in libcamfix.
.PHONY: test-camfix-session-lifecycle
test-camfix-session-lifecycle:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -O1 -fsanitize=address,undefined \
		-Wall -Wextra -Wno-unused-parameter -Werror \
		-ICamFix -IVCamCaptured -IVCamDataPlane \
		-framework Foundation -framework CoreMedia -framework CoreGraphics -framework QuartzCore \
		-o $(OUT)/CamFixSessionLifecycleTests Tests/CamFixSessionLifecycleTests.m \
		CamFix/Session/CamFixSessionGuards.m CamFix/Preview/CamFixPreviewLayers.m
	@$(OUT)/CamFixSessionLifecycleTests

# Host proof harness for the crop, size and turn plan libcamfix uses for
# AVCaptureVideoDataOutput frames.
.PHONY: test-camfix-geometry
test-camfix-geometry:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -O1 -Wall -Wextra -Werror -ICamFix/Frame \
		-o $(OUT)/CamFixFrameGeometryTests \
		Tests/CamFixFrameGeometryTests.c CamFix/Frame/CamFixFrameGeometry.c
	@$(OUT)/CamFixFrameGeometryTests

.PHONY: test-installcoordination-persona
test-installcoordination-persona:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
		-o $(OUT)/InstallCoordinationPersonaTests Tests/InstallCoordinationPersonaTests.c
	@$(OUT)/InstallCoordinationPersonaTests

.PHONY: test-backboard-wirelessperception
test-backboard-wirelessperception:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -Wall -Wextra -Werror -Wno-unused-parameter \
		-o $(OUT)/BackboardWirelessPerceptionTests Tests/BackboardWirelessPerceptionTests.c
	@$(OUT)/BackboardWirelessPerceptionTests

.PHONY: test-jetsam-limits
test-jetsam-limits:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -Wall -Wextra -Werror -Wno-unused-function \
		-fsanitize=address,undefined \
		-o $(OUT)/JetsamLimitsTests Tests/JetsamLimitsTests.c
	@$(OUT)/JetsamLimitsTests

# The launchd hook's tests: CI names this target.
.PHONY: test-boot-root
test-boot-root: test-jetsam-limits
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -arch arm64 -O1 -Wall -Wextra -Werror \
		-o $(OUT)/BootRootTests Tests/BootRootTests.c
	@$(OUT)/BootRootTests

.PHONY: test-x1-exception-port test-x1-task-exceptions
test-x1-exception-port:
	@mkdir -p $(OUT)/generated/x1-exception-port
	xcrun --sdk macosx mig -arch arm64 -isysroot $(MACOS_SDK) \
		-server /dev/null -user /dev/null \
		-sheader $(OUT)/generated/x1-exception-port/mach_excServer.h \
		-header $(OUT)/generated/x1-exception-port/mach_exc.h $(MACH_EXC_DEFS)
	xcrun --sdk macosx clang -arch arm64 -Wall -Wextra -Werror -fsanitize=address,undefined \
		-I$(OUT)/generated/x1-exception-port -ILaunchHook -o $(OUT)/X1ExceptionPortTests \
		Tests/X1ExceptionPortTests.c LaunchHook/VPhoneX1Emulation.c LaunchHook/VPhoneX1Lowering.c
	@$(OUT)/X1ExceptionPortTests

# CI runs this one; it brings the port test along.
test-x1-task-exceptions: test-x1-exception-port
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -fsanitize=address,undefined \
		-o $(OUT)/X1TaskExceptionTests Tests/X1TaskExceptionTests.c
	@$(OUT)/X1TaskExceptionTests

.PHONY: test-flutter-remap test-flutter-remap-repair
test-flutter-remap:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -o $(OUT)/FlutterRemapPolicyTests Tests/FlutterRemapPolicyTests.c
	@$(OUT)/FlutterRemapPolicyTests

test-flutter-remap-repair:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -Wno-unused-function -o $(OUT)/FlutterRemapRepairTests Tests/FlutterRemapRepairTests.c
	@$(OUT)/FlutterRemapRepairTests

.PHONY: build-executable-remap-probe
build-executable-remap-probe:
	@mkdir -p $(OUT)
	xcrun --sdk iphoneos swiftc -target arm64-apple-ios26.0 -O Tests/ExecutableRemapProbe.swift -module-cache-path $(OUT)/probe-module-cache -o $(OUT)/ExecutableRemapProbe
	codesign --force --sign - --timestamp=none $(OUT)/ExecutableRemapProbe

$(IOS17DESKTOP): IOS17Desktop/libvphoneios17desktop.m
	@mkdir -p $(STAGE)/ios17desktop
	$(CLANG) $(COMMON_FLAGS) -dynamiclib -install_name /usr/lib/libvphoneios17desktop.dylib -o $@ $< -framework Foundation -lobjc -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

.PHONY: test-ios17-desktop
test-ios17-desktop:
	@mkdir -p ../.build/ios17-desktop-tests
	xcrun --sdk macosx clang -fobjc-arc -framework Foundation -Wno-unused-parameter -dynamiclib IOS17Desktop/libvphoneios17desktop.m -o ../.build/ios17-desktop-tests/hook.dylib
	xcrun --sdk macosx clang -fobjc-arc -framework Foundation Tests/IOS17DesktopTests.m -o ../.build/ios17-desktop-tests/test
	../.build/ios17-desktop-tests/test ../.build/ios17-desktop-tests/hook.dylib 17 SpringBoard
	../.build/ios17-desktop-tests/test ../.build/ios17-desktop-tests/hook.dylib 18 SpringBoard
	../.build/ios17-desktop-tests/test ../.build/ios17-desktop-tests/hook.dylib 17 OtherProcess

.PHONY: test-ios16-surface
test-ios16-surface:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -fsanitize=address,undefined -ISystemHook \
		-o $(OUT)/IOS16SurfaceReplyTest Tests/IOS16SurfaceReplyTest.c SystemHook/VPhoneIOS16SurfaceReply.c
	@$(OUT)/IOS16SurfaceReplyTest

.PHONY: test-ios18-gpu
test-ios18-gpu:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -fsanitize=address,undefined -ISystemHook \
		-o $(OUT)/IOS18GPUTransportTest Tests/IOS18GPUTransportTest.c SystemHook/VPhoneIOS18GPUTransport.c
	@$(OUT)/IOS18GPUTransportTest

.PHONY: test-paravirt-encoder
test-paravirt-encoder:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
		-DVP_PARAVIRT_MOCK_DRIVER -dynamiclib \
		-o $(OUT)/ParavirtEncoderMockDriver.dylib Tests/ParavirtEncoderEndEncodingTests.m \
		-framework Foundation -framework Metal
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
		-o $(OUT)/ParavirtEncoderEndEncodingTests Tests/ParavirtEncoderEndEncodingTests.m SystemHook/VPhoneParavirtEncoder.c \
		-framework Foundation -framework Metal
	@$(OUT)/ParavirtEncoderEndEncodingTests $(OUT)/ParavirtEncoderMockDriver.dylib

.PHONY: test-paravirt-memoryless
test-paravirt-memoryless:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
		-DVP_PARAVIRT_MOCK_DRIVER -dynamiclib \
		-o $(OUT)/ParavirtMemorylessMockDriver.dylib Tests/ParavirtMemorylessClearTests.m \
		-framework Foundation -framework Metal
	xcrun --sdk macosx clang -fobjc-arc -Wall -Wextra -Werror -fsanitize=address,undefined \
		-o $(OUT)/ParavirtMemorylessClearTests Tests/ParavirtMemorylessClearTests.m SystemHook/VPhoneParavirtMemoryless.c \
		-framework Foundation -framework Metal
	@$(OUT)/ParavirtMemorylessClearTests $(OUT)/ParavirtMemorylessMockDriver.dylib

.PHONY: test-mach-ports-compat
test-mach-ports-compat: $(MACHPORTS_STAMP)
	@mkdir -p ../.build/machports-test
	xcrun --sdk macosx clang -DVP_MACH_PORTS_COMPAT_TEST -IShared -ILaunchHook -I$(MACHPORTS_GENERATED) -include VPhoneMachMessage.h \
		Shared/VPhoneMachPortsCompat.c $(MACHPORTS_GENERATED)/VPhoneMachPortsUser.c LaunchHook/VPhoneMachMessage.c \
		Tests/MachPortsCompatTests.c -o ../.build/machports-test/test
	../.build/machports-test/test

$(IOS16MIGRATION): IOS16Migration/libvphoneios16migration.m
	@mkdir -p $(STAGE)/ios16migration
	$(CLANG) $(COMMON_FLAGS) -dynamiclib -install_name /usr/lib/libvphoneios16migration.dylib -o $@ $< -framework Foundation -lobjc -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

$(IOS16DESKTOP): IOS16Desktop/libvphoneios16desktop.m ../VPhoneDaemon/Native/Include/VPhoneIOS16LabPolicy.h
	@mkdir -p $(STAGE)/ios16desktop
	$(CLANG) $(COMMON_FLAGS) -I../VPhoneDaemon/Native/Include -dynamiclib -install_name /usr/lib/libvphoneios16desktop.dylib -o $@ $< -framework Foundation -lobjc -Wl,-not_for_dyld_shared_cache
	@codesign --force --sign - $@

RAMDISK_INPUTS := $(sort $(shell find Ramdisk Vendor/dropbear -type f))

$(RAMDISK_STAGE)/.built: $(RAMDISK_INPUTS)
	@mkdir -p $(RAMDISK_BUILD) $(RAMDISK_STAGE)
	$(MAKE) -C Ramdisk BUILD_DIR="$(abspath $(RAMDISK_BUILD))" STAGE_DIR="$(abspath $(RAMDISK_STAGE))" all
	@touch $@

$(RAMDISK_ARTIFACTS): $(RAMDISK_STAGE)/.built
	@:

ifneq ($(wildcard libvmapplekrw/Makefile),)
VMAPPLEKRW_INPUTS := $(sort $(shell find libvmapplekrw -type f))

$(VMAPPLEKRW_STAGE)/.built: $(VMAPPLEKRW_INPUTS)
	@mkdir -p $(VMAPPLEKRW_BUILD) $(VMAPPLEKRW_STAGE)
	$(MAKE) -C libvmapplekrw BUILD_DIR="$(abspath $(VMAPPLEKRW_BUILD))" kext guest
	@rm -rf $(VMAPPLEKRW_KEXT)
	@cp -R "$(VMAPPLEKRW_BUILD)/libvmapplekrw.kext" "$(VMAPPLEKRW_KEXT)"
	@codesign --force --sign - "$(VMAPPLEKRW_KEXT)"
	@cp "$(VMAPPLEKRW_BUILD)/guest/vmapplekrw" "$(VMAPPLEKRW_CLI)"
	@cp "$(VMAPPLEKRW_BUILD)/guest/libkrw-vmapplekrw.dylib" "$(VMAPPLEKRW_LIBKRW)"
	@cp libvmapplekrw/LICENSE "$(VMAPPLEKRW_STAGE)/LICENSE"
	@cp libvmapplekrw/README.md "$(VMAPPLEKRW_STAGE)/README.md"
	@touch $@

$(VMAPPLEKRW_ARTIFACTS): $(VMAPPLEKRW_STAGE)/.built
	@:

.PHONY: test-libvmapplekrw
test-libvmapplekrw:
	@mkdir -p $(VMAPPLEKRW_BUILD)
	$(MAKE) -C libvmapplekrw BUILD_DIR="$(abspath $(VMAPPLEKRW_BUILD))" test
endif

# iOS CLI, static library and libkrw plugin for `vm launch --enable-feature phyrw`.
# Intentionally kept out of VPhone.bundle and guest system disks; build on demand.
ifneq ($(wildcard libvmapplephyrw/Makefile),)
VMAPPLEPHYRW_BUILD := $(OUT)/libvmapplephyrw-build
VMAPPLEPHYRW_TEST_BUILD := $(OUT)/libvmapplephyrw-test

.PHONY: libvmapplephyrw test-libvmapplephyrw
libvmapplephyrw:
	$(MAKE) -C libvmapplephyrw BUILD_DIR="$(abspath $(VMAPPLEPHYRW_BUILD))" guest

test-libvmapplephyrw:
	$(MAKE) -C libvmapplephyrw BUILD_DIR="$(abspath $(VMAPPLEPHYRW_TEST_BUILD))" test
endif

.PHONY: test-ios16-lab-policy
test-ios16-lab-policy:
	@mkdir -p $(OUT)
	xcrun --sdk macosx clang -Wall -Wextra -Werror -fsanitize=address,undefined \
		-I../VPhoneDaemon/Native/Include -o $(OUT)/IOS16LabPolicyTest Tests/IOS16LabPolicyTest.c
	@$(OUT)/IOS16LabPolicyTest

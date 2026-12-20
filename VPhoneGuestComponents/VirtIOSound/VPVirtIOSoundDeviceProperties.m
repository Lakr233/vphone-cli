#import "VPVirtIOSoundPrivate.h"

@implementation VPVirtIOSoundDevice (Properties)

// MARK: Device-level properties

/// VirtualAudio's route code asks the device itself for
/// `kAudioDevicePropertyMute` (scope 'outp', element 0) while establishing
/// the pspk route — Device_HAL_Common's unmute, then a read-back. The iOS
/// ASDAudioDevice's property dispatch has no 'mute' case at all (the
/// disassembly of the guest's AudioServerDriver contains the FourCharCode in
/// exactly two places, both inside ASDBooleanControl's control-level code,
/// none in ASDAudioDevice's selector trees), and the HAL server answers the
/// set 'what' at HALS_UCPlugIn.cpp:1190 without ever forwarding the selector
/// here — a guest probe saw these overrides dispatch for every selector but
/// 'mute'. The route's throw that follows is quieted host-side, in the
/// VirtualAudio binary patch; this dispatch stays as macOS's ASD carries it,
/// with the mute control this device registered as the backing store, for
/// the build that does forward. The microphone device answers the same way
/// in its own scope.
static BOOL VPIsDeviceMuteAddress(const AudioObjectPropertyAddress *address, ASDStreamDirection scope) {
    return address->mSelector == kVPDevicePropertyMute
        && (address->mScope == scope
            || address->mScope == kAudioObjectPropertyScopeGlobal)
        && (address->mElement == kAudioObjectPropertyElementMain
            || address->mElement == 0);
}

/// `kAudioDevicePropertyNominalSampleRate` is a global-scope, main-element
/// property ('nsrt'/glob/0). A device-level mute address check accepts the
/// device's own scope as well; the rate has no per-scope form, so global only.
static BOOL VPIsDeviceRateAddress(const AudioObjectPropertyAddress *address) {
    return address->mSelector == kVPDevicePropertyNominalSampleRate
        && address->mScope == kAudioObjectPropertyScopeGlobal
        && (address->mElement == kAudioObjectPropertyElementMain
            || address->mElement == 0);
}

- (BOOL)isHomePodModeAddress:(const AudioObjectPropertyAddress *)address {
    return _direction == ASDStreamDirectionOutput
        && strcmp(VPMachine(), "AudioAccessory5,1") == 0
        && address->mSelector == 'mode'
        && address->mScope == kAudioObjectPropertyScopeGlobal
        && address->mElement == kAudioObjectPropertyElementMain;
}

/// The HAL host marshals unknown selectors only when 'cust' advertises
/// them. All three fields match AudioServerPlugInCustomPropertyInfo. The
/// guest ASD emits 'raww' for raw payloads and zero for no qualifier; its
/// addCustomProperty: rejects a zero payload type.
typedef struct {
    UInt32 selector;
    UInt32 propertyDataType;
    UInt32 qualifierDataType;
} VPHomePodCustomPropertyInfo;

- (BOOL)isHomePodCustomPropertiesAddress:(const AudioObjectPropertyAddress *)address {
    return _direction == ASDStreamDirectionOutput
        && strcmp(VPMachine(), "AudioAccessory5,1") == 0
        && address->mSelector == 'cust'
        && address->mScope == kAudioObjectPropertyScopeGlobal
        && address->mElement == kAudioObjectPropertyElementMain;
}

- (BOOL)hasProperty:(AudioObjectPropertyAddress *)address {
    VPLogSelectorQuery("has", address);
    if (VPIsDeviceMuteAddress(address, _direction) || [self isHomePodModeAddress:address]
        || [self isHomePodCustomPropertiesAddress:address]) {
        return YES;
    }
    return [super hasProperty:address];
}

- (BOOL)isPropertySettable:(AudioObjectPropertyAddress *)address {
    VPLogSelectorQuery("settable", address);
    if ([self isHomePodCustomPropertiesAddress:address]) {
        return NO;
    }
    if (VPIsDeviceMuteAddress(address, _direction) || VPIsDeviceRateAddress(address)
        || [self isHomePodModeAddress:address]) {
        return YES;
    }
    return [super isPropertySettable:address];
}

- (UInt32)dataSizeForProperty:(AudioObjectPropertyAddress *)address
           withQualifierSize:(UInt32)qualifierSize
           andQualifierData:(const void *)qualifierData {
    VPLogSelectorQuery("size", address);
    if ([self isHomePodCustomPropertiesAddress:address]) {
        return [super dataSizeForProperty:address withQualifierSize:qualifierSize
                        andQualifierData:qualifierData] + sizeof(VPHomePodCustomPropertyInfo);
    }
    if (VPIsDeviceMuteAddress(address, _direction) || [self isHomePodModeAddress:address]) {
        return sizeof(UInt32);
    }
    return [super dataSizeForProperty:address withQualifierSize:qualifierSize
                     andQualifierData:qualifierData];
}

- (BOOL)getProperty:(AudioObjectPropertyAddress *)address
      withQualifierSize:(UInt32)qualifierSize
          qualifierData:(const void *)qualifierData
               dataSize:(UInt32 *)dataSize
                 andData:(void *)data
              forClient:(UInt32)clientID {
    VPLogSelectorQuery("get", address);
    if ([self isHomePodCustomPropertiesAddress:address]) {
        UInt32 inheritedSize = [super dataSizeForProperty:address withQualifierSize:qualifierSize
                                        andQualifierData:qualifierData];
        UInt32 requiredSize = inheritedSize + sizeof(VPHomePodCustomPropertyInfo);
        if (dataSize == NULL || *dataSize < requiredSize || data == NULL) {
            return NO;
        }
        UInt32 actualSize = inheritedSize;
        if (inheritedSize != 0 && (![super getProperty:address withQualifierSize:qualifierSize
            qualifierData:qualifierData dataSize:&actualSize andData:data forClient:clientID]
            || actualSize != inheritedSize)) {
            return NO;
        }
        const VPHomePodCustomPropertyInfo mode = {'mode', 'raww', 0};
        memcpy((uint8_t *)data + inheritedSize, &mode, sizeof(mode));
        *dataSize = requiredSize;
        return YES;
    }
    if ([self isHomePodModeAddress:address]) {
        if (dataSize == NULL || *dataSize < sizeof(UInt32) || data == NULL) {
            return NO;
        }
        *(UInt32 *)data = atomic_load(&_homePodMode);
        *dataSize = sizeof(UInt32);
        return YES;
    }
    if (VPIsDeviceMuteAddress(address, _direction)) {
        if (dataSize == NULL || *dataSize < sizeof(UInt32) || data == NULL) {
            return NO;
        }
        *(UInt32 *)data = _muteState;
        *dataSize = sizeof(UInt32);
        return YES;
    }
    if (VPIsDeviceRateAddress(address)) {
        if (dataSize == NULL || *dataSize < sizeof(double) || data == NULL) {
            return NO;
        }
        *(double *)data = _clockRate;
        *dataSize = sizeof(double);
        return YES;
    }
    return [super getProperty:address withQualifierSize:qualifierSize
                 qualifierData:qualifierData dataSize:dataSize
                       andData:data forClient:clientID];
}

/// The rate set the route code's "Synchronously setting sample rate" runs
/// into. ASDAudioDevice's own `setProperty:` 'nsrt' case checks
/// `supportsSamplingRate:` (that call reaches the plugin — the rate-probe
/// log shows it answering) and then hands the change to a second internal
/// gate whose tail call returns NO for a plugin device; the C-op layer maps
/// that NO to 'what' at HALS_UCPlugIn.cpp:1190, the set "Gives up", and a
/// 44100 session finds no device at its rate ("No audio device is
/// available"). The commit the gate would perform lives in
/// `setSamplingRate:` — disassembled, that method logs, then dispatches a
/// block that stores the rate and fans it out to every stream — so the
/// device performs the change itself here, through its own override, and
/// answers YES.
- (BOOL)setProperty:(AudioObjectPropertyAddress *)address
      withQualifierSize:(UInt32)qualifierSize
          qualifierData:(const void *)qualifierData
               dataSize:(UInt32)dataSize
                 andData:(const void *)data
              forClient:(UInt32)clientID {
    VPLogSelectorQuery("set", address);
    if ([self isHomePodModeAddress:address]) {
        if (dataSize != sizeof(UInt32) || data == NULL) {
            return NO;
        }
        UInt32 mode = *(const UInt32 *)data;
        if (mode != 'defa' && mode != 'raww' && mode != 'tphn' && mode != 'meas') {
            return NO;
        }
        UInt32 previous = atomic_exchange(&_homePodMode, mode);
        if (previous != mode) {
            [self.plugin changedProperty:address forObject:self];
            VPLogToFile("HomePod speaker mode '%c%c%c%c'",
                (int)(mode >> 24), (int)((mode >> 16) & 0xff),
                (int)((mode >> 8) & 0xff), (int)(mode & 0xff));
        }
        return YES;
    }
    if (VPIsDeviceMuteAddress(address, _direction)) {
        if (dataSize < sizeof(UInt32) || data == NULL) {
            return NO;
        }
        [_muteControl setValue:*(const UInt32 *)data != 0];
        [self muteChangedTo:*(const UInt32 *)data != 0];
        return YES;
    }
    if (VPIsDeviceRateAddress(address)) {
        if (dataSize < sizeof(double) || data == NULL) {
            return NO;
        }
        double rate = *(const double *)data;
        if (rate <= 0 || ![self supportsSamplingRate:rate]) {
            return NO;
        }
        [self setSamplingRate:rate];
        return YES;
    }
    return [super setProperty:address withQualifierSize:qualifierSize
                 qualifierData:qualifierData dataSize:dataSize
                       andData:data forClient:clientID];
}


@end

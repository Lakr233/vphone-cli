// VPVirtIOSoundPlugin.m — CoreAudio HAL plugin for the VM's virtio-snd device.
//
// audiomxd loads this bundle from /System/Library/Audio/Plug-Ins/HAL when the
// kernel has published `AppleVirtIOSound` (Info.plist's loading condition).
// Each `AppleVirtIOSound` service becomes two HAL devices, a speaker with the
// service's output streams and a microphone with its input streams, because
// VirtualAudio builds a port from a device's UID and one UID names one kind
// of port. The host opens its microphone only while the guest records: the
// virtio input stream is started when CoreAudio starts the microphone device
// and released when it stops.
//
// Each device clock (VPVirtIOSoundClock.h) is free running, anchored to
// mach_absolute_time when I/O starts, as the macOS plugin's is. The mixed
// output goes into a ring (see VPVirtIOSoundRing.h) and a timer hands it to
// the kernel a period at a time with the async write selector; the virtio
// device paces playback on the host.
// Input runs the other way without a timer: a few periods of the input ring
// are always with the kernel, and each one that comes back full is replaced.
//
// Optional settings in the `com.apple.coreaudio` preference domain, read
// once when audiomxd loads the plugin:
//   VPhoneVirtIOSoundTransportType   four-character transport ("usb ", "bltn")
//   VPhoneVirtIOSoundDeviceUID       speaker device UID (default "PuffinOutput"
//                                    on iPad, iPhone and HomePod mini guests,
//                                    "VPhoneVirtIOSound:0" elsewhere)
//   VPhoneVirtIOSoundInputDeviceUID  microphone device UID (default "Digital
//                                    Mic" on an iPad or iPhone guest,
//                                    "VPhoneVirtIOSoundInput:0" elsewhere)
//   VPhoneVirtIOSoundNominalRate     44100 to start at the alternate rate
//   VPhoneVirtIOSoundProductID       the ProductID VirtualAudio is given
//                                    (default 8010 on an iPad or iPhone
//                                    guest); 0 leaves VirtualAudio's own
//   VPhoneVirtIOSoundLeadPeriods     periods of silence queued ahead of the
//                                    mix at each start, 0 to 8
//
// and one that vphoned keeps, read at load, again when vphoned posts
// `com.vphone.audio.host-latency`, and at each speaker start:
//   VPhoneVirtIOSoundHostLatency     seconds the Mac's output device adds after
//                                    its mixer (vphone-hv sends it with
//                                    `audio.host_latency`), added to the
//                                    speaker's output latency; 0 to 1


#import "VPVirtIOSoundPrivate.h"

@implementation VPVirtIOSoundConnection

- (instancetype)initWithService:(io_service_t)service {
    self = [super init];
    if (!self) {
        return nil;
    }
    kern_return_t result = IOServiceOpen(service, mach_task_self(), 0, &_port);
    if (result != KERN_SUCCESS) {
        os_log_error(VPLog(), "cannot open AppleVirtIOSound: 0x%x", result);
        return nil;
    }
    CFTypeRef value = IORegistryEntryCreateCFProperty(
        service, CFSTR(kVPVirtIOSoundStreamCountKey), kCFAllocatorDefault, 0);
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberSInt32Type, &_streamCount);
    }
    if (value) {
        CFRelease(value);
    }
    // What the device offers, for the record: the format choice below and
    // the split into two devices both follow from these.
    for (uint32_t streamID = 0; streamID < _streamCount; streamID++) {
        VPVirtIOSoundPCMInfo info;
        if ([self getInfo:&info forStream:streamID]) {
            VPLogToFile("stream %u: direction %u, formats 0x%llx, rates 0x%llx, channels %u-%u",
                streamID, info.direction, info.formats, info.rates,
                info.channelsMinimum, info.channelsMaximum);
        }
    }
    return self;
}

- (void)dealloc {
    if (_port) {
        IOServiceClose(_port);
    }
}

- (BOOL)getInfo:(VPVirtIOSoundPCMInfo *)info forStream:(uint32_t)streamID {
    memset(info, 0, sizeof(*info));
    uint64_t scalar = streamID;
    size_t size = sizeof(*info);
    kern_return_t result = IOConnectCallMethod(_port, kVPVirtIOSoundSelectorPCMInfo,
        &scalar, 1, NULL, 0, NULL, NULL, info, &size);
    if (result != KERN_SUCCESS || size != sizeof(*info)) {
        os_log_error(VPLog(), "stream %u: PCM_INFO failed: 0x%x", streamID, result);
        return NO;
    }
    return YES;
}

@end


@implementation VPVirtIOSoundPlugin

// The plugin object (not a device) answers its own selectors — the box-level
// queries the HAL server makes while enumerating plugins. Logged the same way
// so the inventory covers every object this bundle publishes.

- (BOOL)hasProperty:(AudioObjectPropertyAddress *)address {
    VPLogSelectorQuery("plugin-has", address);
    return [super hasProperty:address];
}

- (BOOL)isPropertySettable:(AudioObjectPropertyAddress *)address {
    VPLogSelectorQuery("plugin-settable", address);
    return [super isPropertySettable:address];
}

- (UInt32)dataSizeForProperty:(AudioObjectPropertyAddress *)address
           withQualifierSize:(UInt32)qualifierSize
           andQualifierData:(const void *)qualifierData {
    VPLogSelectorQuery("plugin-size", address);
    return [super dataSizeForProperty:address withQualifierSize:qualifierSize
                       andQualifierData:qualifierData];
}

- (BOOL)getProperty:(AudioObjectPropertyAddress *)address
      withQualifierSize:(UInt32)qualifierSize
          qualifierData:(const void *)qualifierData
               dataSize:(UInt32 *)dataSize
                 andData:(void *)data
              forClient:(UInt32)clientID {
    VPLogSelectorQuery("plugin-get", address);
    return [super getProperty:address withQualifierSize:qualifierSize
                 qualifierData:qualifierData dataSize:dataSize
                       andData:data forClient:clientID];
}

- (BOOL)setProperty:(AudioObjectPropertyAddress *)address
      withQualifierSize:(UInt32)qualifierSize
          qualifierData:(const void *)qualifierData
               dataSize:(UInt32)dataSize
                 andData:(const void *)data
              forClient:(UInt32)clientID {
    VPLogSelectorQuery("plugin-set", address);
    return [super setProperty:address withQualifierSize:qualifierSize
                 qualifierData:qualifierData dataSize:dataSize
                       andData:data forClient:clientID];
}

- (void)halInitializeWithPluginHost:(AudioServerPlugInHostRef)host {
    [super halInitializeWithPluginHost:host];
    // First, so this launch's ProductIDOverride, device and stream lines
    // follow it in the file rather than precede it.
    VPLogToFile("=== plugin load ===");
    VPEnsureVirtualAudioProduct();
    io_iterator_t services = IO_OBJECT_NULL;
    kern_return_t result = IOServiceGetMatchingServices(
        kIOMainPortDefault, IOServiceMatching("AppleVirtIOSound"), &services);
    if (result != KERN_SUCCESS) {
        os_log_error(VPLog(), "no AppleVirtIOSound service: 0x%x", result);
        return;
    }
    static const ASDStreamDirection directions[] = {ASDStreamDirectionOutput, ASDStreamDirectionInput};
    unsigned index = 0;
    unsigned published = 0;
    NSMutableArray<VPVirtIOSoundDevice *> *speakers = [NSMutableArray array];
    io_service_t service;
    while ((service = IOIteratorNext(services))) {
        VPVirtIOSoundConnection *connection = [[VPVirtIOSoundConnection alloc] initWithService:service];
        IOObjectRelease(service);
        if (!connection) {
            continue;
        }
        for (unsigned i = 0; i < sizeof(directions) / sizeof(directions[0]); i++) {
            VPVirtIOSoundDevice *device = [[VPVirtIOSoundDevice alloc] initWithConnection:connection
                                                                                direction:directions[i]
                                                                                    index:index
                                                                                   plugin:self];
            if (device) {
                [device addControls];
                [self addAudioDevice:device];
                published++;
                if (device.isSpeaker) {
                    [speakers addObject:device];
                }
            }
        }
        index++;
    }
    IOObjectRelease(services);
    os_log(VPLog(), "published %u virtio sound device(s)", published);
    VPLogToFile("published %u virtio sound device(s)", published);
    if (speakers.count > 0) {
        [self observeHostLatencyFor:speakers];
    }
}

/// vphoned stores what the Mac's output device adds after its mixer and
/// posts `kHostLatencyNotification`; each speaker takes the stored value
/// again. Each speaker read it at load, and reads it again at each start, so
/// a launch that misses a post still catches up. The registration's status
/// is logged: a sandbox that refused it would show here.
- (void)observeHostLatencyFor:(NSArray<VPVirtIOSoundDevice *> *)speakers {
    static int token;
    dispatch_queue_t queue = dispatch_queue_create("com.vphone.audio.virtiosound.host-latency", DISPATCH_QUEUE_SERIAL);
    uint32_t status = notify_register_dispatch(kHostLatencyNotification, &token, queue, ^(int received) {
        (void)received;
        double seconds = VPStoredHostLatency();
        VPLogToFile("host latency notification: %.1f ms stored", seconds * 1000);
        for (VPVirtIOSoundDevice *speaker in speakers) {
            [speaker hostLatencyChangedTo:seconds];
        }
    });
    VPLogToFile("host latency: listening for %s: %s (status %u)", kHostLatencyNotification,
        status == NOTIFY_STATUS_OK ? "registered" : "refused", status);
}

@end

// MARK: - Factory

__attribute__((visibility("default")))
void *VPVirtIOSoundFactory(CFAllocatorRef allocator, CFUUIDRef requestedType);

void *VPVirtIOSoundFactory(CFAllocatorRef allocator, CFUUIDRef requestedType) {
    (void)allocator;
    if (!CFEqual(requestedType, kAudioServerPlugInTypeUUID)) {
        return NULL;
    }
    static VPVirtIOSoundPlugin *plugin;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        plugin = [[VPVirtIOSoundPlugin alloc] init];
    });
    return plugin.driverRef;
}

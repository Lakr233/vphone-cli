#import "VPVirtIOSoundPrivate.h"

os_log_t VPLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("com.vphone.audio", "virtiosound");
    });
    return log;
}

// MARK: - Selector inventory

/// The guest's property vocabulary for this plugin, one line per distinct
/// (operation, selector, scope, element). A syslog capture during a session
/// activation then shows every selector VirtualAudio and the HAL server ask
/// the plugin's objects, which selectors they never ask, and in what order —
/// the inventory a missing-property hunt needs. Repeats are suppressed: the
/// first ask of a tuple logs, later ones only counted by the guest's own
/// noise.
///
/// Everything also lands in `/var/mobile/vpquery.log`: the 2.3.x guest
/// vphoned's syslog tail stopped delivering `com.vphone.audio` lines (the
/// 2.2.5-era tail carried them), and the inventory died with the channel.
/// The file is the reliable transport; each line carries a UTC wall-clock
/// stamp so its entries align with the first-party syslog captures that
/// still work, and a size cap keeps a runaway query loop from filling the
/// disk. audiomxd can write there (the session-4 reflection probe proved
/// the path with `/var/mobile/vpprobe.log`).
void VPLogToFile(const char *format, ...) __attribute__((format(printf, 1, 2)));

BOOL VPVirtIOSoundDebugLogEnabled(void) {
    static BOOL enabled = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (access("/var/mobile/vpquery.enable", F_OK) == 0) {
            enabled = YES;
            return;
        }
        Boolean valid = false;
        Boolean pref = CFPreferencesGetAppBooleanValue(CFSTR("VPhoneVirtIOSoundDebugLog"), kSettingsDomain, &valid);
        enabled = valid && pref;
    });
    return enabled;
}

void VPLogToFile(const char *format, ...) {
    if (!VPVirtIOSoundDebugLogEnabled()) {
        return;
    }
    static const char *kPath = "/var/mobile/vpquery.log";
    static const off_t kCap = 4 * 1024 * 1024;
    struct stat st;
    if (stat(kPath, &st) == 0 && st.st_size > kCap) {
        return;
    }
    FILE *file = fopen(kPath, "a");
    if (!file) {
        return;
    }
    struct timeval now;
    gettimeofday(&now, NULL);
    struct tm utc;
    gmtime_r(&now.tv_sec, &utc);
    va_list args;
    va_start(args, format);
    fprintf(file, "%02d:%02d:%02d.%03d ", utc.tm_hour, utc.tm_min, utc.tm_sec, now.tv_usec / 1000);
    vfprintf(file, format, args);
    fputc('\n', file);
    va_end(args);
    fclose(file);
}

/// Whether an image whose path contains `fragment` is mapped into audiomxd.
BOOL VPImageLoaded(const char *fragment) {
    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, fragment)) {
            return YES;
        }
    }
    return NO;
}

NSString *VPFourCC(UInt32 code) {
    char text[5] = {
        (char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0,
    };
    return [NSString stringWithFormat:@"%s", text];
}

void VPLogSelectorQuery(const char *operation, const AudioObjectPropertyAddress *address) {
    if (!VPVirtIOSoundDebugLogEnabled()) {
        return;
    }
    static NSMutableSet *seen;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        seen = [NSMutableSet set];
    });
    NSString *key = [NSString stringWithFormat:@"%s:%u:%u:%u",
        operation, address->mSelector, address->mScope, address->mElement];
    @synchronized(seen) {
        if ([seen containsObject:key]) {
            return;
        }
        [seen addObject:key];
    }
    os_log(VPLog(), "query %{public}s: '%{public}@' / '%{public}@' / %u",
        operation, VPFourCC(address->mSelector), VPFourCC(address->mScope), address->mElement);
    VPLogToFile("query %s: '%s' / '%s' / %u",
        operation, VPFourCC(address->mSelector).UTF8String,
        VPFourCC(address->mScope).UTF8String, address->mElement);
}

// MARK: - Settings

UInt32 VPTransportType(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("VPhoneVirtIOSoundTransportType"), kSettingsDomain);
    UInt32 transport = kAudioDeviceTransportTypeUSB;
    if (value && CFGetTypeID(value) == CFStringGetTypeID()) {
        char code[8] = {0};
        if (CFStringGetCString(value, code, sizeof(code), kCFStringEncodingASCII) && strlen(code) == 4) {
            transport = (UInt32)code[0] << 24 | (UInt32)code[1] << 16 | (UInt32)code[2] << 8 | (UInt32)code[3];
        }
    }
    if (value) {
        CFRelease(value);
    }
    return transport;
}

/// The guest's `hw.machine` ("iPad16,1"), read once; empty if unreadable.
const char *VPMachine(void) {
    static char machine[64];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        size_t size = sizeof(machine) - 1;
        if (sysctlbyname("hw.machine", machine, &size, NULL, 0) != 0) {
            machine[0] = 0;
        }
    });
    return machine;
}

/// A VirtualAudio routing override, or 0 to retain native product selection.
/// HomePod mini uses native B520 route 4 through this audio-only preference.
/// Keep the original VM product token: its donor replacement also changes
/// unrelated services, including HomePodDisplayService's physical gamma path.
///
/// Watch7,18 uses native acoustic product 4017 to select its HALSPP graph.
/// The VM-derived 198 asks for a graph the watch does not ship.
/// See Research/Guest/watch_audio.md.
///
/// VirtualAudio derives its ProductID from a MobileGestalt class answer, and
/// vphone600 lands on a simulator class — 196 presenting an iPad, 195 an
/// iPhone — whose routing constructor skips the sub-port configurations the
/// real routes need: it throws (`RoutingSettings_J98.cpp:805`,
/// `RoutingSettings_N71.cpp:1167`), never initializes, and every session
/// gets "VirtualAudio PlugIn is not initialized yet" — no sound anywhere.
/// 8010 is the one accepted ID found whose category map also covers ringtone
/// previews, on both: an iPhone guest initializes with 8018, its own audio
/// node's acoustic ID, and plays Safari, but a tone's route change dies there
/// as it does with 198 on an iPad. Both defaults below key on this one
/// answer, so a guest gets either the whole route or none of it.
///
/// `VPhoneVirtIOSoundProductID` in the plugin's settings replaces the answer,
/// for trying another ID; 0 there leaves VirtualAudio to itself. vphoned
/// reads the same key (`GuestVirtualAudioProduct`).
int VPGuestProductID(void) {
    static int product;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *machine = VPMachine();
        product = strncmp(machine, "iPad", 4) == 0 || strncmp(machine, "iPhone", 6) == 0 ? 8010 : 0;
        if (strcmp(machine, "AudioAccessory5,1") == 0) product = 4;
        if (strcmp(machine, "Watch7,18") == 0) product = 4017;
        id chosen = CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("VPhoneVirtIOSoundProductID"), kSettingsDomain));
        if ([chosen isKindOfClass:NSNumber.class] && [chosen intValue] >= 0) {
            product = [chosen intValue];
        }
    });
    return product;
}

NSString *VPDeviceUID(ASDStreamDirection direction, unsigned index) {
    BOOL input = direction == ASDStreamDirectionInput;
    NSString *uid = CFBridgingRelease(CFPreferencesCopyAppValue(
        input ? CFSTR("VPhoneVirtIOSoundInputDeviceUID") : CFSTR("VPhoneVirtIOSoundDeviceUID"),
        kSettingsDomain));
    if ([uid isKindOfClass:NSString.class] && uid.length > 0) {
        return index == 0 ? uid : [NSString stringWithFormat:@"%@:%u", uid, index];
    }
    // VirtualAudio builds a physical device, and a port, only for the UIDs
    // its device factory knows. "PuffinOutput" is the built-in output of
    // Apple-silicon host audio, and the one such UID that publishes a routable
    // speaker ('pspk'). Its twin "PuffinInput" publishes the built-in
    // microphone ('pmbi') too, but bare: record routes ask the port for the
    // product's microphone sub-ports ('btm1', 'vcrg') and throw when it has
    // none. "Digital Mic" is the codec microphone VirtualAudio builds those
    // sub-ports for. Under any name of our own a device is claimed by nothing.
    // Only where the route is set up: a speaker route on a VirtualAudio that
    // was not deadlocked audiomxd and crash-looped it across launches.
    // Native HomePod and watch routes claim PuffinOutput; their microphone
    // arrays are not supplied by the virtual device, so their input keeps a
    // name of our own. A product of 0 claims nothing on any machine: it leaves
    // VirtualAudio to itself, and the route this device would need is then the
    // one VirtualAudio never set up.
    const char *machine = VPMachine();
    BOOL outputOnly = strcmp(machine, "AudioAccessory5,1") == 0 || strcmp(machine, "Watch7,18") == 0;
    if (index == 0 && VPGuestProductID() != 0) {
        if (!input) return @"PuffinOutput";
        if (!outputOnly) return @"Digital Mic";
    }
    return [NSString stringWithFormat:@"VPhoneVirtIOSound%s:%u", input ? "Input" : "", index];
}

/// Gives VirtualAudio `VPGuestProductID()` through its own defaults key,
/// `ProductIDOverride` in `com.apple.audio.virtualaudio`, which it reads
/// before deriving one. The key is set here, in the process, on every launch
/// that does not find that value in it: audiomxd's sandbox keeps the write
/// from reaching disk. Whatever is stored gives way, so a guest that still
/// has 198 from the earlier recipe plays tones without anyone deleting it;
/// another ID is chosen with `VPhoneVirtIOSoundProductID`.
///
/// Set in the process, the value reaches VirtualAudio only when this plugin
/// initializes before VirtualAudio reads its defaults. That has been the
/// order on every launch looked at, and nothing guarantees it, so vphoned
/// stores the same value where every later launch of audiomxd finds it
/// whatever the order (`GuestVirtualAudioProduct`). The one line logged says
/// what was done and whether VirtualAudio was already mapped into audiomxd:
/// one that was not cannot have read its defaults yet; one that was may have.
void VPEnsureVirtualAudioProduct(void) {
    BOOL virtualAudioLoaded = VPImageLoaded("/VirtualAudio.plugin/");
    NSString *outcome;
    int product = VPGuestProductID();
    if (product == 0) {
        outcome = @"no ProductID for this guest, left as is";
    } else {
        CFStringRef domain = CFSTR("com.apple.audio.virtualaudio");
        CFStringRef key = CFSTR("ProductIDOverride");
        id existing = CFBridgingRelease(CFPreferencesCopyAppValue(key, domain));
        if ([existing isKindOfClass:NSNumber.class] && [existing intValue] == product) {
            outcome = [NSString stringWithFormat:@"stored %d, nothing to do", product];
        } else {
            CFNumberRef value = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &product);
            CFPreferencesSetAppValue(key, value, domain);
            CFRelease(value);
            id now = CFBridgingRelease(CFPreferencesCopyAppValue(key, domain));
            outcome = [NSString stringWithFormat:@"%@, %@ %d for this launch",
                existing ? [NSString stringWithFormat:@"stored %@", existing] : @"unset",
                [now isKindOfClass:NSNumber.class] && [now intValue] == product ? @"set to" : @"could not be set to",
                product];
        }
    }
    const char *loaded = virtualAudioLoaded ? "already loaded" : "not loaded yet";
    os_log(VPLog(), "ProductIDOverride on '%{public}s': %{public}@; VirtualAudio %{public}s",
        VPMachine(), outcome, loaded);
    VPLogToFile("ProductIDOverride on '%s': %s; VirtualAudio %s", VPMachine(), outcome.UTF8String, loaded);
}

/// How many periods of silence go to the device before the mix at each start.
static const int kDefaultLeadPeriods = 2;
static const int kMaximumLeadPeriods = 8;

uint32_t VPLeadPeriods(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("VPhoneVirtIOSoundLeadPeriods"), kSettingsDomain);
    int periods = kDefaultLeadPeriods;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberIntType, &periods);
    }
    if (value) {
        CFRelease(value);
    }
    return (uint32_t)MAX(0, MIN(periods, kMaximumLeadPeriods));
}

/// What the Mac's output device adds after its mixer, in seconds, as vphoned
/// last stored it; 0 when it never did. Synchronized first: vphoned writes
/// the domain from another process, and this one's cache would otherwise
/// keep the value it read at load.
double VPStoredHostLatency(void) {
    CFPreferencesAppSynchronize(kSettingsDomain);
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("VPhoneVirtIOSoundHostLatency"), kSettingsDomain);
    double seconds = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        CFNumberGetValue(value, kCFNumberDoubleType, &seconds);
    }
    if (value) {
        CFRelease(value);
    }
    return isfinite(seconds) && seconds > 0 ? MIN(seconds, kVPVirtIOSoundMaximumHostLatency) : 0;
}

/// The nominal rate the device boots with, for testing how VirtualAudio picks
/// aggregate members: a ringtone-preview vdef runs at 44100 and may require a
/// candidate's *current* nominal rate to match, not just advertised support.
/// 0 (or any unsupported value) leaves the wire rate as the nominal rate.
double VPNominalRateOverride(void) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(CFSTR("VPhoneVirtIOSoundNominalRate"), kSettingsDomain);
    double rate = 0;
    if (value && CFGetTypeID(value) == CFNumberGetTypeID()) {
        double number = 0;
        if (CFNumberGetValue(value, kCFNumberDoubleType, &number) && number > 0) {
            rate = number;
        }
    }
    if (value) {
        CFRelease(value);
    }
    return rate;
}


static void VPMixRingWrite(VPMixState *mix, const void *bytes, uint32_t length) {
    if (VPVirtIOSoundRingWrite(mix->ring, bytes, length)) {
        atomic_fetch_add_explicit(&mix->bytesOut, length, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&mix->dropped, length, memory_order_relaxed);
    }
}

/// Tops what is queued ahead of the host up to `lead` bytes, right before
/// the first frames of a run. From here on the mix arrives in real time, so
/// whatever is queued now is the cushion every later period is handed over
/// with — however long the HAL took to start its I/O after `startStream`.
/// What a draining run still has queued counts, except the oldest period in
/// flight: the host may have all but played it, and counting it whole left
/// restarts a period short.
static void VPMixQueueLead(VPMixState *mix, uint32_t lead) {
    uint64_t queued = VPVirtIOSoundRingQueued(mix->ring);
    uint64_t ahead = queued > mix->ring->period ? queued - mix->ring->period : 0;
    if (ahead >= lead) {
        return;
    }
    uint32_t silence = (uint32_t)(lead - ahead);
    if (VPVirtIOSoundRingWriteSilence(mix->ring, silence)) {
        atomic_fetch_add_explicit(&mix->leadOut, silence, memory_order_relaxed);
    } else {
        atomic_fetch_add_explicit(&mix->dropped, silence, memory_order_relaxed);
    }
}

uint32_t VPGainBits(float gain) {
    uint32_t bits;
    memcpy(&bits, &gain, sizeof(bits));
    return bits;
}

/// Scales one block in place to the gain the controls ask for, moving there
/// across the block so a change does not click. The buffer is the HAL's mix,
/// handed over for this device to consume.
static void VPMixApplyGain(VPMixState *mix, float *samples, uint32_t frames) {
    uint32_t bits = atomic_load_explicit(&mix->gainBits, memory_order_relaxed);
    float target;
    memcpy(&target, &bits, sizeof(target));
    float gain = mix->appliedGain;
    if ((gain == 1.0f && target == 1.0f) || frames == 0) {
        return;
    }
    uint32_t channels = mix->bytesPerFrame / sizeof(float);
    float step = (target - gain) / frames;
    for (uint32_t frame = 0; frame < frames; frame++) {
        gain += step;
        for (uint32_t channel = 0; channel < channels; channel++) {
            samples[frame * channels + channel] *= gain;
        }
    }
    mix->appliedGain = target;
}

int VPMixWrite(VPMixState *mix, void *buffer, UInt32 frameCount) {
    uint32_t lead = atomic_exchange_explicit(&mix->leadRequest, 0, memory_order_acquire);
    if (lead > 0) {
        VPMixQueueLead(mix, lead);
    }
    if (mix->isFloat) {
        VPMixApplyGain(mix, buffer, frameCount);
    }
    atomic_fetch_add_explicit(&mix->framesIn, frameCount, memory_order_relaxed);
    uint32_t halRate = atomic_load(mix->halRate);
    if (halRate == mix->wireRate) {
        VPMixRingWrite(mix, buffer, frameCount * mix->bytesPerFrame);
        return kAudioHardwareNoError;
    }
    if (mix->resampler->inputRate != halRate || mix->resampler->outputRate != mix->wireRate) {
        VPVirtIOSoundConverterResetPush(mix->resampler, halRate, mix->wireRate, mix->channels);
    }
    uint32_t done = 0;
    while (done < frameCount) {
        uint32_t chunk = frameCount - done;
        if (chunk > kResampleChunkFrames) {
            chunk = kResampleChunkFrames;
        }
        uint32_t converted = VPVirtIOSoundConverterProcessPush(mix->resampler,
            (const float *)((uint8_t *)buffer + done * mix->bytesPerFrame), chunk,
            mix->scratch, kResampleScratchFrames);
        VPMixRingWrite(mix, mix->scratch, converted * mix->bytesPerFrame);
        done += chunk;
    }
    return kAudioHardwareNoError;
}


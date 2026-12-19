#import "VPhoneRawMotionSample.h"

// MARK: - Accelerometer sample

@interface VPhoneAccelerometerSample ()
@property (nonatomic) CMAcceleration value;
@property (nonatomic) NSTimeInterval sampleTime;
@end

@implementation VPhoneAccelerometerSample
- (instancetype)initWithMotion:(CMDeviceMotion *)motion {
    if ((self = [super init])) {
        CMAcceleration g = motion.gravity, a = motion.userAcceleration;
        _value = (CMAcceleration){g.x + a.x, g.y + a.y, g.z + a.z};
        _sampleTime = motion.timestamp;
    }
    return self;
}
- (instancetype)initWithState:(VPhoneAttitudeState)state timestamp:(NSTimeInterval)timestamp {
    if ((self = [super init])) {
        _value = VPhoneAttitudeGravity(state);
        _sampleTime = timestamp;
    }
    return self;
}
- (CMAcceleration)acceleration { return self.value; }
- (NSTimeInterval)timestamp { return self.sampleTime; }
- (NSString *)description {
    return [NSString stringWithFormat:@"x %f y %f z %f @ %f",
            self.value.x, self.value.y, self.value.z, self.sampleTime];
}
- (id)copyWithZone:(NSZone *)zone {
    VPhoneAccelerometerSample *copy = [[VPhoneAccelerometerSample allocWithZone:zone]
        initWithState:(VPhoneAttitudeState){0} timestamp:self.sampleTime];
    copy.value = self.value;
    return copy;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:self.value.x forKey:@"x"];
    [coder encodeDouble:self.value.y forKey:@"y"];
    [coder encodeDouble:self.value.z forKey:@"z"];
    [coder encodeDouble:self.sampleTime forKey:@"timestamp"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    double x = [coder decodeDoubleForKey:@"x"];
    double y = [coder decodeDoubleForKey:@"y"];
    double z = [coder decodeDoubleForKey:@"z"];
    NSTimeInterval ts = [coder decodeDoubleForKey:@"timestamp"];
    if (!isfinite(x) || !isfinite(y) || !isfinite(z) || !isfinite(ts)) return nil;
    if ((self = [self initWithState:(VPhoneAttitudeState){0} timestamp:ts])) {
        self.value = (CMAcceleration){x, y, z};
    }
    return self;
}
@end

// MARK: - Gyroscope sample

@interface VPhoneGyroscopeSample ()
@property (nonatomic) CMRotationRate value;
@property (nonatomic) NSTimeInterval sampleTime;
@end

@implementation VPhoneGyroscopeSample
- (instancetype)initWithState:(VPhoneGyroscopeState)state timestamp:(NSTimeInterval)timestamp {
    if ((self = [super init])) {
        _value = (CMRotationRate){state.x + 0.0, state.y + 0.0, state.z + 0.0};
        _sampleTime = timestamp;
    }
    return self;
}
- (CMRotationRate)rotationRate { return self.value; }
- (NSTimeInterval)timestamp { return self.sampleTime; }
- (NSString *)description {
    return [NSString stringWithFormat:@"x %f y %f z %f @ %f",
            self.value.x, self.value.y, self.value.z, self.sampleTime];
}
- (id)copyWithZone:(NSZone *)zone {
    VPhoneGyroscopeSample *copy = [[VPhoneGyroscopeSample allocWithZone:zone]
        initWithState:(VPhoneGyroscopeState){0} timestamp:self.sampleTime];
    copy.value = self.value;
    return copy;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:self.value.x forKey:@"x"];
    [coder encodeDouble:self.value.y forKey:@"y"];
    [coder encodeDouble:self.value.z forKey:@"z"];
    [coder encodeDouble:self.sampleTime forKey:@"timestamp"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    double x = [coder decodeDoubleForKey:@"x"];
    double y = [coder decodeDoubleForKey:@"y"];
    double z = [coder decodeDoubleForKey:@"z"];
    NSTimeInterval ts = [coder decodeDoubleForKey:@"timestamp"];
    if (!isfinite(x) || !isfinite(y) || !isfinite(z) || !isfinite(ts)) return nil;
    if ((self = [self initWithState:(VPhoneGyroscopeState){0} timestamp:ts])) {
        self.value = (CMRotationRate){x, y, z};
    }
    return self;
}
@end

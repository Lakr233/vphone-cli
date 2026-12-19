#import "VPhoneAttitudeSample.h"

// MARK: - Attitude snapshots

@interface VPhoneAttitude ()
@property (nonatomic) CMQuaternion value;
@end

@implementation VPhoneAttitude
- (instancetype)initWithState:(VPhoneAttitudeState)state {
    if ((self = [super init])) {
        simd_double4 q = VPhonePoseQuaternion(state).vector;
        _value = (CMQuaternion){q.x, q.y, q.z, q.w};
    }
    return self;
}
- (CMQuaternion)quaternion { return self.value; }
// Like Core Motion, it maps reference-frame vectors into the device frame:
// the rows are the device axes in the reference frame, the transpose of R.
- (CMRotationMatrix)rotationMatrix {
    CMQuaternion q = self.value;
    return (CMRotationMatrix){1-2*(q.y*q.y+q.z*q.z), 2*(q.x*q.y+q.z*q.w), 2*(q.x*q.z-q.y*q.w),
                              2*(q.x*q.y-q.z*q.w), 1-2*(q.x*q.x+q.z*q.z), 2*(q.y*q.z+q.x*q.w),
                              2*(q.x*q.z+q.y*q.w), 2*(q.y*q.z-q.x*q.w), 1-2*(q.x*q.x+q.y*q.y)};
}
- (double)roll { CMRotationMatrix m = self.rotationMatrix; return atan2(-m.m13, m.m33); }
- (double)pitch { return asin(fmax(-1, fmin(1, self.rotationMatrix.m23))); }
- (double)yaw { CMRotationMatrix m = self.rotationMatrix; return atan2(-m.m21, m.m22); }
- (void)multiplyByInverseOfAttitude:(CMAttitude *)attitude {
    CMQuaternion a = self.value, b = attitude.quaternion;
    double norm = b.x*b.x + b.y*b.y + b.z*b.z + b.w*b.w;
    if (!isfinite(norm) || norm <= 0) return;
    b = (CMQuaternion){-b.x/norm, -b.y/norm, -b.z/norm, b.w/norm};
    CMQuaternion q = {a.w*b.x+a.x*b.w+a.y*b.z-a.z*b.y,
                      a.w*b.y-a.x*b.z+a.y*b.w+a.z*b.x,
                      a.w*b.z+a.x*b.y-a.y*b.x+a.z*b.w,
                      a.w*b.w-a.x*b.x-a.y*b.y-a.z*b.z};
    double length = sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
    if (isfinite(length) && length > 0)
        self.value = (CMQuaternion){q.x/length, q.y/length, q.z/length, q.w/length};
}
- (id)copyWithZone:(NSZone *)zone {
    VPhoneAttitude *copy = [[VPhoneAttitude allocWithZone:zone] initWithState:(VPhoneAttitudeState){0}];
    copy.value = self.value;
    return copy;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:self.value.x forKey:@"x"]; [coder encodeDouble:self.value.y forKey:@"y"];
    [coder encodeDouble:self.value.z forKey:@"z"]; [coder encodeDouble:self.value.w forKey:@"w"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [self initWithState:(VPhoneAttitudeState){0}])) {
        CMQuaternion q = {[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"],
                          [coder decodeDoubleForKey:@"z"], [coder decodeDoubleForKey:@"w"]};
        double norm = sqrt(q.x*q.x + q.y*q.y + q.z*q.z + q.w*q.w);
        if (!isfinite(norm) || norm <= 0) return nil;
        self.value = (CMQuaternion){q.x/norm, q.y/norm, q.z/norm, q.w/norm};
    }
    return self;
}
@end

@implementation VPhoneMagnetometerSample {
    CMMagneticField _field;
    NSTimeInterval _sampleTime;
}
- (instancetype)initWithField:(CMMagneticField)field timestamp:(NSTimeInterval)timestamp {
    if ((self = [super init])) {
        _field = field;
        _sampleTime = timestamp;
    }
    return self;
}
- (CMMagneticField)magneticField { return _field; }
- (NSTimeInterval)timestamp { return _sampleTime; }
- (NSString *)description {
    return [NSString stringWithFormat:@"x %f y %f z %f @ %f", _field.x, _field.y, _field.z, _sampleTime];
}
- (id)copyWithZone:(NSZone *)zone { return self; }
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeDouble:_field.x forKey:@"x"];
    [coder encodeDouble:_field.y forKey:@"y"];
    [coder encodeDouble:_field.z forKey:@"z"];
    [coder encodeDouble:_sampleTime forKey:@"timestamp"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    CMMagneticField field = {[coder decodeDoubleForKey:@"x"], [coder decodeDoubleForKey:@"y"],
                             [coder decodeDoubleForKey:@"z"]};
    NSTimeInterval timestamp = [coder decodeDoubleForKey:@"timestamp"];
    if (!isfinite(field.x) || !isfinite(field.y) || !isfinite(field.z) || !isfinite(timestamp)) return nil;
    return [self initWithField:field timestamp:timestamp];
}
@end

// MARK: - Stationary device motion

@interface VPhoneAttitudeSample ()
@property (nonatomic, strong) VPhoneAttitude *pose;
@property (nonatomic) CMAcceleration linear;
@property (nonatomic) CMRotationRate rates;
@property (nonatomic) CMMagneticField referenceField;
@property (nonatomic) BOOL hasField;
@property (nonatomic) NSTimeInterval sampleTime;
@end

@implementation VPhoneAttitudeSample
- (instancetype)initWithState:(VPhoneAttitudeState)state timestamp:(NSTimeInterval)timestamp {
    return [self initWithPose:state rates:(CMRotationRate){0} acceleration:(CMAcceleration){0}
                        field:NULL timestamp:timestamp];
}
- (instancetype)initWithPose:(VPhoneAttitudeState)pose rates:(CMRotationRate)rates
                acceleration:(CMAcceleration)acceleration field:(const CMMagneticField *)field
                   timestamp:(NSTimeInterval)timestamp {
    if ((self = [super init])) {
        _pose = [[VPhoneAttitude alloc] initWithState:pose];
        _rates = rates;
        _linear = acceleration;
        _hasField = field != NULL;
        if (field) _referenceField = *field;
        _sampleTime = timestamp;
    }
    return self;
}
- (CMAttitude *)attitude { return self.pose; }
- (NSTimeInterval)timestamp { return self.sampleTime; }
- (NSString *)description {
    return [NSString stringWithFormat:@"roll %f pitch %f yaw %f @ %f",
            self.pose.roll, self.pose.pitch, self.pose.yaw, self.sampleTime];
}
- (CMAcceleration)gravity {
    CMRotationMatrix m = self.pose.rotationMatrix;
    return (CMAcceleration){-m.m13, -m.m23, -m.m33};
}
- (CMAcceleration)userAcceleration { return self.linear; }
- (CMRotationRate)rotationRate { return self.rates; }
- (CMCalibratedMagneticField)magneticField {
    if (!self.hasField) return (CMCalibratedMagneticField){{0}, CMMagneticFieldCalibrationAccuracyUncalibrated};
    CMRotationMatrix m = self.pose.rotationMatrix;
    CMMagneticField b = self.referenceField;
    CMMagneticField field = {b.x*m.m11 + b.y*m.m12 + b.z*m.m13,
                             b.x*m.m21 + b.y*m.m22 + b.z*m.m23,
                             b.x*m.m31 + b.y*m.m32 + b.z*m.m33};
    return (CMCalibratedMagneticField){field, CMMagneticFieldCalibrationAccuracyHigh};
}
- (double)heading { return -1; }
- (double)headingAccuracy { return -1; }
- (CMDeviceMotionSensorLocation)sensorLocation { return CMDeviceMotionSensorLocationDefault; }
- (id)copyWithZone:(NSZone *)zone {
    VPhoneAttitudeSample *copy = [[VPhoneAttitudeSample allocWithZone:zone]
        initWithState:(VPhoneAttitudeState){0} timestamp:self.sampleTime];
    copy.pose = [self.pose copy];
    copy.rates = self.rates;
    copy.linear = self.linear;
    copy.referenceField = self.referenceField;
    copy.hasField = self.hasField;
    return copy;
}
+ (BOOL)supportsSecureCoding { return YES; }
- (void)encodeWithCoder:(NSCoder *)coder {
    [coder encodeObject:self.pose forKey:@"pose"];
    if (self.hasField) {
        [coder encodeDouble:self.referenceField.x forKey:@"referenceField.x"];
        [coder encodeDouble:self.referenceField.y forKey:@"referenceField.y"];
        [coder encodeDouble:self.referenceField.z forKey:@"referenceField.z"];
    }
    [coder encodeDouble:self.linear.x forKey:@"linear.x"];
    [coder encodeDouble:self.linear.y forKey:@"linear.y"];
    [coder encodeDouble:self.linear.z forKey:@"linear.z"];
    [coder encodeDouble:self.rates.x forKey:@"rates.x"];
    [coder encodeDouble:self.rates.y forKey:@"rates.y"];
    [coder encodeDouble:self.rates.z forKey:@"rates.z"];
    [coder encodeDouble:self.sampleTime forKey:@"timestamp"];
}
- (instancetype)initWithCoder:(NSCoder *)coder {
    if ((self = [self initWithState:(VPhoneAttitudeState){0} timestamp:[coder decodeDoubleForKey:@"timestamp"]])) {
        self.pose = [coder decodeObjectOfClass:VPhoneAttitude.class forKey:@"pose"];
        if (!self.pose || !isfinite(self.sampleTime)) return nil;
        if ([coder containsValueForKey:@"referenceField.x"]) {
            CMMagneticField v = {[coder decodeDoubleForKey:@"referenceField.x"],
                [coder decodeDoubleForKey:@"referenceField.y"],
                [coder decodeDoubleForKey:@"referenceField.z"]};
            if (!isfinite(v.x) || !isfinite(v.y) || !isfinite(v.z)) return nil;
            self.referenceField = v;
            self.hasField = YES;
        }
        if ([coder containsValueForKey:@"linear.x"]) {
            CMAcceleration v = {[coder decodeDoubleForKey:@"linear.x"],
                [coder decodeDoubleForKey:@"linear.y"],
                [coder decodeDoubleForKey:@"linear.z"]};
            if (!isfinite(v.x) || !isfinite(v.y) || !isfinite(v.z)) return nil;
            self.linear = v;
        }
        if ([coder containsValueForKey:@"rates.x"]) {
            CMRotationRate v = {[coder decodeDoubleForKey:@"rates.x"],
                [coder decodeDoubleForKey:@"rates.y"],
                [coder decodeDoubleForKey:@"rates.z"]};
            if (!isfinite(v.x) || !isfinite(v.y) || !isfinite(v.z)) return nil;
            self.rates = v;
        }
    }
    return self;
}
@end

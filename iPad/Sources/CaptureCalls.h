#import <AVFoundation/AVFoundation.h>

NS_ASSUME_NONNULL_BEGIN

/// AVFoundation throws Objective-C exceptions for settings a device doesn't support, and Swift can't catch those: the
/// app would crash the moment an unexpected capture card is plugged in. These wrappers return them as errors.
@interface CaptureCalls : NSObject
+ (BOOL)setFormat:(AVCaptureDeviceFormat *)format
    frameDuration:(CMTime)duration
         onDevice:(AVCaptureDevice *)device
            error:(NSError **)error;
+ (BOOL)setPixelFormat:(OSType)pixelFormat
              onOutput:(AVCaptureVideoDataOutput *)output
                 error:(NSError **)error;
+ (BOOL)startSession:(AVCaptureSession *)session error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END

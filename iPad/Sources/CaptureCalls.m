#import "CaptureCalls.h"

static NSError *CaptureError(NSException *e) {
    NSString *text = e.reason ?: e.name;
    return [NSError errorWithDomain:@"app.castlight.capture" code:1 userInfo:@{NSLocalizedDescriptionKey: text}];
}

@implementation CaptureCalls

+ (BOOL)setFormat:(AVCaptureDeviceFormat *)format
    frameDuration:(CMTime)duration
         onDevice:(AVCaptureDevice *)device
            error:(NSError **)error {
    if (![device lockForConfiguration:error]) { return NO; }
    BOOL ok = YES;
    @try {
        device.activeFormat = format;
    } @catch (NSException *e) {
        if (error) { *error = CaptureError(e); }
        ok = NO;
    }
    if (ok && CMTIME_IS_VALID(duration)) {
        // Some cards only accept their own default rate; the format itself still stands.
        @try {
            device.activeVideoMinFrameDuration = duration;
            device.activeVideoMaxFrameDuration = duration;
        } @catch (NSException *e) {
            if (error) { *error = CaptureError(e); }
            ok = NO;
        }
    }
    [device unlockForConfiguration];
    return ok;
}

+ (BOOL)setPixelFormat:(OSType)pixelFormat onOutput:(AVCaptureVideoDataOutput *)output error:(NSError **)error {
    @try {
        output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(pixelFormat)};
        return YES;
    } @catch (NSException *e) {
        if (error) { *error = CaptureError(e); }
        return NO;
    }
}

+ (BOOL)startSession:(AVCaptureSession *)session error:(NSError **)error {
    @try {
        [session startRunning];
        return YES;
    } @catch (NSException *e) {
        if (error) { *error = CaptureError(e); }
        return NO;
    }
}

@end

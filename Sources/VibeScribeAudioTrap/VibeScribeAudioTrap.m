#import "VibeScribeAudioTrap.h"

BOOL VSInstallAudioTap(
    AVAudioNode *node,
    AVAudioNodeBus bus,
    AVAudioFrameCount bufferSize,
    AVAudioFormat * _Nullable format,
    AVAudioNodeTapBlock block,
    NSError * _Nullable * _Nullable outError
) {
    @try {
        if (@available(macOS 27.0, *)) {
            return [node installTapOnBus:bus bufferSize:bufferSize format:format error:outError block:block];
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [node installTapOnBus:bus bufferSize:bufferSize format:format block:block];
#pragma clang diagnostic pop
        return YES;
    } @catch (NSException *exception) {
        if (outError != NULL) {
            NSString *reason = exception.reason ?: exception.name;
            *outError = [NSError errorWithDomain:exception.name
                                            code:-1
                                        userInfo:@{NSLocalizedDescriptionKey: reason}];
        }
        return NO;
    }
}

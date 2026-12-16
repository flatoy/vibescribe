#import <AVFAudio/AVFAudio.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Installs an audio tap on `node`, converting any Objective-C `NSException`
/// (such as a format mismatch during Bluetooth profile switching) into an `NSError`.
BOOL VSInstallAudioTap(
    AVAudioNode *node,
    AVAudioNodeBus bus,
    AVAudioFrameCount bufferSize,
    AVAudioFormat * _Nullable format,
    AVAudioNodeTapBlock block,
    NSError * _Nullable * _Nullable outError
);

NS_ASSUME_NONNULL_END

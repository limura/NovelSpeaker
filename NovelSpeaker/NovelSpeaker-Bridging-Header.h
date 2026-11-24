//
//  Use this file to import your target's public headers that you would like to expose to Swift.
//

#import <UIKit/UIKit.h>
#import "GlobalDataSingleton.h"
//#import "UriLoader.h"
//#import "NiftyUtility.h"
#import <CommonCrypto/CommonHMAC.h>

#if !TARGET_OS_MACCATALYST && !TARGET_OS_WATCH
#import "IrodoriSpeech.h"
#endif

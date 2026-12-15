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
#import "../native_audio/irodori_cpu/Bridge.h"
#endif

#if !TARGET_OS_WATCH
#include "../Pods/SSZipArchive/SSZipArchive/minizip/mz_compat.h"

// Check the new namespace before the legacy extractor expands any member.
// This does not change the format or limits of unrelated legacy entries.
NS_INLINE BOOL KotoCheckPortraitCropMembers(NSString *path) {
    const uint64_t memberLimit=2*1024*1024, totalLimit=64*1024*1024;
    NSString *root=@"dialogue_portrait_crops_v1";
    unzFile zip=unzOpen64(path.fileSystemRepresentation);
    if (!zip) return NO;
    NSMutableSet<NSString *> *seen=[NSMutableSet set];
    uint64_t total=0;
    BOOL result=NO;
    int status=unzGoToFirstFile(zip);
    while(status==UNZ_OK) {
        unz_file_info64 info={0};
        char name[4097]={0};
        if (unzGetCurrentFileInfo64(zip,&info,name,sizeof(name),NULL,0,NULL,0)!=UNZ_OK ||
            info.size_filename==0 || info.size_filename>=sizeof(name) || memchr(name,0,info.size_filename)) goto done;
        NSString *entry=[[NSString alloc] initWithBytes:name length:info.size_filename encoding:NSUTF8StringEncoding];
        if (!entry) entry=[[NSString alloc] initWithBytes:name length:info.size_filename encoding:NSISOLatin1StringEncoding];
        NSString *normalized=[entry stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if ([[normalized.lowercaseString componentsSeparatedByString:@"/"] containsObject:root]) {
            BOOL directory=[entry isEqualToString:[root stringByAppendingString:@"/"]];
            unsigned mode=(info.external_fa>>16)&0170000;
            if ((info.flag & (1|64|8192)) || (info.compression_method!=0 && info.compression_method!=8) ||
                (mode && mode!=(directory?0040000:0100000)) || (!directory && (info.external_fa&0x18)) ||
                ![entry hasPrefix:[root stringByAppendingString:@"/"]] || [seen containsObject:entry]) goto done;
            if (directory) {
                if (info.uncompressed_size!=0) goto done;
            } else {
                NSString *file=entry.lastPathComponent;
                NSString *ext=file.pathExtension;
                NSUUID *uuid=[[NSUUID alloc] initWithUUIDString:file.stringByDeletingPathExtension];
                if (!uuid || !([ext isEqualToString:@"jpg"] || [ext isEqualToString:@"png"]) ||
                    ![entry isEqualToString:[NSString stringWithFormat:@"%@/%@.%@",root,uuid.UUIDString,ext]] ||
                    seen.count>=1025 || info.uncompressed_size==0 || info.uncompressed_size>memberLimit ||
                    info.uncompressed_size>totalLimit-total) goto done;
                total+=info.uncompressed_size;
            }
            // minizip does not enforce the advertised uncompressed size while
            // decoding. Bound actual output before the legacy extractor runs.
            if (info.compressed_size>memberLimit+65536 || unzOpenCurrentFile(zip)!=UNZ_OK) goto done;
            uint64_t consumed=0;
            int bytesRead=0;
            unsigned char buffer[8192];
            while (consumed<info.uncompressed_size) {
                bytesRead=unzReadCurrentFile(zip,buffer,(uint32_t)MIN(sizeof(buffer),info.uncompressed_size-consumed));
                if (bytesRead<=0) break;
                consumed+=(uint64_t)bytesRead;
            }
            int end=unzReadCurrentFile(zip,buffer,1);
            int closed=unzCloseCurrentFile(zip);
            if (consumed!=info.uncompressed_size || end!=0 || closed!=UNZ_OK) goto done;
            [seen addObject:entry];
        }
        status=unzGoToNextFile(zip);
    }
    result=status==UNZ_END_OF_LIST_OF_FILE;
done:
    unzClose(zip);
    return result;
}
#endif

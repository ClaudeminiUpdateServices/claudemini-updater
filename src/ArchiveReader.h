#import <Foundation/Foundation.h>

// Opens archives (ZIP, 7z, TAR, GZ, BZ2, XZ, TGZ, TBZ, TXZ, deb) with ArchiveCore, entirely in memory-mapped, size-limited steps.
// An attached archive is kept in the workspace (inbox/) and the model gets a preview plus tools to list, read and unpack it.
@interface ArchiveReader : NSObject

+ (BOOL)isArchiveExtension:(NSString *)ext;
+ (BOOL)looksLikeArchive:(NSData *)data;   // by magic bytes

// Copies the attachment into <workspace>/inbox and returns the path relative to the workspace (nil on failure).
+ (NSString *)storeData:(NSData *)data name:(NSString *)name;

// Text for the chat: summary, listing and the text files inside (within fixed budgets). Never nil, never throws.
+ (NSString *)previewForData:(NSData *)data name:(NSString *)name storedPath:(NSString *)storedPath;

// Agent tools (workspace-relative paths).
+ (NSString *)toolList:(NSDictionary *)args;
+ (NSString *)toolRead:(NSDictionary *)args;
+ (NSString *)toolExtract:(NSDictionary *)args;

@end

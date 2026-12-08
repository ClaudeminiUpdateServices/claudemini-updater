#import <Foundation/Foundation.h>

// More writers for the files the AI makes (see FileBlocks): PDF, RTF (also for .doc), ODT, ODS, EPUB, TAR, GZ / TGZ,
// SQLite databases (from an SQL script) and image conversion.
@interface FileWriter : NSObject

// File content for the extension of `name`, or nil when this class does not write that format (or the body is unusable).
// `body` is already free of code fences.
+ (NSData *)dataForName:(NSString *)name body:(NSString *)body;

// GIF / BMP / TIFF / ICO / PNG / JPEG bytes from any image data; nil when the system cannot write that format.
+ (NSData *)convertImageData:(NSData *)data toExtension:(NSString *)ext;

+ (NSString *)mimeForExtension:(NSString *)ext;

@end

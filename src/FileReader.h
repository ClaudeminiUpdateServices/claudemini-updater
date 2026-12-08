#import <Foundation/Foundation.h>

// Turns files the app cannot show to the model directly into text it can read: spreadsheets (XLSX), OpenDocument (ODT/ODS/ODP),
// EPUB, RTF, TAR, GZ, SQLite databases, and, for every other binary format (EXE, DOC, XLS, PSD, fonts, 3D models ...),
// a summary with the size, a checksum, the file signature and the readable strings inside.
@interface FileReader : NSObject

// Text for the extensions this reader understands (xlsx, ods, odt, odp, epub, rtf, tar, gz, tgz, sqlite ...); nil for any other.
+ (NSString *)textForData:(NSData *)data extension:(NSString *)ext name:(NSString *)name;

// Name, size, checksum, signature, archive listing (when it is a ZIP) and readable strings. Never nil.
+ (NSString *)summaryForData:(NSData *)data name:(NSString *)name;

// Formats that are binary by nature: they go straight to the summary instead of being read as text.
+ (BOOL)isBinaryExtension:(NSString *)ext;

// The preview picture inside Pages / Numbers / Keynote documents (and other ZIP packages that carry one); nil if there is none.
+ (NSData *)previewImageForData:(NSData *)data;

@end

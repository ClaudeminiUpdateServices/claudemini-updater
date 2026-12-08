#import <Foundation/Foundation.h>

// Files the AI creates. The model is told (see +instructionForModel:) to write a marked block in its reply:
//
//   [[[file: report.docx]]] ... content ... [[[/file]]]
//   [[[image: 1024x1024]]] a description of the picture [[[/image]]]
//
// When the reply is complete the app cuts the blocks out of the text, builds the real files (DOCX, XLSX, PPTX, ZIP, or any
// text / code file) and returns them as attachments of kind "file"; image blocks come back as jobs for ImageGenerator.
@interface FileBlocks : NSObject

// Text added to the system prompt. Image blocks are only described when the model cannot make pictures by itself.
+ (NSString *)instructionForModel:(NSString *)modelId;

// Returns the reply without the blocks. `attachments` gets one dictionary per file made (AttachmentStore format, kind "file");
// `imageJobs` gets @{ @"prompt", @"size", @"format" } per image block (format may be empty).
+ (NSString *)processReply:(NSString *)reply
              conversation:(NSString *)conversationId
               attachments:(NSArray **)attachments
                 imageJobs:(NSArray **)imageJobs;

// The writers, exposed for testing.
+ (NSArray<NSDictionary *> *)archiveEntriesFromBody:(NSString *)body;   // @[ @{ @"name", @"data" } ] from [[[entry: path]]] markers
+ (NSData *)zipDataWithEntries:(NSArray<NSDictionary *> *)entries;   // @[ @{ @"name": ..., @"data": NSData } ], stored (no compression)
+ (NSData *)docxDataFromMarkdown:(NSString *)text;
+ (NSData *)xlsxDataFromText:(NSString *)text;
+ (NSData *)pptxDataFromText:(NSString *)text;

@end

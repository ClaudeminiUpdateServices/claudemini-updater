#import <Foundation/Foundation.h>

// Makes one picture for an [[[image]]] block of a reply (see FileBlocks). A Gemini model uses a Gemini image model through the
// normal stream (so a Google sign-in or an API key both work); a Claude model goes to the image endpoint of the same server
// as the Claude requests (OpenAI style: POST /v1/images/generations).
@interface ImageGenerator : NSObject

// The name of the model the server is asked for (Claude side). Stored in the user defaults under "claudeImageModel".
+ (NSString *)claudeSideImageModel;

// completion runs on the main queue: `data` is the picture, or nil with a short `errorText`.
+ (void)generateWithPrompt:(NSString *)prompt size:(NSString *)size chatModel:(NSString *)chatModel
                completion:(void (^)(NSData *data, NSString *errorText))completion;

@end

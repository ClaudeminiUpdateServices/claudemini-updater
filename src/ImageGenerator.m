#import "ImageGenerator.h"
#import "Provider.h"
#import "KeyStore.h"
#import "ModelStore.h"
#import "GeminiStream.h"
#import "ChatStreaming.h"
#import "DiagnosticLog.h"

static NSString *const kClaudeImagesURL = @"https://api.nhubcode.io.vn/v1/images/generations";
static NSString *const kImageModelDefaultsKey = @"claudeImageModel";

@implementation ImageGenerator

+ (NSString *)claudeSideImageModel {
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kImageModelDefaultsKey];
    return saved.length > 0 ? saved : @"gpt-image-1";
}

+ (NSString *)geminiImageModel {
    for (NSDictionary *model in [ModelStore cachedModelsForProvider:AIProviderGemini]) {
        NSString *ident = [model[@"id"] isKindOfClass:[NSString class]] ? model[@"id"] : @"";
        NSString *lower = ident.lowercaseString;
        if (([lower containsString:@"flash-image"] || [lower containsString:@"nano-banana"]) && ![lower containsString:@"tts"]) return ident;
    }
    for (NSDictionary *model in [ModelStore cachedModelsForProvider:AIProviderGemini]) {
        NSString *ident = [model[@"id"] isKindOfClass:[NSString class]] ? model[@"id"] : @"";
        if ([ident.lowercaseString containsString:@"image"] && ![ident.lowercaseString containsString:@"tts"]) return ident;
    }
    return @"gemini-2.5-flash-image";
}

+ (void)generateWithPrompt:(NSString *)prompt size:(NSString *)size chatModel:(NSString *)chatModel
                completion:(void (^)(NSData *, NSString *))completion {
    AIProvider provider = [Provider forModelId:chatModel];
    if (provider == AIProviderClaude) {
        [self generateOnClaudeServer:prompt size:size completion:^(NSData *data, NSString *error) {
            if (data.length > 0) { completion(data, nil); return; }
            // A Gemini key (or sign-in) is the second chance when the server has no image endpoint.
            if ([KeyStore loadKeyForProvider:AIProviderGemini].length > 0) {
                [DiagnosticLog log:@"image: server failed (%@), trying Gemini", error ?: @"?"];
                [self generateWithGemini:prompt completion:completion];
            } else {
                completion(nil, error);
            }
        }];
    } else {
        [self generateWithGemini:prompt completion:completion];
    }
}

#pragma mark - Gemini

+ (void)generateWithGemini:(NSString *)prompt completion:(void (^)(NSData *, NSString *))completion {
    NSString *key = [KeyStore loadKeyForProvider:AIProviderGemini] ?: @"";
    NSString *model = [self geminiImageModel];
    NSArray *turns = @[ @{ @"role": @"user", @"parts": @[ @{ @"type": @"text", @"text": prompt } ] } ];
    GeminiStream *stream = [[GeminiStream alloc] initWithKey:key model:model turns:turns system:nil];
    stream.useStreaming = NO;
    __block NSData *picture = nil;
    __block BOOL finished = NO;
    __block GeminiStream *keepAlive = stream;   // the stream must live until it finishes
    stream.onImage = ^(NSData *data, NSString *mime) { if (!picture && data.length > 0) picture = data; };
    stream.onFinish = ^(GeminiStreamError error, NSInteger status, NSString *detail) {
        if (finished) return;
        finished = YES;
        keepAlive = nil;
        if (picture.length > 0) { completion(picture, nil); return; }
        NSString *reason = status == 403 || status == 404 ? @"this key or account cannot use an image model" :
                           (error == GeminiStreamErrorBlocked ? @"the image was blocked" : (detail.length ? detail : @"no image came back"));
        [DiagnosticLog log:@"image (gemini %@) failed: error=%ld http=%ld %@", model, (long)error, (long)status, detail ?: @""];
        completion(nil, [NSString stringWithFormat:@"Gemini (%@): %@", model, reason]);
    };
    [stream start];
}

#pragma mark - Claude side (OpenAI style images endpoint)

+ (void)generateOnClaudeServer:(NSString *)prompt size:(NSString *)size completion:(void (^)(NSData *, NSString *))completion {
    NSString *key = [KeyStore loadKeyForProvider:AIProviderClaude] ?: @"";
    if (key.length == 0) { completion(nil, @"no Claude API key"); return; }
    NSString *model = [self claudeSideImageModel];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kClaudeImagesURL]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:240];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [request setValue:key forHTTPHeaderField:@"x-api-key"];
    NSDictionary *body = @{ @"model": model, @"prompt": prompt, @"n": @1, @"size": size.length ? size : @"1024x1024" };
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSDictionary *root = [json isKindOfClass:[NSDictionary class]] ? json : nil;
        NSArray *items = [root[@"data"] isKindOfClass:[NSArray class]] ? root[@"data"] : nil;
        NSDictionary *first = [items.firstObject isKindOfClass:[NSDictionary class]] ? items.firstObject : nil;
        NSString *b64 = [first[@"b64_json"] isKindOfClass:[NSString class]] ? first[@"b64_json"] : nil;
        NSString *urlString = [first[@"url"] isKindOfClass:[NSString class]] ? first[@"url"] : nil;
        if (b64.length > 0) {
            NSData *image = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(image, image.length ? nil : @"the server sent an image that could not be read"); });
            return;
        }
        if (urlString.length > 0 && [urlString hasPrefix:@"http"]) {
            NSURLSessionDataTask *download = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:urlString]
                                                                        completionHandler:^(NSData *imageData, NSURLResponse *r, NSError *e) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(imageData.length ? imageData : nil, imageData.length ? nil : @"the image link could not be downloaded"); });
            }];
            [download resume];
            return;
        }
        NSString *message = nil;
        id err = root[@"error"];
        if ([err isKindOfClass:[NSDictionary class]]) message = [err[@"message"] isKindOfClass:[NSString class]] ? err[@"message"] : nil;
        else if ([err isKindOfClass:[NSString class]]) message = err;
        if (message.length == 0 && error) message = error.localizedDescription;
        if (message.length == 0) message = [NSString stringWithFormat:@"HTTP %ld", (long)status];
        if (message.length > 160) message = [message substringToIndex:160];
        [DiagnosticLog log:@"image (server %@) failed: http=%ld %@", model, (long)status, message];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil, [NSString stringWithFormat:@"%@ (%@)", message, model]); });
    }];
    [task resume];
}

@end

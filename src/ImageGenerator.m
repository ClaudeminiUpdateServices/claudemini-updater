#import "ImageGenerator.h"
#import "Provider.h"
#import "KeyStore.h"
#import "ModelStore.h"
#import "GeminiStream.h"
#import "ChatStreaming.h"
#import "DiagnosticLog.h"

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

#pragma mark - Claude side (the gateway: images endpoint, then chat endpoint)

static NSString *const kGatewayBase = @"https://api.nhubcode.io.vn";

// The result of one HTTP exchange, read on the calling (background) thread.
static NSDictionary *PostJSON(NSString *path, NSString *key, NSDictionary *body, NSTimeInterval timeout) {
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[kGatewayBase stringByAppendingString:path]]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
    request.HTTPMethod = @"POST";
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [request setValue:key forHTTPHeaderField:@"x-api-key"];
    request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *data = nil; __block NSInteger status = 0; __block NSError *netErr = nil;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d; netErr = e; status = [r isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)r).statusCode : 0;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 10) * NSEC_PER_SEC))) != 0) {
        [task cancel];
        return @{ @"status": @0, @"error": @"timed out" };
    }
    id json = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    r[@"status"] = @(status);
    if ([json isKindOfClass:[NSDictionary class]]) r[@"json"] = json;
    if (netErr) r[@"error"] = netErr.localizedDescription;
    else if (![json isKindOfClass:[NSDictionary class]] && data.length) r[@"raw"] = [[NSString alloc] initWithData:[data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)200))] encoding:NSUTF8StringEncoding] ?: @"";
    return r;
}

static NSString *ErrorText(NSDictionary *r) {
    NSDictionary *root = r[@"json"];
    id err = root[@"error"];
    NSString *m = nil;
    if ([err isKindOfClass:[NSDictionary class]]) m = [err[@"message"] isKindOfClass:[NSString class]] ? err[@"message"] : nil;
    else if ([err isKindOfClass:[NSString class]]) m = err;
    if (m.length == 0 && [root[@"message"] isKindOfClass:[NSString class]]) m = root[@"message"];
    if (m.length == 0) m = r[@"error"];
    if (m.length == 0) m = r[@"raw"];
    if (m.length == 0) m = [NSString stringWithFormat:@"HTTP %ld", (long)[r[@"status"] integerValue]];
    return m.length > 140 ? [m substringToIndex:140] : m;
}

static NSData *DataFromDataURI(NSString *uri) {
    NSRange comma = [uri rangeOfString:@"base64,"];
    if (![uri hasPrefix:@"data:image"] || comma.location == NSNotFound) return nil;
    return [[NSData alloc] initWithBase64EncodedString:[uri substringFromIndex:NSMaxRange(comma)] options:NSDataBase64DecodingIgnoreUnknownCharacters];
}

static NSData *Download(NSString *url) {
    if (![url hasPrefix:@"http"]) return nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *out = nil;
    NSURLSessionDataTask *t = [[NSURLSession sharedSession] dataTaskWithURL:[NSURL URLWithString:url] completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        if (d.length > 100 && [r isKindOfClass:[NSHTTPURLResponse class]] && ((NSHTTPURLResponse *)r).statusCode == 200) out = d;
        dispatch_semaphore_signal(sem);
    }];
    [t resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 90 * NSEC_PER_SEC)) != 0) [t cancel];
    return out;
}

// A picture out of whatever shape the gateway answered in: OpenAI images (b64_json / url), chat completions with images,
// a data URI or a link in the text, content parts, Anthropic-style image blocks.
static NSData *PictureFromValue(id v, int depth) {
    if (depth > 6 || !v) return nil;
    if ([v isKindOfClass:[NSString class]]) {
        NSString *s = v;
        NSData *d = DataFromDataURI(s);
        if (d.length) return d;
        NSRange du = [s rangeOfString:@"data:image/"];
        if (du.location != NSNotFound) {
            NSString *tail = [s substringFromIndex:du.location];
            NSRange end = [tail rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@") \"'\n\\<>"]];
            d = DataFromDataURI(end.location == NSNotFound ? tail : [tail substringToIndex:end.location]);
            if (d.length) return d;
        }
        NSRegularExpression *md = [NSRegularExpression regularExpressionWithPattern:@"!\\[[^\\]]*\\]\\((https?://[^)\\s]+)\\)" options:0 error:nil];
        NSTextCheckingResult *m = [md firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
        if (m) return Download([s substringWithRange:[m rangeAtIndex:1]]);
        NSRegularExpression *plain = [NSRegularExpression regularExpressionWithPattern:@"https?://[^\\s)\"'<>]+\\.(?:png|jpe?g|webp|gif)(?:\\?[^\\s)\"'<>]*)?" options:NSRegularExpressionCaseInsensitive error:nil];
        m = [plain firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
        if (m) return Download([s substringWithRange:m.range]);
        return nil;
    }
    if ([v isKindOfClass:[NSArray class]]) {
        for (id item in v) { NSData *d = PictureFromValue(item, depth + 1); if (d.length) return d; }
        return nil;
    }
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSDictionary *o = v;
        NSString *b64 = [o[@"b64_json"] isKindOfClass:[NSString class]] ? o[@"b64_json"] : nil;
        if (b64.length > 100) { NSData *d = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters]; if (d.length) return d; }
        id src = o[@"source"];
        if ([src isKindOfClass:[NSDictionary class]] && [src[@"data"] isKindOfClass:[NSString class]] && [src[@"data"] length] > 100) {
            NSData *d = [[NSData alloc] initWithBase64EncodedString:src[@"data"] options:NSDataBase64DecodingIgnoreUnknownCharacters];
            if (d.length) return d;
        }
        for (NSString *key in @[@"url", @"image_url", @"images", @"data", @"content", @"message", @"choices", @"output", @"result", @"inline_data", @"inlineData"]) {
            id child = o[key];
            if ([key isEqualToString:@"inline_data"] || [key isEqualToString:@"inlineData"]) {
                NSString *dat = [child isKindOfClass:[NSDictionary class]] ? child[@"data"] : nil;
                if (dat.length > 100) { NSData *d = [[NSData alloc] initWithBase64EncodedString:dat options:NSDataBase64DecodingIgnoreUnknownCharacters]; if (d.length) return d; }
                continue;
            }
            NSData *d = PictureFromValue(child, depth + 1);
            if (d.length) return d;
        }
    }
    return nil;
}

static BOOL LooksLikeImageModel(NSString *ident) {
    NSString *l = ident.lowercaseString;
    if ([l containsString:@"tts"] || [l containsString:@"embed"] || [l containsString:@"vision"]) return NO;
    for (NSString *w in @[@"image", @"dall", @"imagen", @"flux", @"nano-banana", @"midjourney", @"stable-diffusion", @"sdxl", @"seedream", @"cogview", @"recraft"])
        if ([l containsString:w]) return YES;
    return NO;
}

// Models to try, best first: the one that worked last time, the gateway's own image models, then common names.
+ (NSArray<NSString *> *)claudeSideImageCandidates {
    NSMutableArray *list = [NSMutableArray array];
    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:kImageModelDefaultsKey];
    if (saved.length) [list addObject:saved];
    for (NSDictionary *m in [ModelStore cachedModelsForProvider:AIProviderClaude]) {
        NSString *ident = [m[@"id"] isKindOfClass:[NSString class]] ? m[@"id"] : nil;
        if (ident.length && LooksLikeImageModel(ident) && ![list containsObject:ident]) [list addObject:ident];
    }
    for (NSString *d in @[@"gpt-image-1", @"dall-e-3", @"gemini-2.5-flash-image", @"gemini-3-pro-image-preview", @"imagen-4.0-generate-001"])
        if (![list containsObject:d]) [list addObject:d];
    if (list.count > 7) [list removeObjectsInRange:NSMakeRange(7, list.count - 7)];
    return list;
}

+ (void)generateOnClaudeServer:(NSString *)prompt size:(NSString *)size completion:(void (^)(NSData *, NSString *))completion {
    NSString *key = [KeyStore loadKeyForProvider:AIProviderClaude] ?: @"";
    if (key.length == 0) { completion(nil, @"no Claude API key"); return; }
    NSArray *candidates = [self claudeSideImageCandidates];
    NSString *wantedSize = size.length ? size : @"1024x1024";
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *notes = [NSMutableArray array];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:420];   // all attempts together
        NSData *picture = nil;
        NSString *winner = nil;
        BOOL noImagesRoute = NO;     // the gateway has no /v1/images/generations at all
        BOOL keyRefused = NO;
        for (NSString *model in candidates) {
            if (keyRefused || [deadline timeIntervalSinceNow] <= 0) break;
            // 1) the OpenAI images endpoint
            if (!noImagesRoute) {
                NSDictionary *r = PostJSON(@"/v1/images/generations", key, @{ @"model": model, @"prompt": prompt, @"n": @1, @"size": wantedSize }, 200);
                NSInteger st = [r[@"status"] integerValue];
                picture = PictureFromValue(r[@"json"], 0);
                if (picture.length) { winner = model; break; }
                if (st == 401) { keyRefused = YES; [notes addObject:@"the gateway refused the key (401)"]; break; }
                NSString *why = ErrorText(r);
                if (st == 404 && ([why.lowercaseString containsString:@"not found"] || [why.lowercaseString containsString:@"invalid url"]) && ![why.lowercaseString containsString:@"model"]) noImagesRoute = YES;
                [notes addObject:[NSString stringWithFormat:@"%@: %@", model, why]];
                [DiagnosticLog log:@"image (images endpoint, %@) failed: http=%ld %@", model, (long)st, why];
            }
            // 2) chat completions with an image-capable model (Gemini image models answer this way)
            if (LooksLikeImageModel(model)) {
                NSDictionary *body = @{ @"model": model, @"messages": @[ @{ @"role": @"user", @"content": [@"Generate an image: " stringByAppendingString:prompt] } ],
                                        @"modalities": @[@"image", @"text"], @"stream": @NO };
                NSDictionary *r = PostJSON(@"/v1/chat/completions", key, body, 200);
                NSInteger st = [r[@"status"] integerValue];
                picture = PictureFromValue(r[@"json"], 0);
                if (picture.length) { winner = model; break; }
                if (st == 401) { keyRefused = YES; [notes addObject:@"the gateway refused the key (401)"]; break; }
                NSString *why = ErrorText(r);
                [notes addObject:[NSString stringWithFormat:@"%@ (chat): %@", model, why]];
                [DiagnosticLog log:@"image (chat endpoint, %@) failed: http=%ld %@", model, (long)st, why];
            }
        }
        if (picture.length && winner) [[NSUserDefaults standardUserDefaults] setObject:winner forKey:kImageModelDefaultsKey];
        NSString *error = nil;
        if (picture.length == 0) {
            NSArray *shown = notes.count > 4 ? [notes subarrayWithRange:NSMakeRange(0, 4)] : notes;
            error = shown.count ? [shown componentsJoinedByString:@"; "] : @"the gateway did not answer";
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(picture.length ? picture : nil, error); });
    });
}

@end

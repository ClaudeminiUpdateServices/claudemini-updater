#import "TokenInfo.h"
#import "ModelStore.h"

@implementation TokenInfo

+ (long long)estimateTokensForText:(NSString *)text {
    if (text.length == 0) return 0;
    double ascii = 0, latin = 0, cjk = 0, other = 0, astral = 0;
    NSUInteger n = text.length;
    for (NSUInteger i = 0; i < n; i++) {
        unichar c = [text characterAtIndex:i];
        if (c < 128) ascii++;
        else if (c >= 0xD800 && c <= 0xDFFF) astral++;
        else if (c < 0x250 || (c >= 0x1E00 && c <= 0x1EFF)) latin++;
        else if ((c >= 0x3040 && c <= 0x30FF) || (c >= 0x3400 && c <= 0x9FFF) || (c >= 0xAC00 && c <= 0xD7AF)) cjk++;
        else other++;
    }
    return (long long)ceil(ascii / 3.7 + latin / 1.2 + cjk + other / 2.2 + astral * 0.75);
}

+ (void)limitsForModel:(NSString *)modelId contextTokens:(long long *)context maxOutput:(long long *)maxOutput fromAPI:(BOOL *)fromAPI {
    long long ctx = 0, out = 0;
    BOOL api = NO;
    AIProvider provider = [Provider forModelId:modelId];
    NSInteger apiIn = [ModelStore maxInputTokensForModelId:modelId provider:provider];
    NSInteger apiOut = [ModelStore maxOutputTokensForModelId:modelId provider:provider];
    if (apiIn > 0) { ctx = apiIn; api = YES; }
    if (apiOut > 0) { out = apiOut; api = YES; }

    NSString *m = modelId.lowercaseString ?: @"";
    if (ctx == 0 || out == 0) {
        long long fctx = 0, fout = 0;
        if (provider == AIProviderClaude) {
            fctx = 200000;
            if ([m containsString:@"opus-4-1"] || [m containsString:@"opus-4-0"] || [m isEqualToString:@"claude-opus-4"] || [m containsString:@"opus-4-2025"]) fout = 32000;
            else if ([m containsString:@"3-5"] || [m containsString:@"3.5"]) fout = 8192;
            else if ([m containsString:@"claude-3-opus"] || [m containsString:@"claude-3-haiku"]) fout = 4096;
            else fout = 64000;
        } else {
            fctx = 1048576;
            if ([m containsString:@"1.5-pro"]) fctx = 2097152;
            if ([m containsString:@"1.5"] || [m containsString:@"2.0"] || [m containsString:@"gemma"]) fout = 8192;
            else fout = 65536;
            if ([m containsString:@"gemma"]) fctx = 131072;
        }
        if (ctx == 0) ctx = fctx;
        if (out == 0) out = fout;
    }
    if (context) *context = ctx;
    if (maxOutput) *maxOutput = out;
    if (fromAPI) *fromAPI = api;
}

@end

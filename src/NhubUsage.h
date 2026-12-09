#import <Foundation/Foundation.h>

// How much of the nhubcode key has been used. Same logic as the standalone usage API (Cloudflare Worker): tries the gateway's
// /api/usage/token, then the OpenAI-style /v1/dashboard/billing endpoints. The key only goes to api.nhubcode.io.vn.
//
// The result: @{ @"used", @"total", @"remaining" (NSNumber or NSNull), @"unlimited" (BOOL), @"unit" ("token" or "usd"), @"at" (time) }
// or, on failure, @{ @"error": @"invalid_key" | @"no_usage_endpoint" | @"network" }.
@interface NhubUsage : NSObject
+ (void)fetchWithKey:(NSString *)key completion:(void (^)(NSDictionary *result))completion;
+ (NSDictionary *)cached;   // the last good result, or nil
@end

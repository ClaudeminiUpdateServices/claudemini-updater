#import "GitHubAuth.h"
#import <Security/Security.h>

static NSString *const kClientID = @"178c6fc778ccc68e1d6a";   // GitHub CLI's OAuth app, as in gh and Luros
static NSString *const kScopes = @"repo workflow read:user";
static NSString *const kService = @"com.puc.claudemini.github";

static NSMutableDictionary *KeychainQuery(NSString *account) {
    return [@{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword, (__bridge id)kSecAttrService: kService,
               (__bridge id)kSecAttrAccount: account } mutableCopy];
}
static NSString *KeychainGet(NSString *account) {
    NSMutableDictionary *q = KeychainQuery(account);
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *d = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
}
static void KeychainSet(NSString *account, NSString *value) {
    SecItemDelete((__bridge CFDictionaryRef)KeychainQuery(account));
    if (value.length == 0) return;
    NSMutableDictionary *q = KeychainQuery(account);
    q[(__bridge id)kSecValueData] = [value dataUsingEncoding:NSUTF8StringEncoding];
    q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}

@implementation GitHubAuth

+ (NSString *)token { return KeychainGet(@"token"); }
+ (NSString *)login { return [[NSUserDefaults standardUserDefaults] stringForKey:@"githubLogin"]; }
+ (BOOL)signedIn { return [self token].length > 0; }
+ (void)signOut {
    KeychainSet(@"token", nil);
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"githubLogin"];
}

// A form posted for a JSON answer, as GitHub's OAuth endpoints take it.
+ (NSDictionary *)postForm:(NSDictionary *)form to:(NSString *)url status:(NSInteger *)status {
    NSMutableArray *parts = [NSMutableArray array];
    NSCharacterSet *ok = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~"];
    for (NSString *k in form) [parts addObject:[NSString stringWithFormat:@"%@=%@", k, [form[k] stringByAddingPercentEncodingWithAllowedCharacters:ok]]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url] cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    req.HTTPBody = [[parts componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil; __block NSInteger st = 0;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d; st = e ? 0 : [(NSHTTPURLResponse *)r statusCode]; dispatch_semaphore_signal(sem);
    }] resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
    if (status) *status = st;
    id o = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
    return [o isKindOfClass:[NSDictionary class]] ? o : @{};
}

+ (void)requestCode:(void (^)(NSDictionary *, NSString *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger st = 0;
        NSDictionary *a = [self postForm:@{ @"client_id": kClientID, @"scope": kScopes } to:@"https://github.com/login/device/code" status:&st];
        NSString *err = nil;
        NSDictionary *code = nil;
        NSString *userCode = a[@"user_code"], *deviceCode = a[@"device_code"], *page = a[@"verification_uri"];
        if (a[@"error"]) err = a[@"error_description"] ?: a[@"error"];
        else if (st != 200 || ![userCode isKindOfClass:[NSString class]] || ![deviceCode isKindOfClass:[NSString class]] || ![page hasPrefix:@"https://"])
            err = st == 0 ? @"network" : @"unreadable";
        else code = @{ @"userCode": userCode, @"deviceCode": deviceCode, @"verificationURL": page,
                       @"expiresIn": a[@"expires_in"] ?: @900, @"interval": @(MAX(1, [a[@"interval"] doubleValue])) };
        dispatch_async(dispatch_get_main_queue(), ^{ completion(code, err); });
    });
}

+ (void)pollForCode:(NSDictionary *)code cancelled:(BOOL (^)(void))isCancelled completion:(void (^)(NSString *, NSString *))completion {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        double interval = [code[@"interval"] doubleValue], margin = 1.2, waited = 0, expires = [code[@"expiresIn"] doubleValue];
        NSString *token = nil, *err = nil;
        while (1) {
            double pause = interval * margin;
            if (waited + pause >= expires) { err = @"expired"; break; }
            for (double t = 0; t < pause; t += 0.5) {
                if (isCancelled && isCancelled()) return;
                [NSThread sleepForTimeInterval:0.5];
            }
            waited += pause;
            if (isCancelled && isCancelled()) return;
            NSInteger st = 0;
            NSDictionary *a = [self postForm:@{ @"client_id": kClientID, @"device_code": code[@"deviceCode"],
                                                @"grant_type": @"urn:ietf:params:oauth:grant-type:device_code" }
                                          to:@"https://github.com/login/oauth/access_token" status:&st];
            if ([a[@"access_token"] isKindOfClass:[NSString class]] && [a[@"access_token"] length]) { token = a[@"access_token"]; break; }
            NSString *e = a[@"error"];
            if ([e isEqualToString:@"authorization_pending"] || (!e && st == 0)) continue;
            if ([e isEqualToString:@"slow_down"]) { interval = a[@"interval"] ? MAX(1, [a[@"interval"] doubleValue]) : interval + 5; margin = 1.4; continue; }
            if ([e isEqualToString:@"expired_token"]) err = @"expired";
            else if ([e isEqualToString:@"access_denied"]) err = @"denied";
            else err = a[@"error_description"] ?: e ?: @"unreadable";
            break;
        }
        NSString *login = nil;
        if (token) {
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://api.github.com/user"]];
            [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
            [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
            [req setValue:@"ClaudeMini" forHTTPHeaderField:@"User-Agent"];
            dispatch_semaphore_t sem = dispatch_semaphore_create(0);
            __block NSData *body = nil;
            [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e2) { body = d; dispatch_semaphore_signal(sem); }] resume];
            dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC));
            id o = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
            login = [o isKindOfClass:[NSDictionary class]] ? o[@"login"] : nil;
            if (login.length) {
                KeychainSet(@"token", token);
                [[NSUserDefaults standardUserDefaults] setObject:login forKey:@"githubLogin"];
            } else err = @"unreadable";
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(login.length ? login : nil, login.length ? nil : err); });
    });
}

+ (NSString *)apiRequestMethod:(NSString *)method path:(NSString *)path body:(NSString *)body {
    NSString *token = [self token];
    if (token.length == 0) return @"error: not signed in to GitHub (Settings > GitHub account)";
    NSString *m = method.length ? method.uppercaseString : @"GET";
    if (![@[@"GET", @"POST", @"PUT", @"PATCH", @"DELETE"] containsObject:m]) return @"error: method must be GET, POST, PUT, PATCH or DELETE";
    NSString *p = [path hasPrefix:@"/"] ? path : [@"/" stringByAppendingString:path ?: @""];
    if ([p containsString:@".."] || [p containsString:@"//"] || [p containsString:@"@"] || [p containsString:@"\\"]) return @"error: bad path";
    NSURL *url = [NSURL URLWithString:[@"https://api.github.com" stringByAppendingString:p]];
    if (!url || ![url.host isEqualToString:@"api.github.com"]) return @"error: bad path";
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:30];
    req.HTTPMethod = m;
    [req setValue:[@"Bearer " stringByAppendingString:token] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    [req setValue:@"ClaudeMini" forHTTPHeaderField:@"User-Agent"];
    if (body.length) { req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding]; [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"]; }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *data = nil; __block NSInteger st = 0; __block NSError *ne = nil;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        data = d; ne = e; st = e ? 0 : [(NSHTTPURLResponse *)r statusCode]; dispatch_semaphore_signal(sem);
    }] resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 40 * NSEC_PER_SEC)) != 0) return @"error: timed out";
    if (ne) return [@"error: " stringByAppendingString:ne.localizedDescription];
    NSString *text = [[NSString alloc] initWithData:data ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
    if (text.length > 60000) text = [[text substringToIndex:60000] stringByAppendingString:@"\n[cut]"];
    if (st == 401) { return @"error: GitHub refused the token (HTTP 401); sign in again"; }
    return [NSString stringWithFormat:@"HTTP %ld\n%@", (long)st, text.length ? text : @"(empty)"];
}

@end

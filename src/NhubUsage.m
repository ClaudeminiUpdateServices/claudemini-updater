#import "NhubUsage.h"

static NSString *const kBase = @"https://api.nhubcode.io.vn";
static NSString *const kCacheKey = @"nhubUsageCache";

static NSNumber *Num(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return v;
    if ([v isKindOfClass:[NSString class]] && [v length] > 0) {
        NSScanner *sc = [NSScanner scannerWithString:v];
        double d;
        if ([sc scanDouble:&d] && sc.atEnd) return @(d);
    }
    return nil;
}

@implementation NhubUsage

+ (NSDictionary *)cached {
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kCacheKey];
    return d.count ? d : nil;
}

// status: 0 network failure, 200 ok (json in *json), 401/403 refused, other = not available
+ (NSInteger)get:(NSString *)path key:(NSString *)key json:(id *)json {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[kBase stringByAppendingString:path]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:20];
    [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSInteger status = 0;
    NSURLSessionDataTask *t = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d;
        status = e ? 0 : [(NSHTTPURLResponse *)r statusCode];
        dispatch_semaphore_signal(sem);
    }];
    [t resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_SEC)) != 0) { [t cancel]; return 0; }
    if (status == 200 && body) {
        id o = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
        if (o && json) *json = o;
        if (!o) return 204;
    }
    return status;
}

+ (void)fetchWithKey:(NSString *)key completion:(void (^)(NSDictionary *))completion {
    if (key.length == 0) { completion(@{ @"error": @"invalid_key" }); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSDictionary *result = [self lookup:key];
        if (!result[@"error"]) [[NSUserDefaults standardUserDefaults] setObject:result forKey:kCacheKey];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(result); });
    });
}

+ (NSDictionary *)lookup:(NSString *)key {
    id json = nil;
    NSInteger st = [self get:@"/api/usage/token" key:key json:&json];
    if (st == 401 || st == 403) return @{ @"error": @"invalid_key" };
    BOOL network = (st == 0);
    if (st == 200 && [json isKindOfClass:[NSDictionary class]]) {
        NSDictionary *d = [json[@"data"] isKindOfClass:[NSDictionary class]] ? json[@"data"] : json;
        NSNumber *granted = Num(d[@"total_granted"]), *used = Num(d[@"total_used"]), *avail = Num(d[@"total_available"]);
        if (granted || used) {
            BOOL unlimited = [d[@"unlimited_quota"] boolValue];
            NSNumber *total = granted ?: ((used && avail) ? @(used.doubleValue + avail.doubleValue) : nil);
            NSNumber *left = avail ?: ((total && used) ? @(total.doubleValue - used.doubleValue) : nil);
            return @{ @"used": used ?: [NSNull null], @"total": total ?: [NSNull null], @"remaining": left ?: [NSNull null],
                      @"unlimited": @(unlimited), @"unit": @"token", @"at": @([[NSDate date] timeIntervalSince1970]) };
        }
    }
    json = nil;
    st = [self get:@"/v1/dashboard/billing/subscription" key:key json:&json];
    if (st == 401 || st == 403) return @{ @"error": @"invalid_key" };
    if (st == 0) network = YES;
    if (st == 200 && [json isKindOfClass:[NSDictionary class]]) {
        NSNumber *limit = Num(json[@"hard_limit_usd"] ?: json[@"system_hard_limit_usd"]);
        NSDateFormatter *f = [[NSDateFormatter alloc] init];
        f.dateFormat = @"yyyy-MM-dd";
        f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        NSString *from = [f stringFromDate:[NSDate dateWithTimeIntervalSinceNow:-99 * 86400]];
        NSString *to = [f stringFromDate:[NSDate dateWithTimeIntervalSinceNow:86400]];
        id uj = nil;
        [self get:[NSString stringWithFormat:@"/v1/dashboard/billing/usage?start_date=%@&end_date=%@", from, to] key:key json:&uj];
        NSNumber *cents = [uj isKindOfClass:[NSDictionary class]] ? Num(uj[@"total_usage"]) : nil;
        if (limit || cents) {
            NSNumber *used = cents ? @(cents.doubleValue / 100.0) : nil;
            BOOL unlimited = limit && limit.doubleValue >= 100000000;
            NSNumber *left = (limit && used) ? @(limit.doubleValue - used.doubleValue) : nil;
            return @{ @"used": used ?: [NSNull null], @"total": limit ?: [NSNull null], @"remaining": left ?: [NSNull null],
                      @"unlimited": @(unlimited), @"unit": @"usd", @"at": @([[NSDate date] timeIntervalSince1970]) };
        }
    }
    return @{ @"error": network ? @"network" : @"no_usage_endpoint" };
}

@end

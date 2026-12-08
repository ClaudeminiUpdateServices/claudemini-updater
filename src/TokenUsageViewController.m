#import "TokenUsageViewController.h"
#import "AppSettings.h"
#import "Theme.h"
#import "Strings.h"
#import "FontStyle.h"
#import "TokenInfo.h"
#import "ModelStore.h"
#import <WebKit/WebKit.h>

@interface TokenUsageViewController () <WKNavigationDelegate>
@property (strong, nonatomic) WKWebView *webView;
@end

@implementation TokenUsageViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = L(@"usage_title");
    self.view.backgroundColor = [Theme background];
    self.webView = [[WKWebView alloc] initWithFrame:self.view.bounds configuration:[[WKWebViewConfiguration alloc] init]];
    self.webView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.webView.opaque = NO;
    self.webView.backgroundColor = [Theme background];
    self.webView.scrollView.backgroundColor = [Theme background];
    self.webView.navigationDelegate = self;
    [self.view addSubview:self.webView];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(reload) name:kNotifThemeChanged object:nil];
    [self reload];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.isViewLoaded && self.webView.URL) [self reload];
}

- (NSString *)resourceText:(NSString *)name ext:(NSString *)ext {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:ext inDirectory:@"web"];
    NSString *text = path ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] : nil;
    return text ?: @"";
}

- (NSString *)json:(id)object {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    NSString *s = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"{}";
    // keep the text safe inside a <script> block
    return [s stringByReplacingOccurrencesOfString:@"</" withString:@"<\\/"];
}

// Limits for the page: the model's own (from the provider's model list, or the app's built-in figures) and whatever rate-limit
// headers the API sent with its last answer.
- (NSDictionary *)limitsInfo {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSString *model = self.modelId.length ? self.modelId : ([ModelStore selectedModelId] ?: @"");
    long long context = 0, maxOut = 0;
    BOOL fromAPI = NO;
    [TokenInfo limitsForModel:model contextTokens:&context maxOutput:&maxOut fromAPI:&fromAPI];
    info[@"model"] = model;
    info[@"context"] = @(context);
    info[@"maxOut"] = @(maxOut);
    info[@"api"] = @(fromAPI);
    info[@"setting"] = @([AppSettings maxOutputTokens]);
    info[@"chat"] = @(self.conversationTokens);

    NSDictionary *rate = [AppSettings rateLimitInfo];
    if (rate) {
        NSDictionary *h = rate[@"headers"];
        NSMutableArray *rows = [NSMutableArray array];
        NSArray *kinds = @[ @[@"requests", @"req"], @[@"tokens", @"tok"], @[@"input-tokens", @"in"], @[@"output-tokens", @"out"] ];
        for (NSArray *kind in kinds) {
            NSString *name = kind[0];
            NSString *limit = h[[@"anthropic-ratelimit-" stringByAppendingFormat:@"%@-limit", name]] ?: h[[@"x-ratelimit-limit-" stringByAppendingString:name]] ?: h[[@"ratelimit-limit-" stringByAppendingString:name]];
            NSString *left = h[[@"anthropic-ratelimit-" stringByAppendingFormat:@"%@-remaining", name]] ?: h[[@"x-ratelimit-remaining-" stringByAppendingString:name]] ?: h[[@"ratelimit-remaining-" stringByAppendingString:name]];
            NSString *reset = h[[@"anthropic-ratelimit-" stringByAppendingFormat:@"%@-reset", name]] ?: h[[@"x-ratelimit-reset-" stringByAppendingString:name]] ?: h[[@"ratelimit-reset-" stringByAppendingString:name]];
            if (limit.length == 0 && left.length == 0) continue;
            [rows addObject:@{ @"k": kind[1], @"limit": limit ?: @"", @"left": left ?: @"", @"reset": reset ?: @"" }];
        }
        // headers without the usual names are still shown, so nothing the server says is lost
        if (rows.count == 0) {
            NSMutableArray *raw = [NSMutableArray array];
            for (NSString *key in [h.allKeys sortedArrayUsingSelector:@selector(compare:)]) [raw addObject:@{ @"name": key, @"value": h[key] }];
            info[@"raw"] = raw;
        }
        info[@"rate"] = rows;
        info[@"rateAt"] = rate[@"at"] ?: @0;
    }
    return info;
}

- (void)reload {
    NSString *html = [self resourceText:@"usage" ext:@"html"];
    NSDictionary *strings = @{
        @"day": L(@"usage_day"), @"week": L(@"usage_week"), @"month": L(@"usage_month"), @"year": L(@"usage_year"),
        @"labDay": L(@"usage_lab_day"), @"labWeek": L(@"usage_lab_week"), @"labMonth": L(@"usage_lab_month"), @"labYear": L(@"usage_lab_year"),
        @"input": L(@"usage_input"), @"output": L(@"usage_output"), @"total": L(@"usage_total"),
        @"budget": L(@"usage_budget"), @"vsPrev": L(@"usage_vs_prev"), @"up": L(@"usage_up"), @"down": L(@"usage_down"),
        @"empty": L(@"usage_empty"), @"note": L(@"usage_note"), @"period": L(@"usage_period"),
        @"limTitle": L(@"usage_lim_title"), @"limModel": L(@"usage_lim_model"), @"limContext": L(@"usage_lim_context"),
        @"limOut": L(@"usage_lim_out"), @"limSetting": L(@"usage_lim_setting"), @"limChat": L(@"usage_lim_chat"),
        @"limApi": L(@"usage_lim_api"), @"limBuiltin": L(@"usage_lim_builtin"), @"limUnknown": L(@"usage_lim_unknown"),
        @"rateTitle": L(@"usage_rate_title"), @"rateNone": L(@"usage_rate_none"), @"rateLeft": L(@"usage_rate_left"),
        @"rateReset": L(@"usage_rate_reset"), @"rateAt": L(@"usage_rate_at"), @"rateReq": L(@"usage_rate_req"),
        @"rateTok": L(@"usage_rate_tok"), @"rateIn": L(@"usage_rate_in"), @"rateOut": L(@"usage_rate_out"), @"tokenWord": L(@"usage_token_word")
    };
    NSDictionary *data = @{
        @"limits": [self limitsInfo],
        @"history": [AppSettings tokenUsageHistory],
        @"strings": strings,
        @"today": @([AppSettings dailyTokenUsage]),
        @"budget": @([AppSettings dailyTokenBudget])
    };
    NSString *css = [NSString stringWithFormat:@"%@\n:root{--ui-font:%@;}\n%@", [Theme webThemeCSS], CMWebFontStack(), CMRoundedFontFaceCSS()];
    html = [html stringByReplacingOccurrencesOfString:@"{{THEME}}" withString:css];
    html = [html stringByReplacingOccurrencesOfString:@"{{DATA}}" withString:[self json:data]];
    [self.webView loadHTMLString:html baseURL:nil];
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))handler {
    handler(action.navigationType == WKNavigationTypeLinkActivated ? WKNavigationActionPolicyCancel : WKNavigationActionPolicyAllow);
}

@end

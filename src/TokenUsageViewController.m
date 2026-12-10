#import "TokenUsageViewController.h"
#import "AppSettings.h"
#import "Theme.h"
#import "Strings.h"
#import "FontStyle.h"
#import "TokenInfo.h"
#import "NhubUsage.h"
#import "KeyStore.h"
#import "Provider.h"
#import "ModelStore.h"
#import <WebKit/WebKit.h>

@interface TokenUsageViewController () <WKNavigationDelegate>
@property (strong, nonatomic) WKWebView *webView;
@property (strong, nonatomic) NSDictionary *accountResult;   // the gateway's answer, replayed when the page has finished loading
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
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh target:self action:@selector(refreshTapped)];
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
    self.accountResult = nil;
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
        @"rateTok": L(@"usage_rate_tok"), @"rateIn": L(@"usage_rate_in"), @"rateOut": L(@"usage_rate_out"), @"tokenWord": L(@"usage_token_word"),
        @"acctTitle": L(@"acct_title"), @"acctUsed": L(@"acct_used"), @"acctTotal": L(@"acct_total"), @"acctLeft": L(@"acct_left"),
        @"acctUnlimited": L(@"acct_unlimited"), @"acctLoading": L(@"acct_loading"), @"acctInvalid": L(@"acct_invalid"),
        @"acctRefresh": L(@"acct_refresh"), @"acctNone": L(@"acct_none"), @"acctNet": L(@"acct_net"), @"acctNoKey": L(@"acct_nokey"), @"acctUsd": L(@"acct_usd")
    };
    NSDictionary *data = @{
        @"limits": [self limitsInfo],
        @"account": [NhubUsage cached] ?: [NSNull null],
        @"hasKey": @([KeyStore hasKeyForProvider:AIProviderClaude]),
        @"history": [AppSettings tokenUsageHistory],
        @"strings": strings,
        @"today": @([AppSettings dailyTokenUsage]),
        @"budget": @([AppSettings dailyTokenBudget])
    };
    NSString *css = [NSString stringWithFormat:@"%@\n:root{--ui-font:%@;}\n%@", [Theme webThemeCSS], CMWebFontStack(), CMRoundedFontFaceCSS()];
    html = [html stringByReplacingOccurrencesOfString:@"{{THEME}}" withString:css];
    html = [html stringByReplacingOccurrencesOfString:@"{{DATA}}" withString:[self json:data]];
    [self.webView loadHTMLString:html baseURL:nil];
    [self refreshAccountUsage];
}

// Asks the gateway how much of the key is used, then hands the answer to the page (no reload).
- (void)refreshAccountUsage {
    NSString *key = [KeyStore hasKeyForProvider:AIProviderClaude] ? [KeyStore loadKeyForProvider:AIProviderClaude] : nil;
    if (key.length == 0) return;
    __weak typeof(self) weakSelf = self;
    [NhubUsage fetchWithKey:key completion:^(NSDictionary *result) {
        TokenUsageViewController *me = weakSelf;
        if (!me) return;
        me.accountResult = result;
        [me pushAccountResult];
    }];
}

- (void)pushAccountResult {
    if (!self.accountResult) return;
    NSString *js = [NSString stringWithFormat:@"window.renderAccount&&window.renderAccount(%@);", [self json:self.accountResult]];
    [self.webView evaluateJavaScript:js completionHandler:nil];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    [self pushAccountResult];
}

// The refresh buttons (navigation bar and the one on the key card): all figures are read again, the page is drawn anew.
- (void)refreshTapped {
    [self reload];
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))handler {
    if ([action.request.URL.scheme isEqualToString:@"cmusage"]) {
        handler(WKNavigationActionPolicyCancel);
        dispatch_async(dispatch_get_main_queue(), ^{ [self reload]; });
        return;
    }
    handler(action.navigationType == WKNavigationTypeLinkActivated ? WKNavigationActionPolicyCancel : WKNavigationActionPolicyAllow);
}

@end

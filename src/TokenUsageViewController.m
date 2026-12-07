#import "TokenUsageViewController.h"
#import "AppSettings.h"
#import "Theme.h"
#import "Strings.h"
#import "FontStyle.h"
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

- (void)reload {
    NSString *html = [self resourceText:@"usage" ext:@"html"];
    NSDictionary *strings = @{
        @"day": L(@"usage_day"), @"week": L(@"usage_week"), @"month": L(@"usage_month"), @"year": L(@"usage_year"),
        @"labDay": L(@"usage_lab_day"), @"labWeek": L(@"usage_lab_week"), @"labMonth": L(@"usage_lab_month"), @"labYear": L(@"usage_lab_year"),
        @"input": L(@"usage_input"), @"output": L(@"usage_output"), @"total": L(@"usage_total"),
        @"budget": L(@"usage_budget"), @"vsPrev": L(@"usage_vs_prev"), @"up": L(@"usage_up"), @"down": L(@"usage_down"),
        @"empty": L(@"usage_empty"), @"note": L(@"usage_note"), @"period": L(@"usage_period")
    };
    NSDictionary *data = @{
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

#import <UIKit/UIKit.h>

// A full page (not a popup) with the token usage: period switch, count-up number, change against the previous period and a chart.
@interface TokenUsageViewController : UIViewController
@property (copy, nonatomic) NSString *modelId;                 // the model of the chat the page was opened from (for its limits)
@property (assign, nonatomic) long long conversationTokens;    // estimate for the whole open conversation, 0 = unknown
@end

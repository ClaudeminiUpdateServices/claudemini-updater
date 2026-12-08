#import <Foundation/Foundation.h>
#import "Provider.h"

// Token estimates and the limits of a model.
@interface TokenInfo : NSObject

// A guess for text the provider has not counted yet, by script: plain ASCII about 3.7 characters a token, accented Latin
// (Vietnamese) about 1.2, Chinese / Japanese / Korean about one, other scripts about 2.2, an emoji about 1.5.
// chat.js uses the same numbers for the live count.
+ (long long)estimateTokensForText:(NSString *)text;

// The model's context window (input) and largest answer, in tokens. 0 = unknown. `fromAPI` is YES when the numbers came from the
// provider's own model list, NO when they are the app's built-in figures chosen by the model name.
+ (void)limitsForModel:(NSString *)modelId contextTokens:(long long *)context maxOutput:(long long *)maxOutput fromAPI:(BOOL *)fromAPI;

@end

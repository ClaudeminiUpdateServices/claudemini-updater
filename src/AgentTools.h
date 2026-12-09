#import <UIKit/UIKit.h>

// Agent tools: the AI can work on files in a private workspace, fetch web pages, keep a to-do list, long-term memory and
// reusable skills. The idea and the tool set come from Luros's agent (MIT, OwnGoal Studio and the Luros contributors; see
// CREDITS.md), rebuilt here for a plain iOS app: no root, no daemon, everything stays inside the app's Documents folder.
//
// Protocol (works with every provider, no native tool calling needed): the model writes
//
//   [[[tool: file_read]]] {"path": "notes.txt"} [[[/tool]]]
//
// at the end of its answer. When the answer is complete the app removes the blocks, runs the tools, adds the results as a hidden
// user message and asks the model to go on, until it answers without a tool block (at most 12 rounds in a row).
@interface AgentTools : NSObject

// 0 off (default), 1 ask before writing / deleting, 2 automatic.
+ (NSInteger)mode;
+ (void)setMode:(NSInteger)mode;
+ (NSString *)modeName;

// Added to the system prompt (empty when the mode is off). Lists memory and skills too.
+ (NSString *)instruction;

// Cuts the tool blocks out of `reply`. `calls` gets @{ @"name", @"args" (NSDictionary), @"raw" } per block. The returned text
// has a one-line note where each block was.
+ (NSString *)stripCallsFromReply:(NSString *)reply calls:(NSArray **)calls;

// The text put back in the history for an answer that had tool blocks (the blocks as the model wrote them).
+ (NSString *)historyTextForCalls:(NSArray *)calls cleanedReply:(NSString *)cleaned;

// Runs the calls one after the other (asking first in mode 1) and returns one text with every result.
+ (void)runCalls:(NSArray *)calls
    conversation:(NSString *)conversationId
       presenter:(UIViewController *)presenter
      completion:(void (^)(NSString *results))completion;

+ (NSString *)workspacePath;

@end

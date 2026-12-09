#import <Foundation/Foundation.h>

// Stage 2 of the Luros port: JavaScript plugins (JavaScriptCore), MCP servers (HTTP) and the device tools that only work on a
// jailbroken phone (shell, respring, package list, crash reports). Plain tool blocks, same protocol as AgentTools.
// Ideas and tool names follow Luros (MIT, OwnGoal Studio and the Luros contributors; see CREDITS.md).
@interface AgentExtras : NSObject
// Text for the system prompt (plugins, MCP servers, device tools that exist on this phone).
+ (NSString *)instruction;
// Runs `name` if it is one of ours; returns nil when it is not.
+ (NSString *)execute:(NSString *)name args:(NSDictionary *)args conversation:(NSString *)cid;
// Tools that need the user's OK in "ask" mode.
+ (BOOL)needsApproval:(NSString *)name;
+ (BOOL)isJailbroken;
@end

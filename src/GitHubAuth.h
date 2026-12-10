#import <Foundation/Foundation.h>

// Sign in to GitHub with the OAuth device flow (RFC 8628), as `gh auth login` does and as Luros does (MIT, OwnGoal Studio and the
// Luros contributors; see CREDITS.md): GitHub gives a short code, the user types it at github.com/login/device and approves,
// the app polls until a token comes back. The token lives in the Keychain and is only ever sent to api.github.com.
//
// The client is GitHub CLI's public OAuth app (its id is published and the device flow needs no secret), so GitHub's page asks
// the user to authorize "GitHub CLI". To show a different name, register an OAuth app with the device flow turned on and put
// its client id in `clientID`.
@interface GitHubAuth : NSObject
+ (BOOL)signedIn;
+ (NSString *)login;      // the account name, or nil
+ (NSString *)token;      // never log this
+ (void)signOut;

// Step 1: ask for a code. completion(@{ userCode, verificationURL, deviceCode, expiresIn, interval }, nil) or (nil, message).
+ (void)requestCode:(void (^)(NSDictionary *code, NSString *error))completion;
// Step 2: poll until the user approves. Stops quietly when isCancelled() returns YES. completion(login, nil) or (nil, message).
+ (void)pollForCode:(NSDictionary *)code cancelled:(BOOL (^)(void))isCancelled completion:(void (^)(NSString *login, NSString *error))completion;

// api.github.com only. Returns a text answer (JSON as text, cut at 60000 characters) or "error: ...".
+ (NSString *)apiRequestMethod:(NSString *)method path:(NSString *)path body:(NSString *)body;
@end

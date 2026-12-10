#import "AgentExtras.h"
#import "AgentTools.h"
#import "GitHubAuth.h"
#import <JavaScriptCore/JavaScriptCore.h>
#import <spawn.h>
#import <signal.h>
#import <sys/wait.h>
#import <poll.h>
#import <unistd.h>

extern char **environ;

// The helpers of AgentTools that live in its .m file.
@interface AgentTools (Private)
+ (NSString *)hiddenDir:(NSString *)name;
+ (NSString *)safeName:(NSString *)name;
+ (NSString *)str:(NSDictionary *)a key:(NSString *)key;
+ (NSString *)webFetch:(NSDictionary *)a;
+ (BOOL)isBlockedHost:(NSString *)host;
@end

static NSString *Trim(NSString *s) { return [s ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]; }
static NSString *Cut(NSString *s, NSUInteger n) { return s.length > n ? [[s substringToIndex:n] stringByAppendingString:@"\n[cut]"] : s; }

@implementation AgentExtras

#pragma mark - Jailbreak and shell

+ (NSString *)shellPath {
    for (NSString *p in @[@"/var/jb/bin/sh", @"/var/jb/usr/bin/sh", @"/bin/sh", @"/usr/bin/sh"])
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:p]) return p;
    return nil;
}

+ (BOOL)isJailbroken {
    return [self shellPath] != nil || [[NSFileManager defaultManager] fileExistsAtPath:@"/var/jb"];
}

+ (NSString *)runShell:(NSString *)command timeout:(NSInteger)seconds {
    NSString *sh = [self shellPath];
    if (!sh) return @"error: no shell on this phone (it is not jailbroken, or the shell is out of reach for the app)";
    int fds[2];
    if (pipe(fds) != 0) return @"error: pipe failed";
    posix_spawn_file_actions_t fa;
    posix_spawn_file_actions_init(&fa);
    posix_spawn_file_actions_adddup2(&fa, fds[1], 1);
    posix_spawn_file_actions_adddup2(&fa, fds[1], 2);
    posix_spawn_file_actions_addclose(&fa, fds[0]);
    NSString *work = [AgentTools workspacePath];
    NSString *cmd = [NSString stringWithFormat:@"cd %@ 2>/dev/null; PATH=/var/jb/usr/bin:/var/jb/bin:/var/jb/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:$PATH; %@",
                     [NSString stringWithFormat:@"'%@'", [work stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]], command];
    const char *argv[] = { sh.UTF8String, "-c", cmd.UTF8String, NULL };
    pid_t pid = 0;
    int rc = posix_spawn(&pid, sh.UTF8String, &fa, NULL, (char *const *)argv, environ);
    posix_spawn_file_actions_destroy(&fa);
    close(fds[1]);
    if (rc != 0) { close(fds[0]); return [NSString stringWithFormat:@"error: cannot start the shell (code %d)", rc]; }
    NSMutableData *out = [NSMutableData data];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:MAX(1, MIN(seconds, 120))];
    BOOL timedOut = NO;
    char buf[4096];
    while (1) {
        struct pollfd p = { fds[0], POLLIN, 0 };
        int r = poll(&p, 1, 200);
        if (r > 0) {
            ssize_t n = read(fds[0], buf, sizeof buf);
            if (n <= 0) break;
            if (out.length < 200000) [out appendBytes:buf length:(NSUInteger)n];
        }
        if ([deadline timeIntervalSinceNow] <= 0) { timedOut = YES; kill(pid, SIGKILL); break; }
    }
    close(fds[0]);
    int status = 0;
    waitpid(pid, &status, 0);
    NSString *text = [[NSString alloc] initWithData:out encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:out encoding:NSISOLatin1StringEncoding] ?: @"";
    int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    return [NSString stringWithFormat:@"%@%@[exit %d%@]", Cut(text, 60000), text.length && ![text hasSuffix:@"\n"] ? @"\n" : @"", code, timedOut ? @", timed out" : @""];
}

#pragma mark - Plugins (JavaScriptCore)

+ (NSString *)pluginsDir { return [AgentTools hiddenDir:@".plugins"]; }

+ (NSArray<NSDictionary *> *)listPlugins {
    NSMutableArray *list = [NSMutableArray array];
    NSArray *ids = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self pluginsDir] error:nil];
    for (NSString *pid in [ids sortedArrayUsingSelector:@selector(compare:)]) {
        NSString *dir = [[self pluginsDir] stringByAppendingPathComponent:pid];
        NSData *d = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]];
        id m = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        [list addObject:@{ @"id": pid, @"name": m[@"name"] ?: pid, @"description": m[@"description"] ?: @"", @"enabled": @(![m[@"enabled"] isEqual:@NO]) }];
    }
    return list;
}

+ (NSString *)pluginStoragePath:(NSString *)pid { return [[[self pluginsDir] stringByAppendingPathComponent:pid] stringByAppendingPathComponent:@".storage.json"]; }

// Loads the plugin and returns its context object, registered tools in `tools` (name -> @{ fn, description }).
+ (JSContext *)loadPlugin:(NSString *)pid tools:(NSMutableDictionary *)tools error:(NSString **)error {
    NSString *dir = [[self pluginsDir] stringByAppendingPathComponent:pid];
    NSData *md = [NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"manifest.json"]];
    id manifest = md ? [NSJSONSerialization JSONObjectWithData:md options:0 error:nil] : nil;
    if (![manifest isKindOfClass:[NSDictionary class]]) { if (error) *error = @"no manifest.json"; return nil; }
    if ([manifest[@"enabled"] isEqual:@NO]) { if (error) *error = @"the plugin is disabled"; return nil; }
    NSString *main = [manifest[@"main"] isKindOfClass:[NSString class]] ? manifest[@"main"] : @"backend.js";
    NSString *code = [NSString stringWithContentsOfFile:[dir stringByAppendingPathComponent:main.lastPathComponent] encoding:NSUTF8StringEncoding error:nil];
    if (!code) { if (error) *error = @"cannot read the plugin script"; return nil; }

    JSContext *js = [[JSContext alloc] init];
    __block NSString *jsError = nil;
    js.exceptionHandler = ^(JSContext *c, JSValue *e) { jsError = [e toString]; c.exception = nil; };
    NSMutableString *logBuf = [NSMutableString string];
    js[@"__log"] = ^(NSString *m) { if (logBuf.length < 20000) [logBuf appendFormat:@"%@\n", m ?: @""]; };
    js[@"__fetch"] = ^NSString *(NSString *url) { return [AgentTools webFetch:@{ @"url": url ?: @"" }]; };
    js[@"__storeGet"] = ^NSString *(NSString *key) {
        NSData *d = [NSData dataWithContentsOfFile:[self pluginStoragePath:pid]];
        NSDictionary *m = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
        id v = [m isKindOfClass:[NSDictionary class]] ? m[key] : nil;
        return [v isKindOfClass:[NSString class]] ? v : nil;
    };
    js[@"__storeSet"] = ^(NSString *key, NSString *value) {
        NSData *d = [NSData dataWithContentsOfFile:[self pluginStoragePath:pid]];
        NSMutableDictionary *m = [([NSJSONSerialization JSONObjectWithData:d ?: [NSData data] options:NSJSONReadingMutableContainers error:nil] ?: @{}) mutableCopy];
        if (![m isKindOfClass:[NSMutableDictionary class]]) m = [NSMutableDictionary dictionary];
        if (key.length && value.length < 100000) m[key] = value ?: @"";
        [[NSJSONSerialization dataWithJSONObject:m options:0 error:nil] writeToFile:[self pluginStoragePath:pid] atomically:YES];
    };
    [js evaluateScript:
        @"var console={log:function(){__log(Array.prototype.join.call(arguments,' '))}};"
        @"var __tools={};"
        @"var ctx={id:'',log:function(m){__log(String(m))},"
        @"fetch:function(u){return __fetch(String(u))},"
        @"storage:{get:function(k){var v=__storeGet(String(k));return v===null||v===undefined?null:JSON.parse(v)},set:function(k,v){__storeSet(String(k),JSON.stringify(v))}},"
        @"tools:{register:function(n,d,f){__tools[String(n)]={description:String(d||''),fn:f}}}};"
        @"var module={exports:{}};var exports=module.exports;"];
    js[@"__pid"] = pid;
    [js evaluateScript:@"ctx.id=__pid;"];
    [js evaluateScript:code];
    if (jsError) { if (error) *error = [@"plugin script error: " stringByAppendingString:jsError]; return nil; }
    [js evaluateScript:@"if(typeof module.exports==='function'){module.exports(ctx)}else if(module.exports&&typeof module.exports.activate==='function'){module.exports.activate(ctx)}"];
    if (jsError) { if (error) *error = [@"plugin activate error: " stringByAppendingString:jsError]; return nil; }
    JSValue *reg = js[@"__tools"];
    for (id key in [[js evaluateScript:@"Object.keys(__tools)"] toArray]) {
        NSString *name = [key description];
        JSValue *t = reg[name];
        [tools setObject:@{ @"description": [t[@"description"] toString] ?: @"", @"value": t } forKey:name];
    }
    return js;
}

+ (NSString *)pluginCall:(NSDictionary *)a {
    NSString *pid = [AgentTools safeName:[AgentTools str:a key:@"plugin"]];
    NSString *toolName = [AgentTools str:a key:@"tool"];
    if (pid.length == 0) return @"error: 'plugin' is required";
    NSString *err = nil;
    NSMutableDictionary *tools = [NSMutableDictionary dictionary];
    __block NSString *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    id args = [a[@"args"] isKindOfClass:[NSDictionary class]] ? a[@"args"] : @{};
    dispatch_queue_t q = dispatch_queue_create("claudemini.plugin", DISPATCH_QUEUE_SERIAL);
    dispatch_async(q, ^{
        NSString *loadErr = nil;
        JSContext *js = [self loadPlugin:pid tools:tools error:&loadErr];
        if (!js) { result = [@"error: " stringByAppendingString:loadErr ?: @"cannot load the plugin"]; dispatch_semaphore_signal(sem); return; }
        if (toolName.length == 0) {
            NSMutableString *s = [NSMutableString stringWithFormat:@"plugin '%@' tools:\n", pid];
            for (NSString *n in tools) [s appendFormat:@"- %@: %@\n", n, tools[n][@"description"]];
            result = tools.count ? s : @"(the plugin registers no tools)";
            dispatch_semaphore_signal(sem);
            return;
        }
        NSDictionary *entry = tools[toolName];
        if (!entry) { result = [NSString stringWithFormat:@"error: plugin '%@' has no tool '%@'", pid, toolName]; dispatch_semaphore_signal(sem); return; }
        __block NSString *jsErr = nil;
        js.exceptionHandler = ^(JSContext *c, JSValue *e) { jsErr = [e toString]; c.exception = nil; };
        JSValue *toolValue = entry[@"value"];
        JSValue *ret = [toolValue[@"fn"] callWithArguments:@[args]];
        if (jsErr) { result = [@"error: " stringByAppendingString:jsErr]; }
        else if (!ret || ret.isUndefined || ret.isNull) result = @"ok";
        else if (ret.isString) result = [ret toString];
        else {
            js[@"__ret"] = ret;
            result = [[js evaluateScript:@"JSON.stringify(__ret)"] toString] ?: [ret toString];
        }
        dispatch_semaphore_signal(sem);
    });
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) != 0) err = @"error: the plugin did not finish in 20 seconds";
    return err ?: Cut(result ?: @"error: no result", 60000);
}

+ (NSString *)pluginSave:(NSDictionary *)a {
    NSString *pid = [AgentTools safeName:[AgentTools str:a key:@"id"]];
    NSString *code = [AgentTools str:a key:@"code"];
    if (pid.length == 0 || code.length == 0) return @"error: 'id' and 'code' are required";
    if (code.length > 200000) return @"error: the code is longer than 200000 characters";
    NSString *dir = [[self pluginsDir] stringByAppendingPathComponent:pid];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *manifest = @{ @"schemaVersion": @1, @"id": pid, @"name": [AgentTools str:a key:@"name"].length ? [AgentTools str:a key:@"name"] : pid,
                                @"description": [AgentTools str:a key:@"description"], @"main": @"backend.js", @"enabled": @YES };
    [[NSJSONSerialization dataWithJSONObject:manifest options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[dir stringByAppendingPathComponent:@"manifest.json"] atomically:YES];
    [code writeToFile:[dir stringByAppendingPathComponent:@"backend.js"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    NSMutableDictionary *tools = [NSMutableDictionary dictionary];
    NSString *err = nil;
    [self loadPlugin:pid tools:tools error:&err];
    return err ? [NSString stringWithFormat:@"saved, but it does not load: %@", err] : [NSString stringWithFormat:@"ok: saved plugin '%@' (%lu tool(s) registered)", pid, (unsigned long)tools.count];
}

+ (NSString *)pluginRemove:(NSDictionary *)a {
    NSString *pid = [AgentTools safeName:[AgentTools str:a key:@"id"]];
    if (pid.length == 0) return @"error: 'id' is required";
    NSString *dir = [[self pluginsDir] stringByAppendingPathComponent:pid];
    return [[NSFileManager defaultManager] removeItemAtPath:dir error:nil] ? [NSString stringWithFormat:@"ok: removed plugin '%@'", pid] : @"error: no such plugin";
}

#pragma mark - MCP (streamable HTTP)

+ (NSString *)mcpFile { return [[AgentTools hiddenDir:@".mcp"] stringByAppendingPathComponent:@"servers.json"]; }
+ (NSMutableDictionary *)mcpServers {
    NSData *d = [NSData dataWithContentsOfFile:[self mcpFile]];
    id o = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [o isKindOfClass:[NSDictionary class]] ? [o mutableCopy] : [NSMutableDictionary dictionary];
}

// One JSON-RPC request. Returns the parsed "result" or sets *error.
+ (id)mcpRequest:(NSDictionary *)server method:(NSString *)method params:(NSDictionary *)params sessionID:(NSString **)session notify:(BOOL)notify error:(NSString **)error {
    NSURL *url = [NSURL URLWithString:server[@"url"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:40];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"application/json, text/event-stream" forHTTPHeaderField:@"Accept"];
    if (session && *session) [req setValue:*session forHTTPHeaderField:@"Mcp-Session-Id"];
    NSDictionary *headers = [server[@"headers"] isKindOfClass:[NSDictionary class]] ? server[@"headers"] : @{};
    for (NSString *k in headers) if ([headers[k] isKindOfClass:[NSString class]]) [req setValue:headers[k] forHTTPHeaderField:k];
    NSMutableDictionary *msg = [@{ @"jsonrpc": @"2.0", @"method": method, @"params": params ?: @{} } mutableCopy];
    if (!notify) msg[@"id"] = @1;
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:msg options:0 error:nil];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil; __block NSHTTPURLResponse *resp = nil; __block NSError *ne = nil;
    NSURLSessionDataTask *t = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d; resp = [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil; ne = e; dispatch_semaphore_signal(sem);
    }];
    [t resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_SEC)) != 0) { [t cancel]; if (error) *error = @"timed out"; return nil; }
    if (ne) { if (error) *error = ne.localizedDescription; return nil; }
    if (resp.statusCode >= 400) { if (error) *error = [NSString stringWithFormat:@"HTTP %ld", (long)resp.statusCode]; return nil; }
    NSString *sid = resp.allHeaderFields[@"Mcp-Session-Id"] ?: resp.allHeaderFields[@"mcp-session-id"];
    if (sid && session) *session = sid;
    if (notify) return @{};
    NSString *text = [[NSString alloc] initWithData:body ?: [NSData data] encoding:NSUTF8StringEncoding] ?: @"";
    NSData *json = nil;
    if ([[resp.allHeaderFields[@"Content-Type"] description].lowercaseString containsString:@"event-stream"]) {
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            if (![line hasPrefix:@"data:"]) continue;
            NSData *cand = [Trim([line substringFromIndex:5]) dataUsingEncoding:NSUTF8StringEncoding];
            id o = [NSJSONSerialization JSONObjectWithData:cand options:0 error:nil];
            if ([o isKindOfClass:[NSDictionary class]] && (o[@"result"] || o[@"error"])) { json = cand; break; }
        }
    } else json = body;
    id o = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
    if (![o isKindOfClass:[NSDictionary class]]) { if (error) *error = @"the server sent no JSON-RPC answer"; return nil; }
    if (o[@"error"]) { if (error) *error = [NSString stringWithFormat:@"%@", o[@"error"][@"message"] ?: o[@"error"]]; return nil; }
    return o[@"result"] ?: @{};
}

+ (NSString *)mcpSession:(NSDictionary *)server error:(NSString **)error {
    NSString *session = nil;
    id r = [self mcpRequest:server method:@"initialize" params:@{ @"protocolVersion": @"2025-03-26", @"capabilities": @{}, @"clientInfo": @{ @"name": @"ClaudeMini", @"version": @"0.8" } } sessionID:&session notify:NO error:error];
    if (!r) return nil;
    [self mcpRequest:server method:@"notifications/initialized" params:nil sessionID:&session notify:YES error:nil];
    return session ?: @"";
}

+ (NSString *)mcpAdd:(NSDictionary *)a {
    NSString *name = [AgentTools safeName:[AgentTools str:a key:@"name"]];
    NSString *url = Trim([AgentTools str:a key:@"url"]);
    NSURL *u = [NSURL URLWithString:url];
    if (name.length == 0 || ![@[@"http", @"https"] containsObject:u.scheme.lowercaseString]) return @"error: 'name' and an http(s) 'url' are required";
    NSMutableDictionary *all = [self mcpServers];
    NSMutableDictionary *entry = [@{ @"url": url } mutableCopy];
    if ([a[@"headers"] isKindOfClass:[NSDictionary class]]) entry[@"headers"] = a[@"headers"];
    all[name] = entry;
    [[NSJSONSerialization dataWithJSONObject:all options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[self mcpFile] atomically:YES];
    return [NSString stringWithFormat:@"ok: saved MCP server '%@'", name];
}
+ (NSString *)mcpRemove:(NSDictionary *)a {
    NSString *name = [AgentTools safeName:[AgentTools str:a key:@"name"]];
    NSMutableDictionary *all = [self mcpServers];
    if (!all[name]) return @"error: no such server";
    [all removeObjectForKey:name];
    [[NSJSONSerialization dataWithJSONObject:all options:NSJSONWritingPrettyPrinted error:nil] writeToFile:[self mcpFile] atomically:YES];
    return @"ok: removed";
}
+ (NSString *)mcpList {
    NSDictionary *all = [self mcpServers];
    if (all.count == 0) return @"(no MCP servers; add one with mcp_add)";
    NSMutableString *s = [NSMutableString string];
    for (NSString *k in [all.allKeys sortedArrayUsingSelector:@selector(compare:)]) [s appendFormat:@"- %@: %@\n", k, all[k][@"url"]];
    return s;
}
+ (NSString *)mcpTools:(NSDictionary *)a {
    NSString *name = [AgentTools safeName:[AgentTools str:a key:@"server"]];
    NSDictionary *server = [self mcpServers][name];
    if (!server) return @"error: no such server";
    NSString *err = nil;
    NSString *session = [self mcpSession:server error:&err];
    if (!session) return [@"error: " stringByAppendingString:err ?: @"cannot connect"];
    id r = [self mcpRequest:server method:@"tools/list" params:nil sessionID:&session notify:NO error:&err];
    if (!r) return [@"error: " stringByAppendingString:err ?: @"tools/list failed"];
    NSMutableString *s = [NSMutableString string];
    for (NSDictionary *t in r[@"tools"]) {
        NSData *schema = [NSJSONSerialization dataWithJSONObject:t[@"inputSchema"] ?: @{} options:0 error:nil];
        [s appendFormat:@"- %@: %@\n  input: %@\n", t[@"name"], t[@"description"] ?: @"", [[NSString alloc] initWithData:schema encoding:NSUTF8StringEncoding]];
    }
    return s.length ? Cut(s, 60000) : @"(the server has no tools)";
}
+ (NSString *)mcpCall:(NSDictionary *)a {
    NSString *name = [AgentTools safeName:[AgentTools str:a key:@"server"]];
    NSString *tool = [AgentTools str:a key:@"tool"];
    NSDictionary *server = [self mcpServers][name];
    if (!server || tool.length == 0) return @"error: 'server' (saved) and 'tool' are required";
    NSString *err = nil;
    NSString *session = [self mcpSession:server error:&err];
    if (!session) return [@"error: " stringByAppendingString:err ?: @"cannot connect"];
    id r = [self mcpRequest:server method:@"tools/call" params:@{ @"name": tool, @"arguments": [a[@"args"] isKindOfClass:[NSDictionary class]] ? a[@"args"] : @{} } sessionID:&session notify:NO error:&err];
    if (!r) return [@"error: " stringByAppendingString:err ?: @"tools/call failed"];
    NSMutableString *s = [NSMutableString string];
    for (NSDictionary *c in r[@"content"]) {
        if ([c[@"type"] isEqualToString:@"text"]) [s appendFormat:@"%@\n", c[@"text"]];
        else [s appendFormat:@"[%@ content not shown]\n", c[@"type"] ?: @"other"];
    }
    if ([r[@"isError"] boolValue]) [s insertString:@"error from the tool:\n" atIndex:0];
    return s.length ? Cut(s, 60000) : @"ok";
}

#pragma mark - Device tools

+ (NSString *)crashList {
    NSMutableString *s = [NSMutableString string];
    for (NSString *dir in @[@"/var/mobile/Library/Logs/CrashReporter", @"/var/jb/var/mobile/Library/Logs/CrashReporter"]) {
        NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *f in [files sortedArrayUsingSelector:@selector(compare:)])
            if ([f hasSuffix:@".ips"] || [f hasSuffix:@".crash"]) [s appendFormat:@"%@/%@\n", dir, f];
    }
    return s.length ? s : @"(no crash report readable from the app)";
}
+ (NSString *)crashRead:(NSDictionary *)a {
    NSString *p = [AgentTools str:a key:@"path"];
    if (![p containsString:@"/Logs/CrashReporter/"] || [p containsString:@".."]) return @"error: only files from CrashReporter can be read";
    NSString *t = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
    return t ? Cut(t, 60000) : @"error: cannot read this report";
}

#pragma mark - Dispatch

+ (BOOL)needsApproval:(NSString *)name {
    return [@[@"shell_run", @"device_respring", @"plugin_save", @"plugin_remove", @"plugin_call", @"mcp_add", @"mcp_remove", @"mcp_call", @"github_write"] containsObject:name];
}

+ (NSString *)instruction {
    NSMutableString *s = [NSMutableString stringWithString:
        @"\n[PLUGINS AND MCP] More tools, same block format:\n"
        @"- plugin_save {\"id\", \"name\", \"description\", \"code\"}: write a JavaScript plugin. The code is CommonJS: module.exports = { activate: function(ctx) { ctx.tools.register('name', 'what it does', function(args) { return result; }); } }. "
        @"ctx also has ctx.log(text), ctx.fetch(url) (returns the page text), ctx.storage.get(key) / set(key, value). It runs in a sandbox with no file or device access.\n"
        @"- plugin_call {\"plugin\", \"tool\"?, \"args\"?}: run a plugin tool (leave 'tool' out to list its tools). plugin_list {}, plugin_remove {\"id\"}.\n"
        @"- mcp_add {\"name\", \"url\", \"headers\"?}: save an MCP server (streamable HTTP). mcp_list {}, mcp_tools {\"server\"}, mcp_call {\"server\", \"tool\", \"args\"}, mcp_remove {\"name\"}.\n"];
    NSArray *plugins = [self listPlugins];
    if (plugins.count) {
        [s appendString:@"Installed plugins:\n"];
        for (NSDictionary *p in plugins) [s appendFormat:@"- %@: %@\n", p[@"id"], p[@"description"]];
    }
    NSDictionary *servers = [self mcpServers];
    if (servers.count) [s appendFormat:@"Saved MCP servers: %@\n", [[servers.allKeys sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]];
    if ([GitHubAuth signedIn]) {
        [s appendFormat:@"\n[GITHUB] Signed in to GitHub as %@. github_get {\"path\"} reads from the REST API (for example /user/repos, /repos/OWNER/REPO/contents/PATH, /repos/OWNER/REPO/issues). "
         @"github_write {\"method\": \"POST|PUT|PATCH|DELETE\", \"path\", \"body\": \"JSON text\"} changes something (create an issue, put a file, open a pull request) and needs the user's OK. "
         @"Contents are base64 in the API. Only api.github.com is reachable.\n", [GitHubAuth login] ?: @"?"];
    }
    if ([self isJailbroken]) {
        [s appendString:@"\n[DEVICE TOOLS] This phone is jailbroken. shell_run {\"command\", \"timeout\"?} runs a shell command (working folder: the workspace; output and exit code come back). "
         @"device_respring {} restarts SpringBoard. package_list {} lists installed packages. crash_list {} and crash_read {\"path\"} show crash reports. "
         @"Be careful with commands that change the system; explain first what you are about to do.\n"];
    }
    return s;
}

+ (NSString *)execute:(NSString *)name args:(NSDictionary *)args conversation:(NSString *)cid {
    if ([name isEqualToString:@"plugin_save"]) return [self pluginSave:args];
    if ([name isEqualToString:@"plugin_call"]) return [self pluginCall:args];
    if ([name isEqualToString:@"plugin_remove"]) return [self pluginRemove:args];
    if ([name isEqualToString:@"plugin_list"]) {
        NSArray *l = [self listPlugins];
        if (!l.count) return @"(no plugins)";
        NSMutableString *s = [NSMutableString string];
        for (NSDictionary *p in l) [s appendFormat:@"- %@ (%@): %@\n", p[@"id"], p[@"name"], p[@"description"]];
        return s;
    }
    if ([name isEqualToString:@"mcp_add"]) return [self mcpAdd:args];
    if ([name isEqualToString:@"mcp_remove"]) return [self mcpRemove:args];
    if ([name isEqualToString:@"mcp_list"]) return [self mcpList];
    if ([name isEqualToString:@"mcp_tools"]) return [self mcpTools:args];
    if ([name isEqualToString:@"mcp_call"]) return [self mcpCall:args];
    if ([name isEqualToString:@"github_get"]) return [GitHubAuth apiRequestMethod:@"GET" path:[AgentTools str:args key:@"path"] body:nil];
    if ([name isEqualToString:@"github_write"]) return [GitHubAuth apiRequestMethod:[AgentTools str:args key:@"method"] path:[AgentTools str:args key:@"path"] body:[AgentTools str:args key:@"body"]];
    if ([name isEqualToString:@"shell_run"]) {
        NSString *cmd = [AgentTools str:args key:@"command"];
        if (cmd.length == 0) return @"error: 'command' is empty";
        return [self runShell:cmd timeout:args[@"timeout"] ? [args[@"timeout"] integerValue] : 30];
    }
    if ([name isEqualToString:@"device_respring"]) return [self runShell:@"killall -9 SpringBoard" timeout:10];
    if ([name isEqualToString:@"package_list"]) return [self runShell:@"dpkg-query -W -f='${Package} ${Version}\\n' 2>&1 | head -400" timeout:20];
    if ([name isEqualToString:@"crash_list"]) return [self crashList];
    if ([name isEqualToString:@"crash_read"]) return [self crashRead:args];
    return nil;
}

@end

#import "AgentTools.h"
#import "ChoicePopupViewController.h"
#import "AgentExtras.h"
#import "ArchiveReader.h"
#import "Strings.h"

static NSString *const kModeKey = @"agentToolsMode";
static const NSUInteger kMaxReadChars = 60000;
static const NSUInteger kMaxResultChars = 80000;
static const NSUInteger kMaxFetchBytes = 1500000;
static const NSUInteger kMaxFileBytes = 8000000;

static NSString *Trim(NSString *s) { return [s ?: @"" stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]; }

@implementation AgentTools

#pragma mark - Settings

+ (NSInteger)mode {
    NSInteger m = [[NSUserDefaults standardUserDefaults] integerForKey:kModeKey];
    return (m == 1 || m == 2) ? m : 0;
}
+ (void)setMode:(NSInteger)mode {
    if (mode != 1 && mode != 2) mode = 0;
    [[NSUserDefaults standardUserDefaults] setInteger:mode forKey:kModeKey];
}
+ (NSString *)modeName {
    switch ([self mode]) {
        case 1: return L(@"agent_tools_ask");
        case 2: return L(@"agent_tools_auto");
        default: return L(@"agent_tools_off");
    }
}

#pragma mark - Workspace

+ (NSString *)workspacePath {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSString *path = [docs stringByAppendingPathComponent:@"ClaudeMiniWork"];
    [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    return path;
}

+ (NSString *)hiddenDir:(NSString *)name {
    NSString *path = [[self workspacePath] stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil];
    return path;
}

// A path the model gave, resolved inside the workspace. Returns nil (and sets *error) when it would leave the workspace.
+ (NSString *)resolve:(NSString *)relative error:(NSString **)error {
    NSString *root = [[self workspacePath] stringByResolvingSymlinksInPath];
    NSString *rel = Trim(relative);
    if (rel.length == 0 || [rel isEqualToString:@"."] || [rel isEqualToString:@"/"]) return root;
    while ([rel hasPrefix:@"/"]) rel = [rel substringFromIndex:1];
    NSString *full = [[root stringByAppendingPathComponent:rel] stringByStandardizingPath];
    full = [full stringByResolvingSymlinksInPath];
    if (![full isEqualToString:root] && ![full hasPrefix:[root stringByAppendingString:@"/"]]) {
        if (error) *error = @"path is outside the workspace";
        return nil;
    }
    return full;
}

+ (BOOL)isHiddenPath:(NSString *)full {
    NSString *root = [[self workspacePath] stringByResolvingSymlinksInPath];
    if (![full hasPrefix:root]) return YES;
    NSString *rest = [full substringFromIndex:root.length];
    for (NSString *part in [rest componentsSeparatedByString:@"/"]) if ([part hasPrefix:@"."]) return YES;
    return NO;
}

+ (NSString *)relativeTo:(NSString *)full {
    NSString *root = [[self workspacePath] stringByResolvingSymlinksInPath];
    if ([full isEqualToString:root]) return @".";
    if ([full hasPrefix:[root stringByAppendingString:@"/"]]) return [full substringFromIndex:root.length + 1];
    return full;
}

#pragma mark - Memory and skills (kept as small files)

+ (NSString *)memoryFile { return [[self hiddenDir:@".memory"] stringByAppendingPathComponent:@"memory.json"]; }

+ (NSMutableDictionary *)loadMemory {
    NSData *data = [NSData dataWithContentsOfFile:[self memoryFile]];
    id obj = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [obj isKindOfClass:[NSDictionary class]] ? [obj mutableCopy] : [NSMutableDictionary dictionary];
}
+ (void)saveMemory:(NSDictionary *)memory {
    NSData *data = [NSJSONSerialization dataWithJSONObject:memory options:NSJSONWritingPrettyPrinted error:nil];
    if (data) [data writeToFile:[self memoryFile] atomically:YES];
}

+ (NSString *)skillsDir { return [self hiddenDir:@".skills"]; }

+ (NSString *)safeName:(NSString *)name {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < name.length && out.length < 48; i++) {
        unichar c = [name characterAtIndex:i];
        if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')) [out appendFormat:@"%C", c];
        else if (c >= 'A' && c <= 'Z') [out appendFormat:@"%C", (unichar)(c + 32)];
        else if (out.length > 0 && ![out hasSuffix:@"-"]) [out appendString:@"-"];
    }
    while ([out hasSuffix:@"-"]) [out deleteCharactersInRange:NSMakeRange(out.length - 1, 1)];
    return out;
}

+ (NSArray<NSDictionary *> *)listSkills {
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:[self skillsDir] error:nil];
    NSMutableArray *skills = [NSMutableArray array];
    for (NSString *file in [files sortedArrayUsingSelector:@selector(compare:)]) {
        if (![file.pathExtension isEqualToString:@"md"]) continue;
        NSString *text = [NSString stringWithContentsOfFile:[[self skillsDir] stringByAppendingPathComponent:file] encoding:NSUTF8StringEncoding error:nil] ?: @"";
        NSString *desc = @"";
        if ([text hasPrefix:@"description:"]) {
            NSRange nl = [text rangeOfString:@"\n"];
            desc = Trim([text substringWithRange:NSMakeRange(12, (nl.location == NSNotFound ? text.length : nl.location) - 12)]);
        }
        [skills addObject:@{ @"name": file.stringByDeletingPathExtension, @"description": desc }];
    }
    return skills;
}

#pragma mark - Prompt

+ (NSString *)instruction {
    if ([self mode] == 0) return @"";
    NSMutableString *s = [NSMutableString stringWithString:
        @"\n\n[AGENT TOOLS] You can work with tools. To call one, end your answer with a block exactly like this (one block per call, "
        @"valid JSON inside, nothing after the last block):\n"
        @"[[[tool: file_read]]]\n{\"path\": \"notes.txt\"}\n[[[/tool]]]\n"
        @"The app runs it and sends you the result as the next message, then you continue. When the task is done, answer normally "
        @"without a block. Use a tool only when it is needed; never invent a result, and never claim a file was changed unless the result says so. "
        @"Paths are relative to the private workspace (the ClaudeMiniWork folder of this app); nothing outside it is reachable.\n"
        @"Tools:\n"
        @"- file_list {\"path\": \".\"}: list a folder.\n"
        @"- file_read {\"path\", \"offset\"?, \"limit\"?}: read text (offset / limit count characters).\n"
        @"- file_write {\"path\", \"content\"}: create or replace a file (folders are created).\n"
        @"- file_edit {\"path\", \"old\", \"new\", \"all\"?}: replace an exact text once (or all); fails if the text is missing or not unique.\n"
        @"- file_delete {\"path\"}: delete a file or an empty folder.\n"
        @"- file_find {\"pattern\", \"path\"?}: find files whose name contains the pattern (* and ? allowed).\n"
        @"- file_grep {\"pattern\", \"path\"?, \"ignore_case\"?}: regular-expression search in text files.\n"
        @"- archive_list {\"path\", \"filter\"?, \"offset\"?}: list a ZIP / 7z / TAR / TGZ / TBZ / TXZ / GZ / BZ2 / XZ / deb archive in the workspace (attachments are kept in inbox/). RAR cannot be opened.\n"
        @"- archive_read {\"path\", \"entry\", \"offset\"?, \"limit\"?}: read one file inside an archive as text. archive_extract {\"path\", \"to\"?, \"entry\"?}: unpack the archive (or one file / folder of it) into the workspace, then use file_read / file_list on the result.\n"
        @"- web_fetch {\"url\"}: download a web page or text file and return its text (http / https only).\n"
        @"- todo_write {\"todos\": [{\"content\", \"status\": \"pending|in_progress|completed\"}]}: replace the to-do list of this chat; todo_list shows it.\n"
        @"- memory_save {\"name\", \"text\"}, memory_list {}, memory_delete {\"name\"}: long-term memory that is kept between chats.\n"
        @"- skill_save {\"name\", \"description\", \"body\"}, skill_list {}, skill_read {\"name\"}, skill_remove {\"name\"}: reusable instructions you write for yourself.\n"];
    [s appendString:[AgentExtras instruction]];
    NSDictionary *memory = [self loadMemory];
    if (memory.count > 0) {
        [s appendString:@"\n[MEMORY] Saved by earlier chats (use it, update it with memory_save):\n"];
        NSUInteger used = 0;
        for (NSString *key in [memory.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
            NSString *line = [NSString stringWithFormat:@"- %@: %@\n", key, memory[key]];
            if (used + line.length > 4000) break;
            used += line.length;
            [s appendString:line];
        }
    }
    NSArray *skills = [self listSkills];
    if (skills.count > 0) {
        [s appendString:@"\n[SKILLS] Read one with skill_read before using it:\n"];
        for (NSDictionary *k in skills) [s appendFormat:@"- %@: %@\n", k[@"name"], k[@"description"]];
    }
    return s;
}

#pragma mark - Parsing

+ (NSString *)stripCallsFromReply:(NSString *)reply calls:(NSArray **)callsOut {
    NSMutableArray *calls = [NSMutableArray array];
    if (callsOut) *callsOut = calls;
    if ([self mode] == 0 || reply.length == 0 || [reply rangeOfString:@"[[[tool"].location == NSNotFound) return reply;
    NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:@"\\[\\[\\[tool\\s*:\\s*([A-Za-z_]+)\\s*\\]\\]\\]([\\s\\S]*?)\\[\\[\\[/tool\\]\\]\\]"
                                                                        options:NSRegularExpressionCaseInsensitive error:nil];
    NSArray *matches = [rx matchesInString:reply options:0 range:NSMakeRange(0, reply.length)];
    if (matches.count == 0) return reply;
    NSMutableString *clean = [NSMutableString string];
    NSUInteger cursor = 0;
    for (NSTextCheckingResult *m in matches) {
        [clean appendString:[reply substringWithRange:NSMakeRange(cursor, m.range.location - cursor)]];
        cursor = NSMaxRange(m.range);
        NSString *name = [reply substringWithRange:[m rangeAtIndex:1]].lowercaseString;
        NSString *body = Trim([reply substringWithRange:[m rangeAtIndex:2]]);
        if ([body hasPrefix:@"```"]) {   // a fenced body
            NSRange nl = [body rangeOfString:@"\n"];
            body = nl.location == NSNotFound ? @"" : [body substringFromIndex:nl.location + 1];
            if ([body hasSuffix:@"```"]) body = [body substringToIndex:body.length - 3];
            body = Trim(body);
        }
        id args = body.length ? [NSJSONSerialization JSONObjectWithData:[body dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil] : @{};
        BOOL ok = [args isKindOfClass:[NSDictionary class]];
        if (calls.count < 12) {
            [calls addObject:@{ @"name": name, @"args": ok ? args : @{}, @"valid": @(ok), @"raw": [reply substringWithRange:m.range] }];
            NSString *hint = @"";
            if (ok) {
                NSString *target = args[@"path"] ?: args[@"url"] ?: args[@"name"] ?: args[@"pattern"];
                if ([target isKindOfClass:[NSString class]]) hint = [@" " stringByAppendingString:target];
            }
            [clean appendFormat:@"\n`tool: %@%@`\n", name, hint];
        }
    }
    [clean appendString:[reply substringFromIndex:cursor]];
    return clean;
}

+ (NSString *)historyTextForCalls:(NSArray *)calls cleanedReply:(NSString *)cleaned {
    // The model sees its own blocks again, so it knows what it asked for. The visible text keeps the short notes.
    NSMutableString *s = [NSMutableString string];
    NSString *plain = Trim(cleaned);
    if (plain.length) [s appendString:[plain stringByAppendingString:@"\n"]];
    for (NSDictionary *c in calls) [s appendFormat:@"%@\n", c[@"raw"]];
    return s;
}

#pragma mark - Running

+ (BOOL)needsApproval:(NSString *)name {
    return [@[@"file_write", @"file_edit", @"file_delete", @"archive_extract"] containsObject:name] || [AgentExtras needsApproval:name];
}

+ (NSString *)describeCall:(NSDictionary *)call {
    NSDictionary *a = call[@"args"];
    NSString *path = [a[@"path"] isKindOfClass:[NSString class]] ? a[@"path"] : @"";
    NSMutableString *d = [NSMutableString stringWithFormat:@"%@ %@", call[@"name"], path];
    NSString *content = [a[@"content"] isKindOfClass:[NSString class]] ? a[@"content"] : ([a[@"new"] isKindOfClass:[NSString class]] ? a[@"new"] : nil);
    if (content.length) [d appendFormat:@"\n(%lu characters)", (unsigned long)content.length];
    for (NSString *key in @[@"command", @"url", @"plugin", @"server", @"id", @"name", @"method"]) {
        NSString *v = [a[key] isKindOfClass:[NSString class]] ? a[key] : nil;
        if (v.length) [d appendFormat:@"\n%@: %@", key, v.length > 300 ? [[v substringToIndex:300] stringByAppendingString:@"..."] : v];
    }
    if ([a[@"code"] isKindOfClass:[NSString class]]) [d appendFormat:@"\n(code, %lu characters)", (unsigned long)[a[@"code"] length]];
    return d;
}

+ (void)runCalls:(NSArray *)calls conversation:(NSString *)cid presenter:(UIViewController *)presenter
      completion:(void (^)(NSString *))completion {
    NSMutableString *out = [NSMutableString string];
    [self runIndex:0 calls:calls conversation:cid presenter:presenter output:out completion:completion];
}

+ (void)runIndex:(NSUInteger)i calls:(NSArray *)calls conversation:(NSString *)cid presenter:(UIViewController *)presenter
          output:(NSMutableString *)out completion:(void (^)(NSString *))completion {
    if (i >= calls.count) {
        if (out.length > kMaxResultChars) {
            NSString *cut = [out substringToIndex:kMaxResultChars];
            out = [NSMutableString stringWithFormat:@"%@\n[results cut at %lu characters]", cut, (unsigned long)kMaxResultChars];
        }
        completion(out);
        return;
    }
    NSDictionary *call = calls[i];
    NSString *name = call[@"name"];
    void (^execute)(void) = ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSString *result = [call[@"valid"] boolValue] ? [self execute:name args:call[@"args"] conversation:cid]
                                                           : @"error: the block body is not a valid JSON object";
            dispatch_async(dispatch_get_main_queue(), ^{
                [out appendFormat:@"[tool_result: %@]\n%@\n[/tool_result]\n", name, result];
                [self runIndex:i + 1 calls:calls conversation:cid presenter:presenter output:out completion:completion];
            });
        });
    };
    if ([self mode] == 1 && [self needsApproval:name] && presenter) {
        ChoicePopupViewController *alert = [ChoicePopupViewController alertWithTitle:L(@"agent_ask_title") message:[self describeCall:call]];
        [alert addAction:[ChoiceAction actionWithTitle:L(@"agent_ask_deny") style:UIAlertActionStyleCancel handler:^(id a) {
            [out appendFormat:@"[tool_result: %@]\nerror: the user declined this action\n[/tool_result]\n", name];
            [self runIndex:i + 1 calls:calls conversation:cid presenter:presenter output:out completion:completion];
        }]];
        [alert addAction:[ChoiceAction actionWithTitle:L(@"agent_ask_allow") style:UIAlertActionStyleDefault handler:^(id a) { execute(); }]];
        UIViewController *host = presenter;
        while (host.presentedViewController) host = host.presentedViewController;
        [alert presentFromViewController:host];
        return;
    }
    execute();
}

#pragma mark - Tools

+ (NSString *)execute:(NSString *)name args:(NSDictionary *)args conversation:(NSString *)cid {
    @try {
        if ([name isEqualToString:@"file_list"]) return [self fileList:args];
        if ([name isEqualToString:@"file_read"]) return [self fileRead:args];
        if ([name isEqualToString:@"file_write"]) return [self fileWrite:args];
        if ([name isEqualToString:@"file_edit"]) return [self fileEdit:args];
        if ([name isEqualToString:@"file_delete"]) return [self fileDelete:args];
        if ([name isEqualToString:@"file_find"]) return [self fileFind:args];
        if ([name isEqualToString:@"file_grep"]) return [self fileGrep:args];
        if ([name isEqualToString:@"web_fetch"]) return [self webFetch:args];
        if ([name isEqualToString:@"todo_write"]) return [self todoWrite:args conversation:cid];
        if ([name isEqualToString:@"todo_list"]) return [self todoList:cid];
        if ([name isEqualToString:@"memory_save"]) return [self memorySave:args];
        if ([name isEqualToString:@"memory_list"]) return [self memoryList];
        if ([name isEqualToString:@"memory_delete"]) return [self memoryDelete:args];
        if ([name isEqualToString:@"skill_save"]) return [self skillSave:args];
        if ([name isEqualToString:@"skill_list"]) return [self skillList];
        if ([name isEqualToString:@"skill_read"]) return [self skillRead:args];
        if ([name isEqualToString:@"skill_remove"]) return [self skillRemove:args];
        if ([name isEqualToString:@"archive_list"]) return [ArchiveReader toolList:args];
        if ([name isEqualToString:@"archive_read"]) return [ArchiveReader toolRead:args];
        if ([name isEqualToString:@"archive_extract"]) return [ArchiveReader toolExtract:args];
        NSString *extra = [AgentExtras execute:name args:args conversation:cid];
        if (extra) return extra;
        return [NSString stringWithFormat:@"error: unknown tool '%@'", name];
    } @catch (NSException *e) {
        return [NSString stringWithFormat:@"error: %@", e.reason ?: @"the tool failed"];
    }
}

+ (NSString *)str:(NSDictionary *)a key:(NSString *)key {
    id v = a[key];
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return @"";
}

+ (NSString *)fileList:(NSDictionary *)a {
    NSString *err = nil;
    NSString *dir = [self resolve:[self str:a key:@"path"] error:&err];
    if (!dir) return [@"error: " stringByAppendingString:err];
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    if (!names) return @"error: not a folder";
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@:\n", [self relativeTo:dir]];
    NSUInteger shown = 0;
    for (NSString *n in [names sortedArrayUsingSelector:@selector(compare:)]) {
        if ([n hasPrefix:@"."]) continue;
        BOOL isDir = NO;
        NSString *full = [dir stringByAppendingPathComponent:n];
        [[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&isDir];
        unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:full error:nil] fileSize];
        [s appendFormat:isDir ? @"  %@/\n" : @"  %@  (%llu bytes)\n", n, size];
        if (++shown >= 500) { [s appendString:@"  ... (more not shown)\n"]; break; }
    }
    if (shown == 0) [s appendString:@"  (empty)\n"];
    return s;
}

+ (NSString *)fileRead:(NSDictionary *)a {
    NSString *err = nil;
    NSString *file = [self resolve:[self str:a key:@"path"] error:&err];
    if (!file) return [@"error: " stringByAppendingString:err];
    NSData *data = [NSData dataWithContentsOfFile:file options:NSDataReadingMappedIfSafe error:nil];
    if (!data) return @"error: cannot read this file";
    if (data.length > kMaxFileBytes) return @"error: the file is larger than 8 MB";
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return @"error: the file is not UTF-8 text";
    NSUInteger offset = (NSUInteger)MAX(0, [a[@"offset"] integerValue]);
    NSUInteger limit = a[@"limit"] ? (NSUInteger)MAX(1, [a[@"limit"] integerValue]) : kMaxReadChars;
    limit = MIN(limit, kMaxReadChars);
    if (offset >= text.length) return offset == 0 ? @"(empty file)" : @"error: offset is past the end of the file";
    NSUInteger len = MIN(limit, text.length - offset);
    NSString *slice = [text substringWithRange:NSMakeRange(offset, len)];
    if (offset + len < text.length)
        return [NSString stringWithFormat:@"%@\n[characters %lu-%lu of %lu; read on with offset %lu]", slice, (unsigned long)offset, (unsigned long)(offset + len), (unsigned long)text.length, (unsigned long)(offset + len)];
    return slice;
}

+ (NSString *)fileWrite:(NSDictionary *)a {
    NSString *err = nil;
    NSString *file = [self resolve:[self str:a key:@"path"] error:&err];
    if (!file) return [@"error: " stringByAppendingString:err];
    if ([self isHiddenPath:file]) return @"error: this path is reserved";
    if ([[self relativeTo:file] isEqualToString:@"."]) return @"error: give a file path";
    NSString *content = [self str:a key:@"content"];
    NSData *data = [content dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length > kMaxFileBytes) return @"error: content larger than 8 MB";
    [[NSFileManager defaultManager] createDirectoryAtPath:file.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSError *wErr = nil;
    if (![data writeToFile:file options:NSDataWritingAtomic error:&wErr]) return [@"error: " stringByAppendingString:wErr.localizedDescription ?: @"write failed"];
    return [NSString stringWithFormat:@"ok: wrote %lu bytes to %@", (unsigned long)data.length, [self relativeTo:file]];
}

+ (NSString *)fileEdit:(NSDictionary *)a {
    NSString *err = nil;
    NSString *file = [self resolve:[self str:a key:@"path"] error:&err];
    if (!file) return [@"error: " stringByAppendingString:err];
    if ([self isHiddenPath:file]) return @"error: this path is reserved";
    NSString *text = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil];
    if (!text) return @"error: cannot read this file as UTF-8 text";
    NSString *old = [self str:a key:@"old"], *repl = [self str:a key:@"new"];
    if (old.length == 0) return @"error: 'old' is empty";
    NSUInteger count = 0;
    NSRange r = NSMakeRange(0, text.length);
    while (r.location < text.length) {
        NSRange f = [text rangeOfString:old options:0 range:r];
        if (f.location == NSNotFound) break;
        count++;
        r = NSMakeRange(NSMaxRange(f), text.length - NSMaxRange(f));
    }
    if (count == 0) return @"error: the text to replace was not found";
    BOOL all = [a[@"all"] boolValue];
    if (count > 1 && !all) return [NSString stringWithFormat:@"error: the text occurs %lu times; add more context or set \"all\": true", (unsigned long)count];
    NSString *updated = [text stringByReplacingOccurrencesOfString:old withString:repl options:NSLiteralSearch range:NSMakeRange(0, text.length)];
    if (![updated writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil]) return @"error: write failed";
    return [NSString stringWithFormat:@"ok: replaced %lu occurrence(s) in %@", (unsigned long)count, [self relativeTo:file]];
}

+ (NSString *)fileDelete:(NSDictionary *)a {
    NSString *err = nil;
    NSString *file = [self resolve:[self str:a key:@"path"] error:&err];
    if (!file) return [@"error: " stringByAppendingString:err];
    if ([self isHiddenPath:file] || [[self relativeTo:file] isEqualToString:@"."]) return @"error: this path is reserved";
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:file isDirectory:&isDir]) return @"error: no such file";
    if (isDir && [[[NSFileManager defaultManager] contentsOfDirectoryAtPath:file error:nil] count] > 0) return @"error: the folder is not empty";
    NSError *dErr = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:file error:&dErr]) return [@"error: " stringByAppendingString:dErr.localizedDescription ?: @"delete failed"];
    return [NSString stringWithFormat:@"ok: deleted %@", [self relativeTo:file]];
}

+ (NSArray<NSString *> *)filesUnder:(NSString *)dir {
    NSMutableArray *files = [NSMutableArray array];
    NSDirectoryEnumerator *en = [[NSFileManager defaultManager] enumeratorAtPath:dir];
    for (NSString *rel in en) {
        if ([rel hasPrefix:@"."] || [rel containsString:@"/."]) { [en skipDescendants]; continue; }
        BOOL isDir = NO;
        [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:rel] isDirectory:&isDir];
        if (!isDir) [files addObject:rel];
        if (files.count >= 5000) break;
    }
    return files;
}

+ (NSString *)fileFind:(NSDictionary *)a {
    NSString *err = nil;
    NSString *dir = [self resolve:[self str:a key:@"path"] error:&err];
    if (!dir) return [@"error: " stringByAppendingString:err];
    NSString *pattern = [self str:a key:@"pattern"];
    if (pattern.length == 0) return @"error: 'pattern' is empty";
    NSString *glob = [pattern containsString:@"*"] || [pattern containsString:@"?"] ? pattern : [NSString stringWithFormat:@"*%@*", pattern];
    NSPredicate *p = [NSPredicate predicateWithFormat:@"SELF LIKE[cd] %@", glob];
    NSMutableString *s = [NSMutableString string];
    NSUInteger n = 0;
    for (NSString *rel in [self filesUnder:dir]) {
        if (![p evaluateWithObject:rel.lastPathComponent]) continue;
        [s appendFormat:@"%@\n", rel];
        if (++n >= 300) { [s appendString:@"... (more not shown)\n"]; break; }
    }
    return n ? s : @"(no file matches)";
}

+ (NSString *)fileGrep:(NSDictionary *)a {
    NSString *err = nil;
    NSString *dir = [self resolve:[self str:a key:@"path"] error:&err];
    if (!dir) return [@"error: " stringByAppendingString:err];
    NSString *pattern = [self str:a key:@"pattern"];
    if (pattern.length == 0) return @"error: 'pattern' is empty";
    NSRegularExpressionOptions opt = [a[@"ignore_case"] boolValue] ? NSRegularExpressionCaseInsensitive : 0;
    NSError *rxErr = nil;
    NSRegularExpression *rx = [NSRegularExpression regularExpressionWithPattern:pattern options:opt error:&rxErr];
    if (!rx) return @"error: invalid regular expression";
    BOOL single = NO;
    [[NSFileManager defaultManager] fileExistsAtPath:dir isDirectory:&single];
    single = !single;
    NSArray *files = single ? @[dir.lastPathComponent] : [self filesUnder:dir];
    NSString *base = single ? dir.stringByDeletingLastPathComponent : dir;
    NSMutableString *s = [NSMutableString string];
    NSUInteger hits = 0;
    for (NSString *rel in files) {
        NSString *full = [base stringByAppendingPathComponent:rel];
        unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:full error:nil] fileSize];
        if (size > 2000000) continue;
        NSString *text = [NSString stringWithContentsOfFile:full encoding:NSUTF8StringEncoding error:nil];
        if (!text) continue;
        NSUInteger lineNo = 0;
        for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
            lineNo++;
            if ([rx firstMatchInString:line options:0 range:NSMakeRange(0, line.length)]) {
                NSString *shown = line.length > 240 ? [[line substringToIndex:240] stringByAppendingString:@"..."] : line;
                [s appendFormat:@"%@:%lu: %@\n", rel, (unsigned long)lineNo, shown];
                if (++hits >= 200) { [s appendString:@"... (first 200 matches)\n"]; return s; }
            }
        }
    }
    return hits ? s : @"(no match)";
}

#pragma mark Web

+ (BOOL)isBlockedHost:(NSString *)host {
    NSString *h = host.lowercaseString;
    if (h.length == 0 || [h isEqualToString:@"localhost"] || [h hasSuffix:@".local"] || [h hasSuffix:@".internal"]) return YES;
    if ([h hasPrefix:@"127."] || [h hasPrefix:@"10."] || [h hasPrefix:@"192.168."] || [h hasPrefix:@"169.254."] || [h hasPrefix:@"0."]) return YES;
    if ([h hasPrefix:@"172."]) {
        NSInteger second = [[h componentsSeparatedByString:@"."][1] integerValue];
        if (second >= 16 && second <= 31) return YES;
    }
    if ([h isEqualToString:@"::1"] || [h hasPrefix:@"fe80:"] || [h hasPrefix:@"fc"] || [h hasPrefix:@"fd"]) return YES;
    return NO;
}

+ (NSString *)htmlToText:(NSString *)html {
    NSString *t = html;
    NSArray *drops = @[@"<script[\\s\\S]*?</script>", @"<style[\\s\\S]*?</style>", @"<!--[\\s\\S]*?-->", @"<noscript[\\s\\S]*?</noscript>"];
    for (NSString *p in drops) t = [t stringByReplacingOccurrencesOfString:p withString:@"" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch range:NSMakeRange(0, t.length)];
    t = [t stringByReplacingOccurrencesOfString:@"</(p|div|h[1-6]|li|tr|br|section|article)[^>]*>|<br[^>]*>" withString:@"\n" options:NSRegularExpressionSearch | NSCaseInsensitiveSearch range:NSMakeRange(0, t.length)];
    t = [t stringByReplacingOccurrencesOfString:@"<[^>]+>" withString:@"" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    NSDictionary *ents = @{ @"&nbsp;": @" ", @"&amp;": @"&", @"&lt;": @"<", @"&gt;": @">", @"&quot;": @"\"", @"&#39;": @"'", @"&apos;": @"'" };
    for (NSString *k in ents) t = [t stringByReplacingOccurrencesOfString:k withString:ents[k]];
    t = [t stringByReplacingOccurrencesOfString:@"[ \\t]+" withString:@" " options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    t = [t stringByReplacingOccurrencesOfString:@"\\n\\s*\\n+" withString:@"\n\n" options:NSRegularExpressionSearch range:NSMakeRange(0, t.length)];
    return Trim(t);
}

+ (NSString *)webFetch:(NSDictionary *)a {
    NSURL *url = [NSURL URLWithString:Trim([self str:a key:@"url"])];
    NSString *scheme = url.scheme.lowercaseString;
    if (!url || !([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) return @"error: only http and https URLs work";
    if ([self isBlockedHost:url.host]) return @"error: this address (local or private network) is not allowed";
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:25];
    [req setValue:@"Mozilla/5.0 (iPhone; CPU iPhone OS 12_0 like Mac OS X) ClaudeMini" forHTTPHeaderField:@"User-Agent"];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSData *body = nil;
    __block NSHTTPURLResponse *resp = nil;
    __block NSError *netErr = nil;
    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
        body = d; resp = [r isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)r : nil; netErr = e;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) != 0) { [task cancel]; return @"error: timed out"; }
    if (netErr || !body) return [@"error: " stringByAppendingString:netErr.localizedDescription ?: @"no response"];
    if (resp.statusCode >= 400) return [NSString stringWithFormat:@"error: HTTP %ld", (long)resp.statusCode];
    if (body.length > kMaxFetchBytes) body = [body subdataWithRange:NSMakeRange(0, kMaxFetchBytes)];
    NSString *type = [resp.allHeaderFields[@"Content-Type"] description].lowercaseString ?: @"";
    if ([type containsString:@"image/"] || [type containsString:@"video/"] || [type containsString:@"audio/"] || [type containsString:@"zip"] || [type containsString:@"octet-stream"])
        return [NSString stringWithFormat:@"error: not a text page (%@, %lu bytes)", type, (unsigned long)body.length];
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] ?: [[NSString alloc] initWithData:body encoding:NSISOLatin1StringEncoding];
    if (!text) return @"error: cannot decode the page";
    if ([type containsString:@"html"] || [text rangeOfString:@"<html" options:NSCaseInsensitiveSearch].location != NSNotFound) text = [self htmlToText:text];
    if (text.length > kMaxReadChars) text = [[text substringToIndex:kMaxReadChars] stringByAppendingString:@"\n[page cut]"];
    return text.length ? text : @"(empty page)";
}

#pragma mark To-do, memory, skills

+ (NSString *)todoFile:(NSString *)cid {
    return [[self hiddenDir:@".state"] stringByAppendingPathComponent:[NSString stringWithFormat:@"todo-%@.json", [self safeName:cid ?: @"chat"]]];
}

+ (NSString *)todoWrite:(NSDictionary *)a conversation:(NSString *)cid {
    NSArray *todos = [a[@"todos"] isKindOfClass:[NSArray class]] ? a[@"todos"] : nil;
    if (!todos) return @"error: 'todos' must be a list";
    NSMutableArray *clean = [NSMutableArray array];
    for (id t in todos) {
        if (![t isKindOfClass:[NSDictionary class]]) continue;
        NSString *c = [self str:t key:@"content"], *st = [self str:t key:@"status"];
        if (![@[@"pending", @"in_progress", @"completed"] containsObject:st]) st = @"pending";
        if (c.length) [clean addObject:@{ @"content": c, @"status": st }];
        if (clean.count >= 50) break;
    }
    NSData *d = [NSJSONSerialization dataWithJSONObject:clean options:0 error:nil];
    [d writeToFile:[self todoFile:cid] atomically:YES];
    return [self todoList:cid];
}

+ (NSString *)todoList:(NSString *)cid {
    NSData *d = [NSData dataWithContentsOfFile:[self todoFile:cid]];
    NSArray *todos = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    if (![todos isKindOfClass:[NSArray class]] || todos.count == 0) return @"(the to-do list is empty)";
    NSMutableString *s = [NSMutableString string];
    NSUInteger i = 1;
    for (NSDictionary *t in todos) {
        NSString *mark = [t[@"status"] isEqualToString:@"completed"] ? @"[x]" : ([t[@"status"] isEqualToString:@"in_progress"] ? @"[~]" : @"[ ]");
        [s appendFormat:@"%lu. %@ %@\n", (unsigned long)i++, mark, t[@"content"]];
    }
    return s;
}

+ (NSString *)memorySave:(NSDictionary *)a {
    NSString *name = [self safeName:[self str:a key:@"name"]], *text = [self str:a key:@"text"];
    if (name.length == 0 || text.length == 0) return @"error: 'name' and 'text' are required";
    if (text.length > 1500) text = [text substringToIndex:1500];
    NSMutableDictionary *m = [self loadMemory];
    if (!m[name] && m.count >= 60) return @"error: memory is full (60 entries); delete one first";
    m[name] = text;
    [self saveMemory:m];
    return [NSString stringWithFormat:@"ok: saved memory '%@'", name];
}
+ (NSString *)memoryList {
    NSDictionary *m = [self loadMemory];
    if (m.count == 0) return @"(memory is empty)";
    NSMutableString *s = [NSMutableString string];
    for (NSString *k in [m.allKeys sortedArrayUsingSelector:@selector(compare:)]) [s appendFormat:@"- %@: %@\n", k, m[k]];
    return s;
}
+ (NSString *)memoryDelete:(NSDictionary *)a {
    NSString *name = [self safeName:[self str:a key:@"name"]];
    NSMutableDictionary *m = [self loadMemory];
    if (!m[name]) return @"error: no such memory";
    [m removeObjectForKey:name];
    [self saveMemory:m];
    return [NSString stringWithFormat:@"ok: deleted memory '%@'", name];
}

+ (NSString *)skillPath:(NSString *)name { return [[self skillsDir] stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"md"]]; }

+ (NSString *)skillSave:(NSDictionary *)a {
    NSString *name = [self safeName:[self str:a key:@"name"]];
    NSString *desc = [[self str:a key:@"description"] stringByReplacingOccurrencesOfString:@"\n" withString:@" "], *body = [self str:a key:@"body"];
    if (name.length == 0 || body.length == 0) return @"error: 'name' and 'body' are required";
    if (body.length > 20000) return @"error: the body is longer than 20000 characters";
    NSString *file = [NSString stringWithFormat:@"description: %@\n%@", desc, body];
    if (![file writeToFile:[self skillPath:name] atomically:YES encoding:NSUTF8StringEncoding error:nil]) return @"error: write failed";
    return [NSString stringWithFormat:@"ok: saved skill '%@'", name];
}
+ (NSString *)skillList {
    NSArray *skills = [self listSkills];
    if (skills.count == 0) return @"(no skills yet)";
    NSMutableString *s = [NSMutableString string];
    for (NSDictionary *k in skills) [s appendFormat:@"- %@: %@\n", k[@"name"], k[@"description"]];
    return s;
}
+ (NSString *)skillRead:(NSDictionary *)a {
    NSString *name = [self safeName:[self str:a key:@"name"]];
    NSString *text = [NSString stringWithContentsOfFile:[self skillPath:name] encoding:NSUTF8StringEncoding error:nil];
    return text ?: @"error: no such skill";
}
+ (NSString *)skillRemove:(NSDictionary *)a {
    NSString *name = [self safeName:[self str:a key:@"name"]];
    if (![[NSFileManager defaultManager] removeItemAtPath:[self skillPath:name] error:nil]) return @"error: no such skill";
    return [NSString stringWithFormat:@"ok: removed skill '%@'", name];
}

@end

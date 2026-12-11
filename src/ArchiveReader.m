#import "ArchiveReader.h"
#import "ArchiveCore.h"
#import "AgentTools.h"

@interface AgentTools (ArchiveResolve)
+ (NSString *)resolve:(NSString *)relative error:(NSString **)error;
+ (NSString *)relativeTo:(NSString *)full;
@end

static const NSUInteger kPreviewTotalChars = 1200000;   // all file texts together
static const NSUInteger kPreviewFileChars = 150000;     // one file
static const uint64_t kPreviewReadCap = 2u * 1024u * 1024u;
static const NSUInteger kPreviewMaxListed = 400;
static const NSUInteger kPreviewMaxTextFiles = 80;
static const uint64_t kToolReadCap = 96ull * 1024ull * 1024ull;
static const uint64_t kExtractTotalCap = 400ull * 1024ull * 1024ull;
static const NSUInteger kExtractMaxFiles = 6000;

static NSString *Str(NSDictionary *a, NSString *key) {
    id v = a[key];
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return @"";
}

static NSString *Bytes(unsigned long long n) {
    return [NSByteCountFormatter stringFromByteCount:(long long)n countStyle:NSByteCountFormatterCountStyleFile];
}

static BOOL BinaryName(NSString *name) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"gif", @"webp", @"bmp", @"ico", @"heic", @"tif", @"tiff", @"psd", @"mp3", @"mp4", @"mov", @"avi",
               @"mkv", @"wav", @"flac", @"ogg", @"m4a", @"zip", @"7z", @"rar", @"gz", @"bz2", @"xz", @"tgz", @"jar", @"apk", @"ipa", @"deb", @"dylib", @"so",
               @"a", @"o", @"exe", @"dll", @"bin", @"dat", @"class", @"pyc", @"ttf", @"otf", @"woff", @"woff2", @"pdf", @"docx", @"xlsx", @"pptx", @"sqlite",
               @"db", @"car", @"nib", @"mom", @"momd", nil];
    });
    return [set containsObject:name.pathExtension.lowercaseString];
}

// Text when the bytes are valid UTF-8 (or plain Latin-1 style text without control bytes); nil for binary data.
static NSString *TextFromBytes(const uint8_t *p, size_t n) {
    if (n == 0) return @"";
    size_t probe = MIN(n, (size_t)8192);
    for (size_t i = 0; i < probe; i++) if (p[i] == 0) return nil;
    NSString *s = [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
    if (s) return s;
    size_t bad = 0;
    for (size_t i = 0; i < probe; i++) if (p[i] < 9 || (p[i] > 13 && p[i] < 32)) bad++;
    if (bad > 0) return nil;
    return [[NSString alloc] initWithBytes:p length:n encoding:NSWindowsCP1252StringEncoding];
}

// A stored file name, safe to join under a folder: no leading slash, no "..", no control characters.
static NSString *SafeRelative(const char *raw) {
    NSString *s = raw ? [NSString stringWithUTF8String:raw] : nil;
    if (!s) s = raw ? [[NSString alloc] initWithBytes:raw length:strlen(raw) encoding:NSISOLatin1StringEncoding] : @"";
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *p in [s componentsSeparatedByString:@"/"]) {
        if (p.length == 0 || [p isEqualToString:@"."]) continue;
        if ([p isEqualToString:@".."]) return nil;
        NSMutableString *clean = [NSMutableString string];
        for (NSUInteger i = 0; i < p.length; i++) {
            unichar c = [p characterAtIndex:i];
            [clean appendFormat:@"%C", (c < 32 || c == 127 || c == ':' || c == '\\') ? (unichar)'_' : c];
        }
        if (clean.length > 200) [clean deleteCharactersInRange:NSMakeRange(200, clean.length - 200)];
        [parts addObject:clean];
    }
    if (parts.count == 0) return nil;
    return [parts componentsJoinedByString:@"/"];
}

@implementation ArchiveReader

+ (BOOL)isArchiveExtension:(NSString *)ext {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithObjects:@"zip", @"7z", @"rar", @"tar", @"gz", @"tgz", @"bz2", @"tbz", @"tbz2", @"xz", @"txz", @"ar", @"deb", @"jar", @"apk", @"ipa",
               @"zipx", @"cbz", @"war", @"aar", nil];
    });
    return [set containsObject:ext.lowercaseString];
}

+ (BOOL)looksLikeArchive:(NSData *)data {
    if (data.length < 6) return NO;
    const uint8_t *b = data.bytes;
    if (b[0] == 'P' && b[1] == 'K' && (b[2] == 3 || b[2] == 5)) return YES;
    if (memcmp(b, "7z\xBC\xAF\x27\x1C", 6) == 0) return YES;
    if (memcmp(b, "Rar!\x1A\x07", 6) == 0) return YES;
    if (b[0] == 0x1F && b[1] == 0x8B) return YES;
    if (memcmp(b, "BZh", 3) == 0) return YES;
    if (memcmp(b, "\xFD" "7zXZ\0", 6) == 0) return YES;
    return NO;
}

#pragma mark - Storing

+ (NSString *)storeData:(NSData *)data name:(NSString *)name {
    @try {
        NSString *inbox = [[AgentTools workspacePath] stringByAppendingPathComponent:@"inbox"];
        [[NSFileManager defaultManager] createDirectoryAtPath:inbox withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *clean = SafeRelative(name.lastPathComponent.UTF8String) ?: @"archive";
        NSString *target = [inbox stringByAppendingPathComponent:clean];
        if ([[NSFileManager defaultManager] fileExistsAtPath:target]) {
            NSString *stamp = [NSString stringWithFormat:@"%lld", (long long)[NSDate date].timeIntervalSince1970];
            target = [inbox stringByAppendingPathComponent:[NSString stringWithFormat:@"%@-%@.%@", clean.stringByDeletingPathExtension, stamp, clean.pathExtension]];
        }
        if (![data writeToFile:target options:0 error:nil]) return nil;
        return [@"inbox" stringByAppendingPathComponent:target.lastPathComponent];
    } @catch (NSException *e) {
        return nil;
    }
}

#pragma mark - Preview

+ (NSString *)previewForData:(NSData *)data name:(NSString *)name storedPath:(NSString *)storedPath {
    NSMutableString *s = [NSMutableString string];
    @try {
        [s appendFormat:@"[Tệp nén đính kèm: %@]\nDung lượng: %@\n", name, Bytes(data.length)];
        char err[256] = "";
        AC_Archive *a = ac_open(data.bytes, data.length, name.UTF8String, err, sizeof err);
        if (!a) {
            [s appendFormat:@"Không mở được: %s\n", err[0] ? err : "định dạng không được hỗ trợ"];
            if (storedPath) [s appendFormat:@"Tệp gốc đã được lưu tại \"%@\" trong thư mục làm việc.\n", storedPath];
            return s;
        }
        size_t count = ac_count(a);
        unsigned long long total = 0;
        size_t files = 0;
        for (size_t i = 0; i < count; i++) if (!ac_is_dir(a, i)) { total += ac_size(a, i); files++; }
        [s appendFormat:@"Loại: %s, %lu tệp, tổng dung lượng giải nén %@\n", ac_kind(a), (unsigned long)files, Bytes(total)];
        if (storedPath) {
            [s appendFormat:@"Tệp gốc nằm ở \"%@\" trong thư mục làm việc. Công cụ: archive_list, archive_read {path, entry}, archive_extract {path, to?, entry?} (cần bật Công cụ cho AI); các tệp văn bản bên dưới đã được đọc sẵn.\n", storedPath];
        }
        [s appendString:@"\nDanh sách:\n"];
        for (size_t i = 0; i < count && i < kPreviewMaxListed; i++) {
            [s appendFormat:@"  %s%s (%@)%s\n", ac_name(a, i), ac_is_dir(a, i) ? "/" : "", Bytes(ac_size(a, i)), ac_is_encrypted(a, i) ? " [mã hóa]" : ""];
        }
        if (count > kPreviewMaxListed) [s appendFormat:@"  ... và %lu mục nữa (dùng archive_list để xem tiếp)\n", (unsigned long)(count - kPreviewMaxListed)];

        NSUInteger used = 0, shown = 0;
        NSMutableArray *skipped = [NSMutableArray array];
        for (size_t i = 0; i < count; i++) {
            if (ac_is_dir(a, i)) continue;
            NSString *entry = [NSString stringWithUTF8String:ac_name(a, i)] ?: @"?";
            if (BinaryName(entry) || ac_is_encrypted(a, i)) continue;
            if (ac_size(a, i) > kPreviewReadCap || shown >= kPreviewMaxTextFiles || used >= kPreviewTotalChars) {
                if (!BinaryName(entry) && skipped.count < 40) [skipped addObject:entry];
                continue;
            }
            if (ac_size(a, i) == 0) continue;
            uint8_t *buf = NULL; size_t len = 0;
            char e2[200] = "";
            if (ac_read(a, i, kPreviewReadCap, &buf, &len, e2, sizeof e2) != 0) { continue; }
            NSString *text = TextFromBytes(buf, len);
            free(buf);
            if (!text) continue;
            BOOL cut = NO;
            if (text.length > kPreviewFileChars) {
                NSRange r = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, kPreviewFileChars)];
                text = [text substringWithRange:r]; cut = YES;
            }
            if (used + text.length > kPreviewTotalChars) {
                NSUInteger room = kPreviewTotalChars - used;
                NSRange r = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, room)];
                text = [text substringWithRange:r]; cut = YES;
            }
            used += text.length; shown++;
            [s appendFormat:@"\n===== %@%@ =====\n%@\n", entry, cut ? @" (đã cắt bớt, đọc tiếp bằng archive_read)" : @"", text];
        }
        if (skipped.count) {
            [s appendString:@"\nTệp văn bản chưa đọc sẵn (quá lớn hoặc hết giới hạn): "];
            [s appendString:[skipped componentsJoinedByString:@", "]];
            [s appendString:@"\n"];
        }
        ac_close(a);
    } @catch (NSException *e) {
        [s appendFormat:@"\n(lỗi khi đọc tệp nén: %@)\n", e.reason ?: @"không rõ"];
    }
    return s;
}

#pragma mark - Tools

+ (AC_Archive *)openTool:(NSDictionary *)args data:(NSData **)dataOut error:(NSString **)error {
    NSString *path = Str(args, @"path");
    if (path.length == 0) { *error = @"error: path is required (the archive, relative to the workspace, e.g. inbox/file.7z)"; return NULL; }
    NSString *err = nil;
    NSString *full = [AgentTools resolve:path error:&err];
    if (!full) { *error = [@"error: " stringByAppendingString:err ?: @"bad path"]; return NULL; }
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:full isDirectory:&isDir] || isDir) { *error = @"error: no such file"; return NULL; }
    NSData *data = [NSData dataWithContentsOfFile:full options:NSDataReadingMappedIfSafe error:nil];
    if (!data || data.length == 0) { *error = @"error: the file could not be read"; return NULL; }
    char e[256] = "";
    AC_Archive *a = ac_open(data.bytes, data.length, full.UTF8String, e, sizeof e);
    if (!a) { *error = [NSString stringWithFormat:@"error: cannot open archive: %s", e[0] ? e : "unsupported format"]; return NULL; }
    *dataOut = data;
    return a;
}

+ (NSString *)toolList:(NSDictionary *)args {
    NSData *data = nil; NSString *error = nil;
    AC_Archive *a = [self openTool:args data:&data error:&error];
    if (!a) return error;
    NSString *filter = Str(args, @"filter").lowercaseString;
    NSInteger offset = MAX(0, Str(args, @"offset").integerValue);
    NSInteger limit = Str(args, @"limit").length ? MIN(1000, MAX(1, Str(args, @"limit").integerValue)) : 300;
    NSMutableString *s = [NSMutableString string];
    size_t count = ac_count(a);
    [s appendFormat:@"%s archive, %lu entries\n", ac_kind(a), (unsigned long)count];
    NSInteger matched = 0, printed = 0;
    for (size_t i = 0; i < count; i++) {
        NSString *name = [NSString stringWithUTF8String:ac_name(a, i)] ?: @"?";
        if (filter.length && [name.lowercaseString rangeOfString:filter].location == NSNotFound) continue;
        if (matched++ < offset) continue;
        if (printed >= limit) continue;
        [s appendFormat:@"%@%@  %llu bytes%@\n", name, ac_is_dir(a, i) ? @"/" : @"", (unsigned long long)ac_size(a, i), ac_is_encrypted(a, i) ? @"  [encrypted]" : @""];
        printed++;
    }
    if (matched > offset + printed) [s appendFormat:@"... %ld more (use offset)\n", (long)(matched - offset - printed)];
    ac_close(a);
    return s;
}

+ (NSString *)toolRead:(NSDictionary *)args {
    NSData *data = nil; NSString *error = nil;
    AC_Archive *a = [self openTool:args data:&data error:&error];
    if (!a) return error;
    NSString *entry = Str(args, @"entry");
    if (entry.length == 0) { ac_close(a); return @"error: entry is required (a name from archive_list)"; }
    size_t found = (size_t)-1;
    size_t count = ac_count(a);
    for (size_t i = 0; i < count; i++) {
        NSString *name = [NSString stringWithUTF8String:ac_name(a, i)] ?: @"";
        if ([name isEqualToString:entry]) { found = i; break; }
    }
    if (found == (size_t)-1) {   // a tolerant second look: ignore case and a leading "./"
        NSString *want = [[entry hasPrefix:@"./"] ? [entry substringFromIndex:2] : entry lowercaseString];
        for (size_t i = 0; i < count; i++) {
            NSString *name = [NSString stringWithUTF8String:ac_name(a, i)] ?: @"";
            if ([name.lowercaseString isEqualToString:want]) { found = i; break; }
        }
    }
    if (found == (size_t)-1) { ac_close(a); return @"error: no such entry in the archive"; }
    if (ac_is_dir(a, found)) { ac_close(a); return @"error: that entry is a folder"; }
    uint8_t *buf = NULL; size_t len = 0; char e[200] = "";
    int rc = ac_read(a, found, kToolReadCap, &buf, &len, e, sizeof e);
    NSString *result;
    if (rc != 0) {
        result = [NSString stringWithFormat:@"error: %s", e];
    } else {
        NSString *text = TextFromBytes(buf, len);
        if (text) {
            NSInteger offset = MAX(0, Str(args, @"offset").integerValue);
            NSInteger limit = Str(args, @"limit").length ? MIN(60000, MAX(1, Str(args, @"limit").integerValue)) : 30000;
            if ((NSUInteger)offset >= text.length && text.length > 0) {
                result = [NSString stringWithFormat:@"(offset %ld is past the end: the text has %lu characters)", (long)offset, (unsigned long)text.length];
            } else {
                NSRange r = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange((NSUInteger)offset, MIN((NSUInteger)limit, text.length - (NSUInteger)offset))];
                NSString *part = [text substringWithRange:r];
                BOOL more = NSMaxRange(r) < text.length;
                result = [NSString stringWithFormat:@"%@%@", part, more ? [NSString stringWithFormat:@"\n[... %lu characters remain; call again with offset %lu]", (unsigned long)(text.length - NSMaxRange(r)), (unsigned long)NSMaxRange(r)] : @""];
            }
        } else {
            NSMutableString *hex = [NSMutableString string];
            for (size_t i = 0; i < MIN(len, (size_t)48); i++) [hex appendFormat:@"%02x ", buf[i]];
            result = [NSString stringWithFormat:@"(binary file, %lu bytes; first bytes: %@). Use archive_extract to unpack it into the workspace.", (unsigned long)len, hex];
        }
    }
    free(buf);
    ac_close(a);
    return result;
}

+ (NSString *)toolExtract:(NSDictionary *)args {
    NSData *data = nil; NSString *error = nil;
    AC_Archive *a = [self openTool:args data:&data error:&error];
    if (!a) return error;
    NSString *path = Str(args, @"path");
    NSString *entry = Str(args, @"entry");
    NSString *to = Str(args, @"to");
    if (to.length == 0) {
        NSString *base = path.lastPathComponent.stringByDeletingPathExtension;
        if ([base.pathExtension.lowercaseString isEqualToString:@"tar"]) base = base.stringByDeletingPathExtension;
        to = [@"extracted" stringByAppendingPathComponent:base.length ? base : @"archive"];
    }
    NSString *err = nil;
    NSString *dest = [AgentTools resolve:to error:&err];
    if (!dest) { ac_close(a); return [@"error: " stringByAppendingString:err ?: @"bad destination"]; }
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *destReal = [dest stringByResolvingSymlinksInPath];
    NSMutableString *log = [NSMutableString string];
    size_t count = ac_count(a);
    NSUInteger written = 0, failed = 0, skippedUnsafe = 0;
    unsigned long long totalBytes = 0;
    BOOL stopped = NO;
    for (size_t i = 0; i < count && !stopped; i++) {
        NSString *name = [NSString stringWithUTF8String:ac_name(a, i)] ?: @"";
        if (entry.length && !([name isEqualToString:entry] || [name hasPrefix:[entry hasSuffix:@"/"] ? entry : [entry stringByAppendingString:@"/"]])) continue;
        NSString *rel = SafeRelative(ac_name(a, i));
        if (!rel) { skippedUnsafe++; continue; }
        NSString *target = [destReal stringByAppendingPathComponent:rel];
        if (![[target stringByStandardizingPath] hasPrefix:[destReal stringByAppendingString:@"/"]]) { skippedUnsafe++; continue; }
        if (ac_is_dir(a, i)) { [fm createDirectoryAtPath:target withIntermediateDirectories:YES attributes:nil error:nil]; continue; }
        if (written >= kExtractMaxFiles) { [log appendString:@"stopped: too many files (limit 6000)\n"]; stopped = YES; break; }
        if (totalBytes + ac_size(a, i) > kExtractTotalCap) { [log appendString:@"stopped: more than 400 MB would be written\n"]; stopped = YES; break; }
        uint8_t *buf = NULL; size_t len = 0; char e[200] = "";
        int rc = ac_read(a, i, kToolReadCap, &buf, &len, e, sizeof e);
        if (rc != 0) { failed++; if (failed <= 10) [log appendFormat:@"failed: %@ (%s)\n", name, e]; continue; }
        [fm createDirectoryAtPath:target.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
        NSData *chunk = [NSData dataWithBytesNoCopy:buf length:len freeWhenDone:YES];
        if ([chunk writeToFile:target options:NSDataWritingAtomic error:nil]) { written++; totalBytes += len; }
        else { failed++; if (failed <= 10) [log appendFormat:@"failed to write: %@\n", name]; }
    }
    ac_close(a);
    NSString *shown = [AgentTools relativeTo:destReal];
    return [NSString stringWithFormat:@"extracted %lu files (%@) into %@%@%@%@", (unsigned long)written, Bytes(totalBytes), shown,
            failed ? [NSString stringWithFormat:@"; %lu failed", (unsigned long)failed] : @"",
            skippedUnsafe ? [NSString stringWithFormat:@"; %lu skipped for unsafe names", (unsigned long)skippedUnsafe] : @"",
            log.length ? [@"\n" stringByAppendingString:log] : @""];
}

@end

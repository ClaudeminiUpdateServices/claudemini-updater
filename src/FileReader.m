#import "FileReader.h"
#import <UIKit/UIKit.h>
#import <zlib.h>
#import <sqlite3.h>
#import <CommonCrypto/CommonDigest.h>

static const NSUInteger kMaxEntryBytes = 24u * 1024u * 1024u;
static const NSUInteger kMaxContainerBytes = 200u * 1024u * 1024u;
static const NSUInteger kMaxOutChars = 3000000;

static inline uint16_t R16(const uint8_t *p) { return (uint16_t)(p[0] | (p[1] << 8)); }
static inline uint32_t R32(const uint8_t *p) { return (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24); }

#pragma mark - zlib / zip

static NSData *InflateBytes(const uint8_t *src, NSUInteger len, int windowBits, NSUInteger cap) {
    if (len > UINT_MAX) return nil;
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    if (inflateInit2(&zs, windowBits) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData data];
    uint8_t buf[65536];
    zs.next_in = (Bytef *)src;
    zs.avail_in = (uInt)len;
    int rc;
    do {
        zs.next_out = buf;
        zs.avail_out = (uInt)sizeof buf;
        rc = inflate(&zs, Z_NO_FLUSH);
        if (rc != Z_OK && rc != Z_STREAM_END) {
            if (rc == Z_BUF_ERROR && zs.avail_in == 0) break;   // truncated: keep what came out
            inflateEnd(&zs);
            return nil;
        }
        [out appendBytes:buf length:sizeof buf - zs.avail_out];
        if (out.length > cap) { inflateEnd(&zs); return nil; }
    } while (rc != Z_STREAM_END);
    inflateEnd(&zs);
    return out;
}

static NSArray<NSDictionary *> *ZipDirectory(NSData *data) {
    const uint8_t *b = data.bytes;
    NSInteger n = (NSInteger)data.length;
    if (n < 22 || (NSUInteger)n > kMaxContainerBytes) return nil;
    NSInteger minPos = n > 65557 ? n - 65557 : 0, pos = -1;
    for (NSInteger i = n - 22; i >= minPos; i--) {
        if (R32(b + i) == 0x06054B50) { pos = i; break; }
    }
    if (pos < 0) return nil;
    NSUInteger count = R16(b + pos + 10), p = R32(b + pos + 16);
    NSMutableArray *list = [NSMutableArray array];
    for (NSUInteger k = 0; k < count; k++) {
        if (p + 46 > (NSUInteger)n || R32(b + p) != 0x02014B50) break;
        uint16_t method = R16(b + p + 10);
        uint32_t csize = R32(b + p + 20), usize = R32(b + p + 24);
        uint16_t nl = R16(b + p + 28), el = R16(b + p + 30), cl = R16(b + p + 32);
        uint32_t off = R32(b + p + 42);
        if (p + 46 + nl > (NSUInteger)n) break;
        NSString *name = [[NSString alloc] initWithBytes:b + p + 46 length:nl encoding:NSUTF8StringEncoding]
                      ?: [[NSString alloc] initWithBytes:b + p + 46 length:nl encoding:NSISOLatin1StringEncoding] ?: @"?";
        [list addObject:@{ @"name": name, @"m": @(method), @"c": @(csize), @"u": @(usize), @"o": @(off) }];
        p += 46 + nl + el + cl;
    }
    return list.count ? list : nil;
}

static NSData *ZipExtract(NSData *data, NSDictionary *entry) {
    const uint8_t *b = data.bytes;
    NSUInteger n = data.length, off = [entry[@"o"] unsignedIntegerValue], csize = [entry[@"c"] unsignedIntegerValue];
    NSUInteger usize = [entry[@"u"] unsignedIntegerValue];
    if (off + 30 > n || R32(b + off) != 0x04034B50 || usize > kMaxEntryBytes) return nil;
    NSUInteger start = off + 30 + R16(b + off + 26) + R16(b + off + 28);
    if (start > n || csize > n - start) return nil;
    int method = [entry[@"m"] intValue];
    if (method == 0) return [data subdataWithRange:NSMakeRange(start, csize)];
    if (method == 8) return InflateBytes(b + start, csize, -15, kMaxEntryBytes);
    return nil;
}

static NSDictionary *ZipFind(NSArray *list, NSString *name) {
    for (NSDictionary *e in list) if ([e[@"name"] caseInsensitiveCompare:name] == NSOrderedSame) return e;
    return nil;
}

#pragma mark - text helpers

static NSString *DecodeText(NSData *d) {
    if (d.length == 0) return nil;
    const uint8_t *b = d.bytes;
    NSUInteger probe = MIN(d.length, (NSUInteger)65536);
    BOOL bom16 = probe >= 2 && ((b[0] == 0xFF && b[1] == 0xFE) || (b[0] == 0xFE && b[1] == 0xFF));
    if (!bom16) for (NSUInteger i = 0; i < probe; i++) if (b[i] == 0) return nil;
    NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
    if (!s && bom16) s = [[NSString alloc] initWithData:d encoding:NSUTF16StringEncoding];
    if (!s) s = [[NSString alloc] initWithData:d encoding:NSWindowsCP1252StringEncoding];
    return s;
}

static NSString *CleanLines(NSString *s) {
    NSMutableArray *keep = [NSMutableArray array];
    NSCharacterSet *junk = [NSCharacterSet characterSetWithCharactersInString:@" |\t\r"];
    NSUInteger blank = 0;
    for (NSString *line in [s componentsSeparatedByString:@"\n"]) {
        NSString *t = [line stringByTrimmingCharactersInSet:junk];
        if (t.length == 0) { if (++blank > 1) continue; [keep addObject:@""]; continue; }
        blank = 0;
        [keep addObject:[line stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" |\t\r"]]];
    }
    return [keep componentsJoinedByString:@"\n"];
}

static NSString *CSVCell(NSString *s) {
    if ([s rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@",\"\n\r"]].location == NSNotFound) return s;
    return [NSString stringWithFormat:@"\"%@\"", [s stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""]];
}

static NSString *StripHTML(NSString *html) {
    NSString *s = html;
    NSArray *blocks = @[ @"<script[^>]*>.*?</script>", @"<style[^>]*>.*?</style>", @"<head[^>]*>.*?</head>" ];
    for (NSString *pattern in blocks) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pattern options:NSRegularExpressionCaseInsensitive | NSRegularExpressionDotMatchesLineSeparators error:nil];
        s = [re stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    }
    NSRegularExpression *breaks = [NSRegularExpression regularExpressionWithPattern:@"</(p|div|h[1-6]|li|tr|section|article)>|<br\\s*/?>" options:NSRegularExpressionCaseInsensitive error:nil];
    s = [breaks stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\n"];
    NSRegularExpression *tags = [NSRegularExpression regularExpressionWithPattern:@"<[^>]+>" options:0 error:nil];
    s = [tags stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    s = [s stringByReplacingOccurrencesOfString:@"&nbsp;" withString:@" "];
    s = [s stringByReplacingOccurrencesOfString:@"&lt;" withString:@"<"];
    s = [s stringByReplacingOccurrencesOfString:@"&gt;" withString:@">"];
    s = [s stringByReplacingOccurrencesOfString:@"&quot;" withString:@"\""];
    s = [s stringByReplacingOccurrencesOfString:@"&#39;" withString:@"'"];
    s = [s stringByReplacingOccurrencesOfString:@"&amp;" withString:@"&"];
    return s;
}

#pragma mark - XML collectors

@interface CMAttrCollector : NSObject <NSXMLParserDelegate>
@property (copy, nonatomic) NSString *element;
@property (strong, nonatomic) NSMutableArray *found;
@end
@implementation CMAttrCollector
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q attributes:(NSDictionary *)attrs {
    if ([name isEqualToString:self.element]) [self.found addObject:attrs];
}
@end

static NSArray *XMLAttrs(NSData *xml, NSString *element) {
    CMAttrCollector *c = [[CMAttrCollector alloc] init];
    c.element = element;
    c.found = [NSMutableArray array];
    NSXMLParser *p = [[NSXMLParser alloc] initWithData:xml];
    p.delegate = c;
    [p parse];
    return c.found;
}

@interface CMSharedStrings : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) NSMutableArray *strings;
@property (strong, nonatomic) NSMutableString *cur;
@property (nonatomic) BOOL inT, phonetic;
@end
@implementation CMSharedStrings
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q attributes:(NSDictionary *)attrs {
    if ([name isEqualToString:@"si"]) self.cur = [NSMutableString string];
    else if ([name isEqualToString:@"rPh"]) self.phonetic = YES;
    else if ([name isEqualToString:@"t"] && self.cur && !self.phonetic) self.inT = YES;
}
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (self.inT) [self.cur appendString:string];
}
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q {
    if ([name isEqualToString:@"t"]) self.inT = NO;
    else if ([name isEqualToString:@"rPh"]) self.phonetic = NO;
    else if ([name isEqualToString:@"si"]) { [self.strings addObject:self.cur ?: @""]; self.cur = nil; }
}
@end

static NSUInteger ColumnIndex(NSString *ref) {
    NSUInteger col = 0;
    for (NSUInteger i = 0; i < ref.length; i++) {
        unichar c = [ref characterAtIndex:i];
        if (c >= 'A' && c <= 'Z') col = col * 26 + (c - 'A' + 1);
        else if (c >= 'a' && c <= 'z') col = col * 26 + (c - 'a' + 1);
        else break;
    }
    return col > 0 ? col - 1 : 0;
}

@interface CMSheetReader : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) NSArray *shared;
@property (strong, nonatomic) NSMutableString *out;
@property (strong, nonatomic) NSMutableDictionary *cells;
@property (copy, nonatomic) NSString *ref, *type;
@property (strong, nonatomic) NSMutableString *v, *f, *inline_;
@property (nonatomic) BOOL inV, inF, inIS, inT;
@property (nonatomic) NSUInteger rows;
@end
@implementation CMSheetReader
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q attributes:(NSDictionary *)attrs {
    if ([name isEqualToString:@"row"]) { self.cells = [NSMutableDictionary dictionary]; }
    else if ([name isEqualToString:@"c"]) {
        self.ref = attrs[@"r"]; self.type = attrs[@"t"];
        self.v = [NSMutableString string]; self.f = [NSMutableString string]; self.inline_ = [NSMutableString string];
    }
    else if ([name isEqualToString:@"v"]) self.inV = YES;
    else if ([name isEqualToString:@"f"]) self.inF = YES;
    else if ([name isEqualToString:@"is"]) self.inIS = YES;
    else if ([name isEqualToString:@"t"] && self.inIS) self.inT = YES;
}
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (self.inV) [self.v appendString:string];
    else if (self.inF) [self.f appendString:string];
    else if (self.inT) [self.inline_ appendString:string];
}
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q {
    if ([name isEqualToString:@"v"]) self.inV = NO;
    else if ([name isEqualToString:@"f"]) self.inF = NO;
    else if ([name isEqualToString:@"is"]) self.inIS = NO;
    else if ([name isEqualToString:@"t"]) self.inT = NO;
    else if ([name isEqualToString:@"c"]) {
        NSString *value = self.v ?: @"";
        if ([self.type isEqualToString:@"s"]) {
            NSInteger idx = [value integerValue];
            value = (idx >= 0 && (NSUInteger)idx < self.shared.count) ? self.shared[idx] : @"";
        } else if ([self.type isEqualToString:@"inlineStr"]) value = self.inline_;
        else if ([self.type isEqualToString:@"b"]) value = [value integerValue] ? @"TRUE" : @"FALSE";
        if (self.f.length) value = [NSString stringWithFormat:@"=%@ -> %@", self.f, value];
        if (value.length && self.ref) self.cells[@(ColumnIndex(self.ref))] = value;
    }
    else if ([name isEqualToString:@"row"]) {
        if (self.cells.count && self.rows < 4000 && self.out.length < kMaxOutChars) {
            NSUInteger maxCol = 0;
            for (NSNumber *k in self.cells) maxCol = MAX(maxCol, k.unsignedIntegerValue);
            NSMutableArray *parts = [NSMutableArray array];
            for (NSUInteger c = 0; c <= maxCol && c < 200; c++) [parts addObject:CSVCell(self.cells[@(c)] ?: @"")];
            [self.out appendFormat:@"%@\n", [parts componentsJoinedByString:@","]];
            self.rows++;
        }
        self.cells = nil;
    }
}
@end

@interface CMODFReader : NSObject <NSXMLParserDelegate>
@property (strong, nonatomic) NSMutableString *out;
@property (nonatomic) NSInteger cellDepth, slide;
@end
@implementation CMODFReader
- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q attributes:(NSDictionary *)attrs {
    if ([name isEqualToString:@"table:table"] && attrs[@"table:name"]) [self.out appendFormat:@"\n## %@\n", attrs[@"table:name"]];
    else if ([name isEqualToString:@"table:table-cell"]) self.cellDepth++;
    else if ([name isEqualToString:@"draw:page"]) [self.out appendFormat:@"\n--- Slide %ld ---\n", (long)++self.slide];
    else if ([name isEqualToString:@"text:tab"]) [self.out appendString:@"\t"];
    else if ([name isEqualToString:@"text:line-break"]) [self.out appendString:@"\n"];
    else if ([name isEqualToString:@"text:s"]) {
        NSInteger count = MIN(MAX([attrs[@"text:c"] integerValue], 1), 50);
        [self.out appendString:[@"" stringByPaddingToLength:count withString:@" " startingAtIndex:0]];
    }
}
- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (self.out.length < kMaxOutChars) [self.out appendString:string];
}
- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)name namespaceURI:(NSString *)ns qualifiedName:(NSString *)q {
    if ([name isEqualToString:@"text:p"] || [name isEqualToString:@"text:h"]) [self.out appendString:self.cellDepth > 0 ? @" " : @"\n"];
    else if ([name isEqualToString:@"table:table-cell"]) { self.cellDepth = MAX(0, self.cellDepth - 1); [self.out appendString:@" | "]; }
    else if ([name isEqualToString:@"table:table-row"]) [self.out appendString:@"\n"];
}
@end

#pragma mark - readers

static NSString *XLSXText(NSData *data) {
    NSArray *dir = ZipDirectory(data);
    if (!dir) return nil;
    NSMutableArray *shared = [NSMutableArray array];
    NSDictionary *sst = ZipFind(dir, @"xl/sharedStrings.xml");
    NSData *sstXML = sst ? ZipExtract(data, sst) : nil;
    if (sstXML) {
        CMSharedStrings *c = [[CMSharedStrings alloc] init];
        c.strings = shared;
        NSXMLParser *p = [[NSXMLParser alloc] initWithData:sstXML];
        p.delegate = c;
        [p parse];
    }
    NSMutableArray *sheets = [NSMutableArray array];   // @{name, path}
    NSDictionary *wbEntry = ZipFind(dir, @"xl/workbook.xml"), *relEntry = ZipFind(dir, @"xl/_rels/workbook.xml.rels");
    NSData *wb = wbEntry ? ZipExtract(data, wbEntry) : nil, *rels = relEntry ? ZipExtract(data, relEntry) : nil;
    if (wb && rels) {
        NSMutableDictionary *targets = [NSMutableDictionary dictionary];
        for (NSDictionary *r in XMLAttrs(rels, @"Relationship")) if (r[@"Id"] && r[@"Target"]) targets[r[@"Id"]] = r[@"Target"];
        for (NSDictionary *s in XMLAttrs(wb, @"sheet")) {
            NSString *target = targets[s[@"r:id"] ?: @""];
            if (!target) continue;
            NSString *path = [target hasPrefix:@"/"] ? [target substringFromIndex:1] : [@"xl/" stringByAppendingString:target];
            [sheets addObject:@{ @"name": s[@"name"] ?: @"Sheet", @"path": path }];
        }
    }
    if (sheets.count == 0) {
        for (NSDictionary *e in dir) {
            NSString *n = e[@"name"];
            if ([n hasPrefix:@"xl/worksheets/"] && [n hasSuffix:@".xml"]) [sheets addObject:@{ @"name": n.lastPathComponent.stringByDeletingPathExtension, @"path": n }];
        }
    }
    if (sheets.count == 0) return nil;
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < sheets.count && i < 40 && out.length < kMaxOutChars; i++) {
        NSDictionary *entry = ZipFind(dir, sheets[i][@"path"]);
        NSData *xml = entry ? ZipExtract(data, entry) : nil;
        if (!xml) continue;
        [out appendFormat:@"## %@\n", sheets[i][@"name"]];
        CMSheetReader *r = [[CMSheetReader alloc] init];
        r.shared = shared;
        r.out = out;
        NSXMLParser *p = [[NSXMLParser alloc] initWithData:xml];
        p.delegate = r;
        [p parse];
        [out appendString:@"\n"];
    }
    return out.length ? [out copy] : nil;
}

static NSString *ODFText(NSData *data) {
    NSArray *dir = ZipDirectory(data);
    NSDictionary *entry = dir ? ZipFind(dir, @"content.xml") : nil;
    NSData *xml = entry ? ZipExtract(data, entry) : nil;
    if (!xml) return nil;
    CMODFReader *r = [[CMODFReader alloc] init];
    r.out = [NSMutableString string];
    NSXMLParser *p = [[NSXMLParser alloc] initWithData:xml];
    p.delegate = r;
    [p parse];
    return CleanLines(r.out);
}

static NSString *EPUBText(NSData *data) {
    NSArray *dir = ZipDirectory(data);
    if (!dir) return nil;
    NSMutableString *out = [NSMutableString string];
    NSUInteger used = 0;
    for (NSDictionary *e in dir) {
        NSString *n = ((NSString *)e[@"name"]).lowercaseString;
        if (!([n hasSuffix:@".xhtml"] || [n hasSuffix:@".html"] || [n hasSuffix:@".htm"])) continue;
        if (++used > 500 || out.length > kMaxOutChars) break;
        NSData *d = ZipExtract(data, e);
        NSString *html = d ? DecodeText(d) : nil;
        if (!html) continue;
        NSString *text = CleanLines(StripHTML(html));
        if (text.length) [out appendFormat:@"%@\n\n", text];
    }
    return out.length ? [out copy] : nil;
}

static NSString *RTFText(NSData *data) {
    NSString *s = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    if (s.length < 6 || ![s hasPrefix:@"{\\rtf"]) return nil;
    NSSet *skipWords = [NSSet setWithObjects:@"fonttbl", @"colortbl", @"stylesheet", @"info", @"pict", @"header", @"footer", @"generator",
                        @"themedata", @"colorschememapping", @"latentstyles", @"datastore", @"object", @"fldinst", @"bkmkstart", @"bkmkend", nil];
    NSMutableString *out = [NSMutableString string];
    NSMutableArray<NSNumber *> *stack = [NSMutableArray array];
    BOOL skip = NO;
    NSUInteger i = 0, n = s.length;
    while (i < n && out.length < kMaxOutChars) {
        unichar c = [s characterAtIndex:i++];
        if (c == '{') { [stack addObject:@(skip)]; continue; }
        if (c == '}') { if (stack.count) { skip = stack.lastObject.boolValue; [stack removeLastObject]; } continue; }
        if (c == '\\') {
            if (i >= n) break;
            unichar d = [s characterAtIndex:i];
            if (d == '\\' || d == '{' || d == '}') { if (!skip) [out appendFormat:@"%C", d]; i++; continue; }
            if (d == '*') { skip = YES; i++; continue; }
            if (d == '\'') {
                if (i + 2 < n) {
                    unsigned v = 0;
                    if ([[NSScanner scannerWithString:[s substringWithRange:NSMakeRange(i + 1, 2)]] scanHexInt:&v] && !skip) {
                        uint8_t byte = (uint8_t)v;
                        NSString *ch = [[NSString alloc] initWithBytes:&byte length:1 encoding:NSWindowsCP1252StringEncoding];
                        if (ch) [out appendString:ch];
                    }
                }
                i += 3;
                continue;
            }
            NSUInteger start = i;
            while (i < n && (([s characterAtIndex:i] | 0x20) >= 'a' && ([s characterAtIndex:i] | 0x20) <= 'z')) i++;
            NSString *word = [s substringWithRange:NSMakeRange(start, i - start)];
            long param = 0; BOOL hasParam = NO;
            NSUInteger ps = i;
            if (i < n && [s characterAtIndex:i] == '-') i++;
            while (i < n && [s characterAtIndex:i] >= '0' && [s characterAtIndex:i] <= '9') i++;
            if (i > ps) { param = [[s substringWithRange:NSMakeRange(ps, i - ps)] longLongValue]; hasParam = YES; }
            if (i < n && [s characterAtIndex:i] == ' ') i++;
            if (word.length == 0) continue;
            if ([skipWords containsObject:word]) skip = YES;
            else if (skip) continue;
            else if ([word isEqualToString:@"par"] || [word isEqualToString:@"line"] || [word isEqualToString:@"sect"]) [out appendString:@"\n"];
            else if ([word isEqualToString:@"tab"]) [out appendString:@"\t"];
            else if ([word isEqualToString:@"cell"]) [out appendString:@" | "];
            else if ([word isEqualToString:@"row"]) [out appendString:@"\n"];
            else if ([word isEqualToString:@"u"] && hasParam) {
                if (param < 0) param += 65536;
                [out appendFormat:@"%C", (unichar)param];
                if (i < n && [s characterAtIndex:i] != '\\' && [s characterAtIndex:i] != '{' && [s characterAtIndex:i] != '}') i++;   // the fallback character
            }
            continue;
        }
        if (skip || c == '\r' || c == '\n') continue;
        [out appendFormat:@"%C", c];
    }
    return CleanLines(out);
}

static NSString *TarText(NSData *tar) {
    const uint8_t *b = tar.bytes;
    NSUInteger n = tar.length, pos = 0, listed = 0, textUsed = 0;
    NSMutableString *list = [NSMutableString string], *bodies = [NSMutableString string];
    while (pos + 512 <= n && listed < 2000) {
        BOOL empty = YES;
        for (NSUInteger i = 0; i < 512; i++) if (b[pos + i]) { empty = NO; break; }
        if (empty) break;
        char name[101] = {0}, prefix[156] = {0}, sizeField[13] = {0};
        memcpy(name, b + pos, 100);
        memcpy(sizeField, b + pos + 124, 12);
        char type = (char)b[pos + 156];
        if (memcmp(b + pos + 257, "ustar", 5) == 0) memcpy(prefix, b + pos + 345, 155);
        unsigned long long size = strtoull(sizeField, NULL, 8);
        NSString *path = [NSString stringWithUTF8String:name] ?: @"?";
        if (prefix[0]) path = [NSString stringWithFormat:@"%@/%@", [NSString stringWithUTF8String:prefix] ?: @"", path];
        pos += 512;
        if (size > n - pos) size = n - pos;
        if (type == '0' || type == 0) {
            listed++;
            [list appendFormat:@"%@ (%llu bytes)\n", path, size];
            if (size > 0 && size <= 300000 && textUsed < 2000000) {
                NSString *text = DecodeText([tar subdataWithRange:NSMakeRange(pos, (NSUInteger)size)]);
                if (text) { [bodies appendFormat:@"\n--- %@ ---\n%@\n", path, text]; textUsed += text.length; }
            }
        } else if (type == '5') { listed++; [list appendFormat:@"%@\n", path]; }
        pos += (NSUInteger)((size + 511) / 512) * 512;
    }
    if (list.length == 0) return nil;
    return [NSString stringWithFormat:@"[TAR archive]\nFiles:\n%@%@", list, bodies];
}

static BOOL LooksLikeTar(NSData *d) {
    return d.length >= 512 && memcmp((const uint8_t *)d.bytes + 257, "ustar", 5) == 0;
}

static NSString *HexHead(NSData *d, NSUInteger count) {
    NSMutableString *s = [NSMutableString string];
    const uint8_t *b = d.bytes;
    for (NSUInteger i = 0; i < MIN(count, d.length); i++) [s appendFormat:@"%02X ", b[i]];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

static NSString *PrintableStrings(NSData *d, NSUInteger maxScan, NSUInteger maxChars) {
    const uint8_t *b = d.bytes;
    NSUInteger n = MIN(d.length, maxScan);
    NSMutableString *out = [NSMutableString string];
    NSString *last = nil;
    NSUInteger start = NSNotFound;
    for (NSUInteger i = 0; i <= n && out.length < maxChars; i++) {
        BOOL ok = i < n && ((b[i] >= 0x20 && b[i] < 0x7F) || b[i] == '\t');
        if (ok) { if (start == NSNotFound) start = i; continue; }
        if (start != NSNotFound && i - start >= 6) {
            NSString *run = [[NSString alloc] initWithBytes:b + start length:MIN(i - start, (NSUInteger)300) encoding:NSASCIIStringEncoding];
            if (run && ![run isEqualToString:last]) { [out appendFormat:@"%@\n", run]; last = run; }
        }
        start = NSNotFound;
    }
    NSMutableString *wide = [NSMutableString string];
    start = NSNotFound;
    for (NSUInteger i = 0; i + 1 <= n && wide.length < maxChars / 2; i += 2) {
        BOOL ok = i + 1 < n && b[i + 1] == 0 && b[i] >= 0x20 && b[i] < 0x7F;
        if (ok) { if (start == NSNotFound) start = i; continue; }
        if (start != NSNotFound && (i - start) / 2 >= 6) {
            NSMutableString *run = [NSMutableString string];
            for (NSUInteger k = start; k < i && run.length < 300; k += 2) [run appendFormat:@"%c", b[k]];
            [wide appendFormat:@"%@\n", run];
        }
        start = NSNotFound;
    }
    if (wide.length) [out appendFormat:@"%@%@", out.length ? @"\n(UTF-16 text)\n" : @"", wide];
    return out;
}

static NSString *SQLiteText(NSData *data) {
    if (data.length < 100 || memcmp(data.bytes, "SQLite format 3", 15) != 0) return nil;
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.sqlite", [[NSUUID UUID] UUIDString]]];
    if (![data writeToFile:tmp options:NSDataWritingAtomic error:nil]) return nil;
    sqlite3 *db = NULL;
    NSMutableString *out = nil;
    if (sqlite3_open_v2(tmp.fileSystemRepresentation, &db, SQLITE_OPEN_READONLY, NULL) == SQLITE_OK) {
        out = [NSMutableString stringWithString:@"[SQLite database]\n"];
        NSMutableArray *tables = [NSMutableArray array];
        sqlite3_stmt *st = NULL;
        if (sqlite3_prepare_v2(db, "SELECT type,name,sql FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type DESC, name", -1, &st, NULL) == SQLITE_OK) {
            while (sqlite3_step(st) == SQLITE_ROW && tables.count < 80) {
                const char *type = (const char *)sqlite3_column_text(st, 0), *name = (const char *)sqlite3_column_text(st, 1), *sql = (const char *)sqlite3_column_text(st, 2);
                if (!type || !name) continue;
                [out appendFormat:@"\n%s %s\n%s\n", type, name, sql ?: ""];
                if (strcmp(type, "table") == 0) [tables addObject:[NSString stringWithUTF8String:name] ?: @""];
            }
        }
        sqlite3_finalize(st);
        for (NSString *table in tables) {
            if (out.length > kMaxOutChars) break;
            NSString *quoted = [table stringByReplacingOccurrencesOfString:@"\"" withString:@"\"\""];
            sqlite3_stmt *cs = NULL;
            long long count = -1;
            if (sqlite3_prepare_v2(db, [[NSString stringWithFormat:@"SELECT COUNT(*) FROM \"%@\"", quoted] UTF8String], -1, &cs, NULL) == SQLITE_OK && sqlite3_step(cs) == SQLITE_ROW) count = sqlite3_column_int64(cs, 0);
            sqlite3_finalize(cs);
            [out appendFormat:@"\n## %@ (%lld rows; the first 25)\n", table, count];
            sqlite3_stmt *rs = NULL;
            if (sqlite3_prepare_v2(db, [[NSString stringWithFormat:@"SELECT * FROM \"%@\" LIMIT 25", quoted] UTF8String], -1, &rs, NULL) == SQLITE_OK) {
                int cols = sqlite3_column_count(rs);
                NSMutableArray *head = [NSMutableArray array];
                for (int c = 0; c < cols; c++) [head addObject:CSVCell([NSString stringWithUTF8String:sqlite3_column_name(rs, c) ?: ""] ?: @"")];
                [out appendFormat:@"%@\n", [head componentsJoinedByString:@","]];
                while (sqlite3_step(rs) == SQLITE_ROW) {
                    NSMutableArray *row = [NSMutableArray array];
                    for (int c = 0; c < cols; c++) {
                        NSString *cell;
                        if (sqlite3_column_type(rs, c) == SQLITE_BLOB) cell = [NSString stringWithFormat:@"<blob %d bytes>", sqlite3_column_bytes(rs, c)];
                        else {
                            const char *t = (const char *)sqlite3_column_text(rs, c);
                            cell = t ? ([NSString stringWithUTF8String:t] ?: @"?") : @"NULL";
                            if (cell.length > 200) cell = [[cell substringToIndex:200] stringByAppendingString:@"..."];
                        }
                        [row addObject:CSVCell(cell)];
                    }
                    [out appendFormat:@"%@\n", [row componentsJoinedByString:@","]];
                }
            }
            sqlite3_finalize(rs);
        }
    }
    if (db) sqlite3_close(db);
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
    return out.length ? [out copy] : nil;
}

static NSString *SignatureDescription(NSData *d) {
    if (d.length < 4) return nil;
    const uint8_t *b = d.bytes;
    if (b[0] == 'P' && b[1] == 'K') return @"ZIP container (ZIP, APK, JAR, IPA, Office, ODF, EPUB ...)";
    if (memcmp(b, "%PDF", 4) == 0) return @"PDF";
    if (b[0] == 'M' && b[1] == 'Z') return @"Windows executable (PE: EXE / DLL / SYS)";
    if (b[0] == 0x7F && b[1] == 'E' && b[2] == 'L' && b[3] == 'F') return @"ELF executable";
    if (memcmp(b, "Rar!", 4) == 0) return @"RAR archive";
    if (b[0] == 0x37 && b[1] == 0x7A && b[2] == 0xBC && b[3] == 0xAF) return @"7-Zip archive";
    if (b[0] == 0x1F && b[1] == 0x8B) return @"gzip";
    if (b[0] == 0xD0 && b[1] == 0xCF && b[2] == 0x11 && b[3] == 0xE0) return @"OLE2 compound file (old Office DOC / XLS / PPT, MSI, MSG ...)";
    if (memcmp(b, "8BPS", 4) == 0) return @"Photoshop document (PSD)";
    if (memcmp(b, "%!PS", 4) == 0) return @"PostScript / EPS";
    if (memcmp(b, "AC10", 4) == 0) return @"AutoCAD drawing (DWG)";
    if (memcmp(b, "SQLi", 4) == 0) return @"SQLite database";
    if (memcmp(b, "wOFF", 4) == 0 || memcmp(b, "wOF2", 4) == 0) return @"Web font (WOFF)";
    if (memcmp(b, "OTTO", 4) == 0 || (b[0] == 0 && b[1] == 1 && b[2] == 0 && b[3] == 0)) return @"Font (OpenType / TrueType)";
    if (memcmp(b, "RIFF", 4) == 0) return @"RIFF container (AVI, WAV, WEBP)";
    if (b[0] == 0x1A && b[1] == 0x45 && b[2] == 0xDF && b[3] == 0xA3) return @"Matroska / WebM video";
    if (b[0] == 'd' && b[1] == '8' && b[2] == ':') return @"Bencoded data (a .torrent file)";
    return nil;
}

static NSString *FontNames(NSData *data) {
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)data);
    if (!provider) return nil;
    CGFontRef font = CGFontCreateWithDataProvider(provider);
    CGDataProviderRelease(provider);
    if (!font) return nil;
    NSString *full = CFBridgingRelease(CGFontCopyFullName(font));
    NSString *ps = CFBridgingRelease(CGFontCopyPostScriptName(font));
    CGFontRelease(font);
    if (full.length == 0 && ps.length == 0) return nil;
    return [NSString stringWithFormat:@"Font: %@ (PostScript name: %@)", full ?: @"?", ps ?: @"?"];
}

@implementation FileReader

+ (BOOL)isBinaryExtension:(NSString *)ext {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithObjects:@"doc", @"xls", @"ppt", @"msg", @"pst", @"ost", @"mdb", @"accdb", @"exe", @"msi", @"apk", @"dmg", @"iso", @"bin",
               @"dll", @"sys", @"torrent", @"ttf", @"otf", @"woff", @"woff2", @"eot", @"psd", @"ai", @"indd", @"cdr", @"dwg", @"3ds", @"blend",
               @"mb", @"max", @"c4d", @"mobi", @"azw", @"azw3", @"djvu", @"rar", @"7z", @"ipa", @"deb", @"jar", @"avi", @"mkv", @"wmv", @"flv",
               @"webm", @"pages", @"numbers", @"key", @"xlsb", nil];
    });
    return [set containsObject:ext.lowercaseString];
}

+ (NSString *)textForData:(NSData *)data extension:(NSString *)ext name:(NSString *)name {
    ext = ext.lowercaseString;
    if ([ext isEqualToString:@"xlsx"] || [ext isEqualToString:@"xlsm"]) return XLSXText(data);
    if ([@[@"ods", @"odt", @"odp", @"ott", @"ots", @"otp", @"odg"] containsObject:ext]) return ODFText(data);
    if ([ext isEqualToString:@"epub"]) return EPUBText(data);
    if ([ext isEqualToString:@"rtf"]) return RTFText(data);
    if ([ext isEqualToString:@"tar"]) return TarText(data);
    if ([ext isEqualToString:@"gz"] || [ext isEqualToString:@"tgz"]) {
        NSData *raw = InflateBytes(data.bytes, data.length, 15 + 32, 64u * 1024u * 1024u);
        if (!raw) return nil;
        if (LooksLikeTar(raw)) return TarText(raw);
        NSString *text = DecodeText(raw);
        if (text) return text;
        return [self summaryForData:raw name:[name stringByDeletingPathExtension]];
    }
    if ([@[@"sqlite", @"sqlite3", @"db", @"db3"] containsObject:ext]) {
        NSString *s = SQLiteText(data);
        return s;   // nil when it is not SQLite: the caller falls back to the summary
    }
    return nil;
}

+ (NSString *)summaryForData:(NSData *)data name:(NSString *)name {
    NSMutableString *s = [NSMutableString string];
    NSString *ext = name.pathExtension.lowercaseString;
    [s appendFormat:@"[Tệp đính kèm: %@]\n", name];
    [s appendFormat:@"Định dạng: %@\n", ext.length ? ext.uppercaseString : @"không có đuôi"];
    [s appendFormat:@"Dung lượng: %@ (%lu byte)\n", [NSByteCountFormatter stringFromByteCount:(long long)data.length countStyle:NSByteCountFormatterCountStyleFile], (unsigned long)data.length];
    if (data.length <= 64u * 1024u * 1024u) {
        uint8_t digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
        NSMutableString *hex = [NSMutableString string];
        for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
        [s appendFormat:@"SHA-256: %@\n", hex];
    }
    [s appendFormat:@"16 byte đầu: %@\n", HexHead(data, 16)];
    NSString *sig = SignatureDescription(data);
    if (sig) [s appendFormat:@"Chữ ký tệp: %@\n", sig];
    NSString *font = [@[@"ttf", @"otf", @"ttc", @"woff", @"woff2"] containsObject:ext] && data.length <= 32u * 1024u * 1024u ? FontNames(data) : nil;
    if (font) [s appendFormat:@"%@\n", font];
    NSArray *dir = data.length <= kMaxContainerBytes ? ZipDirectory(data) : nil;
    if (dir) {
        [s appendFormat:@"Nội dung gói nén (%lu mục):\n", (unsigned long)dir.count];
        for (NSUInteger i = 0; i < dir.count && i < 200; i++) [s appendFormat:@"  %@ (%@ byte)\n", dir[i][@"name"], dir[i][@"u"]];
        NSDictionary *manifest = ZipFind(dir, @"META-INF/MANIFEST.MF");
        NSData *mf = manifest ? ZipExtract(data, manifest) : nil;
        NSString *mfText = mf ? DecodeText(mf) : nil;
        if (mfText) [s appendFormat:@"\nMANIFEST.MF:\n%@\n", mfText.length > 2000 ? [mfText substringToIndex:2000] : mfText];
    }
    [s appendString:@"Lưu ý: đây là định dạng nhị phân mà ứng dụng không mở được nội dung; AI chỉ nhận được thông tin tóm tắt ở trên và các chuỗi văn bản đọc được bên trong tệp (có thể thiếu hoặc không đầy đủ).\n"];
    NSString *strings = PrintableStrings(data, 8u * 1024u * 1024u, 24000);
    if (strings.length) [s appendFormat:@"\nChuỗi đọc được:\n%@", strings];
    return s;
}

+ (NSData *)previewImageForData:(NSData *)data {
    NSArray *dir = ZipDirectory(data);
    if (!dir) return nil;
    NSArray *wanted = @[ @"quicklook/thumbnail.jpg", @"quicklook/preview.jpg", @"quicklook/thumbnail.png", @"preview.jpg", @"preview.png", @"thumbnail.jpg", @"thumbnail.png", @"docprops/thumbnail.jpeg" ];
    for (NSString *w in wanted) {
        for (NSDictionary *e in dir) {
            if ([((NSString *)e[@"name"]).lowercaseString isEqualToString:w]) {
                NSData *d = ZipExtract(data, e);
                if (d.length > 0) return d;
            }
        }
    }
    return nil;
}

@end

#import "FileWriter.h"
#import "FileBlocks.h"
#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <sqlite3.h>
#import <zlib.h>

static NSData *UTF8Data(NSString *s) { return [(s ?: @"") dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES] ?: [NSData data]; }

static NSString *XMLEsc(NSString *s) {
    NSMutableString *m = [NSMutableString stringWithString:s ?: @""];
    [m replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, m.length)];
    [m replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, m.length)];
    return m;
}

static NSString *Plain(NSString *s) {
    NSString *t = [s stringByReplacingOccurrencesOfString:@"**" withString:@""];
    t = [t stringByReplacingOccurrencesOfString:@"__" withString:@""];
    return [t stringByReplacingOccurrencesOfString:@"`" withString:@""];
}

static NSString *Trim(NSString *s) { return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]; }

#pragma mark - Markdown blocks

// Block kinds: h (level, text), li (text), tr (cells joined), p (text).
static NSArray<NSDictionary *> *MDBlocks(NSString *text) {
    NSMutableArray *blocks = [NSMutableArray array];
    NSCharacterSet *tableJunk = [NSCharacterSet characterSetWithCharactersInString:@"|-: \t"];
    for (NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = Trim(line);
        if (t.length == 0) { [blocks addObject:@{ @"t": @"gap" }]; continue; }
        if ([t hasPrefix:@"```"]) continue;
        NSUInteger hashes = 0;
        while (hashes < t.length && hashes < 6 && [t characterAtIndex:hashes] == '#') hashes++;
        if (hashes > 0 && t.length > hashes && [t characterAtIndex:hashes] == ' ') {
            [blocks addObject:@{ @"t": @"h", @"l": @(hashes), @"s": Plain(Trim([t substringFromIndex:hashes]))}];
            continue;
        }
        if ([t hasPrefix:@"- "] || [t hasPrefix:@"* "] || [t hasPrefix:@"• "]) {
            [blocks addObject:@{ @"t": @"li", @"s": Plain(Trim([t substringFromIndex:2])) }];
            continue;
        }
        if ([t hasPrefix:@"|"]) {
            if ([[t stringByTrimmingCharactersInSet:tableJunk] length] == 0) continue;   // the | --- | separator
            NSMutableArray *cells = [NSMutableArray array];
            for (NSString *c in [t componentsSeparatedByString:@"|"]) if (Trim(c).length) [cells addObject:Plain(Trim(c))];
            [blocks addObject:@{ @"t": @"tr", @"s": [cells componentsJoinedByString:@"  |  "] }];
            continue;
        }
        [blocks addObject:@{ @"t": @"p", @"s": Plain(t) }];
    }
    return blocks;
}

#pragma mark - PDF

static NSData *PDFFromText(NSString *text) {
    NSArray *blocks = MDBlocks(text);
    NSMutableAttributedString *att = [[NSMutableAttributedString alloc] init];
    UIColor *ink = [UIColor blackColor];
    for (NSDictionary *b in blocks) {
        NSString *kind = b[@"t"];
        if ([kind isEqualToString:@"gap"]) continue;
        UIFont *font = [UIFont systemFontOfSize:11];
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.paragraphSpacing = 5;
        ps.lineSpacing = 2;
        NSString *line = b[@"s"];
        if ([kind isEqualToString:@"h"]) {
            NSInteger level = [b[@"l"] integerValue];
            CGFloat size = level == 1 ? 22 : level == 2 ? 17 : level == 3 ? 14 : 12;
            font = [UIFont boldSystemFontOfSize:size];
            ps.paragraphSpacingBefore = level == 1 ? 6 : 10;
            ps.paragraphSpacing = 6;
        } else if ([kind isEqualToString:@"li"]) {
            line = [@"•  " stringByAppendingString:line];
            ps.headIndent = 16;
            ps.paragraphSpacing = 3;
        }
        [att appendAttributedString:[[NSAttributedString alloc] initWithString:[line stringByAppendingString:@"\n"]
                                                                    attributes:@{ NSFontAttributeName: font, NSParagraphStyleAttributeName: ps, NSForegroundColorAttributeName: ink }]];
    }
    if (att.length == 0) return nil;
    CGRect page = CGRectMake(0, 0, 595.2, 841.8);
    CGFloat margin = 54;
    CGSize box = CGSizeMake(page.size.width - 2 * margin, page.size.height - 2 * margin);
    NSTextStorage *storage = [[NSTextStorage alloc] initWithAttributedString:att];
    NSLayoutManager *layout = [[NSLayoutManager alloc] init];
    [storage addLayoutManager:layout];
    UIGraphicsPDFRenderer *renderer = [[UIGraphicsPDFRenderer alloc] initWithBounds:page];
    return [renderer PDFDataWithActions:^(UIGraphicsPDFRendererContext *ctx) {
        NSUInteger pages = 0;
        while (pages < 400) {
            NSTextContainer *container = [[NSTextContainer alloc] initWithSize:box];
            container.lineFragmentPadding = 0;
            [layout addTextContainer:container];
            NSRange glyphs = [layout glyphRangeForTextContainer:container];
            if (glyphs.length == 0 && pages > 0) break;
            [ctx beginPage];
            [layout drawGlyphsForGlyphRange:glyphs atPoint:CGPointMake(margin, margin)];
            pages++;
            if (NSMaxRange(glyphs) >= layout.numberOfGlyphs) break;
        }
    }];
}

#pragma mark - RTF

static NSString *RTFEscape(NSString *s) {
    NSMutableString *out = [NSMutableString string];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '\\' || c == '{' || c == '}') [out appendFormat:@"\\%C", c];
        else if (c < 0x80) [out appendFormat:@"%C", c];
        else [out appendFormat:@"\\u%d?", (int)(int16_t)c];
    }
    return out;
}

static NSData *RTFFromText(NSString *text) {
    NSMutableString *r = [NSMutableString stringWithString:@"{\\rtf1\\ansi\\ansicpg1252\\deff0\\uc1{\\fonttbl{\\f0\\fswiss Arial;}}\\viewkind4\\pard\\f0\\fs22\n"];
    BOOL any = NO;
    for (NSDictionary *b in MDBlocks(text)) {
        NSString *kind = b[@"t"];
        if ([kind isEqualToString:@"gap"]) continue;
        any = YES;
        NSString *line = RTFEscape(b[@"s"]);
        if ([kind isEqualToString:@"h"]) {
            NSInteger level = [b[@"l"] integerValue];
            [r appendFormat:@"{\\b\\fs%d %@}\\par\\par\n", level == 1 ? 40 : level == 2 ? 32 : 26, line];
        } else if ([kind isEqualToString:@"li"]) {
            [r appendFormat:@"\\li360\\fi-240 \\u8226?\\tab %@\\par\\pard\\f0\\fs22\n", line];
        } else {
            [r appendFormat:@"%@\\par\n", line];
        }
    }
    if (!any) return nil;
    [r appendString:@"}"];
    return [r dataUsingEncoding:NSASCIIStringEncoding allowLossyConversion:YES];
}

#pragma mark - ODT / ODS

static NSString *const kODFNS = @"xmlns:office=\"urn:oasis:names:tc:opendocument:xmlns:office:1.0\" xmlns:text=\"urn:oasis:names:tc:opendocument:xmlns:text:1.0\" xmlns:table=\"urn:oasis:names:tc:opendocument:xmlns:table:1.0\" office:version=\"1.2\"";

static NSData *ODFPackage(NSString *mime, NSString *contentXML) {
    NSString *manifest = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<manifest:manifest xmlns:manifest=\"urn:oasis:names:tc:opendocument:xmlns:manifest:1.0\" manifest:version=\"1.2\">"
        @"<manifest:file-entry manifest:full-path=\"/\" manifest:media-type=\"%@\"/>"
        @"<manifest:file-entry manifest:full-path=\"content.xml\" manifest:media-type=\"text/xml\"/></manifest:manifest>", mime];
    return [FileBlocks zipDataWithEntries:@[
        @{ @"name": @"mimetype", @"data": UTF8Data(mime) },
        @{ @"name": @"META-INF/manifest.xml", @"data": UTF8Data(manifest) },
        @{ @"name": @"content.xml", @"data": UTF8Data(contentXML) } ]];
}

static NSData *ODTFromText(NSString *text) {
    NSMutableString *body = [NSMutableString string];
    BOOL inList = NO, any = NO;
    for (NSDictionary *b in MDBlocks(text)) {
        NSString *kind = b[@"t"];
        BOOL isLi = [kind isEqualToString:@"li"];
        if (inList && !isLi) { [body appendString:@"</text:list>"]; inList = NO; }
        if ([kind isEqualToString:@"gap"]) continue;
        any = YES;
        if ([kind isEqualToString:@"h"]) [body appendFormat:@"<text:h text:outline-level=\"%ld\">%@</text:h>", (long)MIN(MAX([b[@"l"] integerValue], 1), 6), XMLEsc(b[@"s"])];
        else if (isLi) {
            if (!inList) { [body appendString:@"<text:list>"]; inList = YES; }
            [body appendFormat:@"<text:list-item><text:p>%@</text:p></text:list-item>", XMLEsc(b[@"s"])];
        } else [body appendFormat:@"<text:p>%@</text:p>", XMLEsc(b[@"s"])];
    }
    if (inList) [body appendString:@"</text:list>"];
    if (!any) return nil;
    NSString *xml = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<office:document-content %@><office:body><office:text>%@</office:text></office:body></office:document-content>", kODFNS, body];
    return ODFPackage(@"application/vnd.oasis.opendocument.text", xml);
}

static NSArray<NSString *> *CSVSplit(NSString *line) {
    NSMutableArray *cells = [NSMutableArray array];
    NSMutableString *cur = [NSMutableString string];
    BOOL quoted = NO;
    for (NSUInteger i = 0; i < line.length; i++) {
        unichar c = [line characterAtIndex:i];
        if (quoted) {
            if (c == '"') {
                if (i + 1 < line.length && [line characterAtIndex:i + 1] == '"') { [cur appendString:@"\""]; i++; }
                else quoted = NO;
            } else [cur appendFormat:@"%C", c];
        } else if (c == '"') quoted = YES;
        else if (c == ',') { [cells addObject:[cur copy]]; [cur setString:@""]; }
        else [cur appendFormat:@"%C", c];
    }
    [cells addObject:[cur copy]];
    return cells;
}

static NSData *ODSFromText(NSString *text) {
    NSMutableString *body = [NSMutableString string];
    BOOL open = NO, any = NO;
    NSUInteger sheetCount = 0;
    for (NSString *line in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *t = Trim(line);
        if ([t hasPrefix:@"## "]) {
            if (open) [body appendString:@"</table:table>"];
            [body appendFormat:@"<table:table table:name=\"%@\">", XMLEsc(Trim([t substringFromIndex:3]))];
            open = YES; sheetCount++;
            continue;
        }
        if (t.length == 0 || [t hasPrefix:@"```"]) continue;
        if (!open) { [body appendFormat:@"<table:table table:name=\"Sheet%lu\">", (unsigned long)++sheetCount]; open = YES; }
        [body appendString:@"<table:table-row>"];
        for (NSString *cell in CSVSplit(line)) {
            NSString *v = Trim(cell);
            char *end = NULL;
            double d = v.length ? strtod(v.UTF8String, &end) : 0;
            BOOL numeric = v.length && end && *end == '\0' && ![v hasPrefix:@"="];
            if (numeric) [body appendFormat:@"<table:table-cell office:value-type=\"float\" office:value=\"%@\"><text:p>%@</text:p></table:table-cell>", XMLEsc(v), XMLEsc(v)];
            else [body appendFormat:@"<table:table-cell office:value-type=\"string\"><text:p>%@</text:p></table:table-cell>", XMLEsc(cell)];
            (void)d;
        }
        [body appendString:@"</table:table-row>"];
        any = YES;
    }
    if (open) [body appendString:@"</table:table>"];
    if (!any) return nil;
    NSString *xml = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<office:document-content %@><office:body><office:spreadsheet>%@</office:spreadsheet></office:body></office:document-content>", kODFNS, body];
    return ODFPackage(@"application/vnd.oasis.opendocument.spreadsheet", xml);
}

#pragma mark - EPUB

static NSData *EPUBFromText(NSString *text, NSString *fileName) {
    NSMutableArray<NSMutableString *> *chapters = [NSMutableArray array];
    NSMutableArray<NSString *> *titles = [NSMutableArray array];
    NSString *bookTitle = nil;
    BOOL inList = NO;
    NSMutableString *cur = nil;
    for (NSDictionary *b in MDBlocks(text)) {
        NSString *kind = b[@"t"];
        BOOL isLi = [kind isEqualToString:@"li"];
        if (inList && !isLi) { [cur appendString:@"</ul>\n"]; inList = NO; }
        if ([kind isEqualToString:@"gap"]) continue;
        BOOL newChapter = [kind isEqualToString:@"h"] && [b[@"l"] integerValue] == 1;
        if (newChapter || !cur) {
            if (chapters.count >= 80) break;
            cur = [NSMutableString string];
            [chapters addObject:cur];
            [titles addObject:newChapter ? b[@"s"] : (fileName ?: @"Book")];
        }
        if ([kind isEqualToString:@"h"]) {
            if (!bookTitle) bookTitle = b[@"s"];
            [cur appendFormat:@"<h%ld>%@</h%ld>\n", (long)MIN([b[@"l"] integerValue], 6), XMLEsc(b[@"s"]), (long)MIN([b[@"l"] integerValue], 6)];
        } else if (isLi) {
            if (!inList) { [cur appendString:@"<ul>\n"]; inList = YES; }
            [cur appendFormat:@"<li>%@</li>\n", XMLEsc(b[@"s"])];
        } else [cur appendFormat:@"<p>%@</p>\n", XMLEsc(b[@"s"])];
    }
    if (inList) [cur appendString:@"</ul>\n"];
    if (chapters.count == 0) return nil;
    NSString *title = bookTitle ?: (fileName ?: @"Book");
    NSMutableArray *entries = [NSMutableArray array];
    [entries addObject:@{ @"name": @"mimetype", @"data": UTF8Data(@"application/epub+zip") }];
    [entries addObject:@{ @"name": @"META-INF/container.xml", @"data": UTF8Data(
        @"<?xml version=\"1.0\"?>\n<container version=\"1.0\" xmlns=\"urn:oasis:names:tc:opendocument:xmlns:container\"><rootfiles>"
        @"<rootfile full-path=\"OEBPS/content.opf\" media-type=\"application/oebps-package+xml\"/></rootfiles></container>") }];
    NSMutableString *manifest = [NSMutableString stringWithString:@"<item id=\"nav\" href=\"nav.xhtml\" media-type=\"application/xhtml+xml\" properties=\"nav\"/>\n"];
    NSMutableString *spine = [NSMutableString string], *toc = [NSMutableString string];
    for (NSUInteger i = 0; i < chapters.count; i++) {
        NSString *file = [NSString stringWithFormat:@"chapter%lu.xhtml", (unsigned long)i + 1];
        NSString *xhtml = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><meta charset=\"utf-8\"/><title>%@</title></head><body>\n%@</body></html>", XMLEsc(titles[i]), chapters[i]];
        [entries addObject:@{ @"name": [@"OEBPS/" stringByAppendingString:file], @"data": UTF8Data(xhtml) }];
        [manifest appendFormat:@"<item id=\"c%lu\" href=\"%@\" media-type=\"application/xhtml+xml\"/>\n", (unsigned long)i + 1, file];
        [spine appendFormat:@"<itemref idref=\"c%lu\"/>\n", (unsigned long)i + 1];
        [toc appendFormat:@"<li><a href=\"%@\">%@</a></li>\n", file, XMLEsc(titles[i])];
    }
    NSString *nav = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE html>\n<html xmlns=\"http://www.w3.org/1999/xhtml\" xmlns:epub=\"http://www.idpf.org/2007/ops\"><head><meta charset=\"utf-8\"/><title>%@</title></head><body><nav epub:type=\"toc\"><ol>\n%@</ol></nav></body></html>", XMLEsc(title), toc];
    [entries addObject:@{ @"name": @"OEBPS/nav.xhtml", @"data": UTF8Data(nav) }];
    NSString *opf = [NSString stringWithFormat:@"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<package xmlns=\"http://www.idpf.org/2007/opf\" version=\"3.0\" unique-identifier=\"bid\"><metadata xmlns:dc=\"http://purl.org/dc/elements/1.1/\"><dc:identifier id=\"bid\">urn:uuid:%@</dc:identifier><dc:title>%@</dc:title><dc:language>vi</dc:language><meta property=\"dcterms:modified\">2026-01-01T00:00:00Z</meta></metadata><manifest>\n%@</manifest><spine>\n%@</spine></package>", [[NSUUID UUID] UUIDString], XMLEsc(title), manifest, spine];
    [entries addObject:@{ @"name": @"OEBPS/content.opf", @"data": UTF8Data(opf) }];
    return [FileBlocks zipDataWithEntries:entries];
}

#pragma mark - TAR / GZ

static void PutOctal(uint8_t *dst, NSUInteger width, unsigned long long value) {
    char buf[32];
    snprintf(buf, sizeof buf, "%0*llo", (int)width - 1, value);
    memset(dst, 0, width);
    memcpy(dst, buf, MIN(strlen(buf), width - 1));
}

static NSData *TarFromEntries(NSArray<NSDictionary *> *entries) {
    if (entries.count == 0) return nil;
    NSMutableData *out = [NSMutableData data];
    unsigned long long now = (unsigned long long)[[NSDate date] timeIntervalSince1970];
    for (NSDictionary *e in entries) {
        NSData *data = e[@"data"];
        NSString *name = e[@"name"];
        if (![data isKindOfClass:[NSData class]] || ![name isKindOfClass:[NSString class]]) continue;
        NSData *nameBytes = UTF8Data(name);
        uint8_t header[512];
        memset(header, 0, sizeof header);
        memcpy(header, nameBytes.bytes, MIN(nameBytes.length, (NSUInteger)100));
        PutOctal(header + 100, 8, 0644);
        PutOctal(header + 108, 8, 0);
        PutOctal(header + 116, 8, 0);
        PutOctal(header + 124, 12, data.length);
        PutOctal(header + 136, 12, now);
        memset(header + 148, ' ', 8);
        header[156] = '0';
        memcpy(header + 257, "ustar", 5);
        header[262] = 0;
        header[263] = '0'; header[264] = '0';
        unsigned sum = 0;
        for (int i = 0; i < 512; i++) sum += header[i];
        snprintf((char *)header + 148, 8, "%06o", sum);
        header[154] = 0; header[155] = ' ';
        [out appendBytes:header length:512];
        [out appendData:data];
        NSUInteger pad = (512 - data.length % 512) % 512;
        if (pad) { uint8_t zeros[512] = {0}; [out appendBytes:zeros length:pad]; }
    }
    uint8_t end[1024] = {0};
    [out appendBytes:end length:1024];
    return out;
}

static NSData *GzipData(NSData *input) {
    if (input.length == 0 || input.length > UINT_MAX) return nil;
    z_stream zs;
    memset(&zs, 0, sizeof zs);
    if (deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 31, 8, Z_DEFAULT_STRATEGY) != Z_OK) return nil;
    uLong bound = deflateBound(&zs, (uLong)input.length) + 32;
    NSMutableData *out = [NSMutableData dataWithLength:bound];
    zs.next_in = (Bytef *)input.bytes;
    zs.avail_in = (uInt)input.length;
    zs.next_out = out.mutableBytes;
    zs.avail_out = (uInt)bound;
    int rc = deflate(&zs, Z_FINISH);
    NSUInteger produced = bound - zs.avail_out;
    deflateEnd(&zs);
    if (rc != Z_STREAM_END) return nil;
    out.length = produced;
    return out;
}

#pragma mark - SQLite

static NSData *SQLiteFromScript(NSString *script) {
    if (Trim(script).length == 0) return nil;
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.sqlite", [[NSUUID UUID] UUIDString]]];
    sqlite3 *db = NULL;
    NSData *result = nil;
    if (sqlite3_open_v2(tmp.fileSystemRepresentation, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, NULL) == SQLITE_OK) {
        char *err = NULL;
        int rc = sqlite3_exec(db, script.UTF8String, NULL, NULL, &err);
        if (err) sqlite3_free(err);
        sqlite3_close(db);
        db = NULL;
        if (rc == SQLITE_OK) result = [NSData dataWithContentsOfFile:tmp];
    }
    if (db) sqlite3_close(db);
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:nil];
    return result;
}

@implementation FileWriter

+ (NSData *)dataForName:(NSString *)name body:(NSString *)body {
    NSString *lower = name.lowercaseString;
    NSString *ext = lower.pathExtension;
    NSString *clean = body ?: @"";
    NSString *title = [name stringByDeletingPathExtension];
    if ([ext isEqualToString:@"pdf"]) return PDFFromText(clean);
    if ([ext isEqualToString:@"rtf"] || [ext isEqualToString:@"doc"]) return RTFFromText(clean);   // Word opens RTF content under .doc too
    if ([ext isEqualToString:@"odt"]) return ODTFromText(clean);
    if ([ext isEqualToString:@"ods"]) return ODSFromText(clean);
    if ([ext isEqualToString:@"epub"]) return EPUBFromText(clean, title);
    if ([ext isEqualToString:@"tar"]) return TarFromEntries([FileBlocks archiveEntriesFromBody:clean]);
    if ([ext isEqualToString:@"tgz"] || [lower hasSuffix:@".tar.gz"]) return GzipData(TarFromEntries([FileBlocks archiveEntriesFromBody:clean]));
    if ([ext isEqualToString:@"gz"]) return GzipData(UTF8Data([clean stringByAppendingString:@"\n"]));
    if ([@[@"sqlite", @"sqlite3", @"db", @"db3"] containsObject:ext]) return SQLiteFromScript(clean);
    return nil;
}

+ (NSData *)convertImageData:(NSData *)data toExtension:(NSString *)ext {
    NSString *e = ext.lowercaseString;
    NSString *uti = nil;
    if ([e isEqualToString:@"gif"]) uti = @"com.compuserve.gif";
    else if ([e isEqualToString:@"bmp"]) uti = @"com.microsoft.bmp";
    else if ([e isEqualToString:@"tif"] || [e isEqualToString:@"tiff"]) uti = @"public.tiff";
    else if ([e isEqualToString:@"ico"]) uti = @"com.microsoft.ico";
    else if ([e isEqualToString:@"png"]) uti = @"public.png";
    else if ([e isEqualToString:@"jpg"] || [e isEqualToString:@"jpeg"]) uti = @"public.jpeg";
    if (!uti) return nil;
    UIImage *image = [UIImage imageWithData:data];
    if (!image) return nil;
    if ([e isEqualToString:@"ico"]) {
        CGFloat side = 256;
        UIGraphicsBeginImageContextWithOptions(CGSizeMake(side, side), NO, 1);
        CGFloat scale = MIN(side / image.size.width, side / image.size.height);
        CGSize drawn = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((side - drawn.width) / 2, (side - drawn.height) / 2, drawn.width, drawn.height)];
        image = UIGraphicsGetImageFromCurrentImageContext();
        UIGraphicsEndImageContext();
    }
    if (!image.CGImage) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, (__bridge CFStringRef)uti, 1, NULL);
    if (!dest) return nil;
    CGImageDestinationAddImage(dest, image.CGImage, NULL);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok && out.length > 0 ? out : nil;
}

+ (NSString *)mimeForExtension:(NSString *)ext {
    NSDictionary *map = @{
        @"docx": @"application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        @"xlsx": @"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        @"pptx": @"application/vnd.openxmlformats-officedocument.presentationml.presentation",
        @"pdf": @"application/pdf", @"rtf": @"application/rtf", @"doc": @"application/msword",
        @"odt": @"application/vnd.oasis.opendocument.text", @"ods": @"application/vnd.oasis.opendocument.spreadsheet",
        @"epub": @"application/epub+zip", @"zip": @"application/zip", @"tar": @"application/x-tar", @"gz": @"application/gzip", @"tgz": @"application/gzip",
        @"sqlite": @"application/vnd.sqlite3", @"sqlite3": @"application/vnd.sqlite3", @"db": @"application/vnd.sqlite3",
        @"csv": @"text/csv", @"json": @"application/json", @"html": @"text/html", @"htm": @"text/html", @"md": @"text/markdown",
        @"xml": @"application/xml", @"svg": @"image/svg+xml", @"gif": @"image/gif", @"bmp": @"image/bmp", @"tif": @"image/tiff",
        @"tiff": @"image/tiff", @"ico": @"image/x-icon", @"png": @"image/png", @"jpg": @"image/jpeg", @"jpeg": @"image/jpeg" };
    return map[ext.lowercaseString] ?: @"text/plain";
}

@end

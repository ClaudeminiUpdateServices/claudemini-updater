#import "FileBlocks.h"
#import "FileWriter.h"
#import "AttachmentStore.h"
#import "DiagnosticLog.h"

static NSArray<NSDictionary *> *EntriesFromBody(NSString *body);

static const NSUInteger kMaxFilesPerReply = 12;
static const NSUInteger kMaxFileBytes = 40 * 1024 * 1024;

#pragma mark - Small helpers

static NSString *XMLEscape(NSString *s) {
    if (s.length == 0) return @"";
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length + 8];
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (!(c == 0x9 || c == 0xA || c == 0xD || (c >= 0x20 && c != 0xFFFE && c != 0xFFFF))) continue;   // XML cannot carry these
        if (c >= 0xD800 && c <= 0xDFFF) {                                                                  // keep surrogate pairs whole
            if (c < 0xDC00 && i + 1 < s.length) {
                unichar d = [s characterAtIndex:i + 1];
                if (d >= 0xDC00 && d <= 0xDFFF) { [out appendFormat:@"%C%C", c, d]; i++; }
            }
            continue;
        }
        switch (c) {
            case '&': [out appendString:@"&amp;"]; break;
            case '<': [out appendString:@"&lt;"]; break;
            case '>': [out appendString:@"&gt;"]; break;
            case '"': [out appendString:@"&quot;"]; break;
            default: [out appendFormat:@"%C", c];
        }
    }
    return out;
}

static NSData *UTF8(NSString *s) { return [(s ?: @"") dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES] ?: [NSData data]; }

static NSString *Trimmed(NSString *s) { return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]; }

static NSArray<NSString *> *LinesOf(NSString *text) {
    NSString *normal = [[text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"] stringByReplacingOccurrencesOfString:@"\r" withString:@"\n"];
    return [normal componentsSeparatedByString:@"\n"];
}

#pragma mark - ZIP (stored)

static uint32_t CRC32Of(NSData *data) {
    static uint32_t table[256];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++) c = (c & 1) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1);
            table[i] = c;
        }
    });
    uint32_t crc = 0xFFFFFFFFu;
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < data.length; i++) crc = table[(crc ^ bytes[i]) & 0xFF] ^ (crc >> 8);
    return crc ^ 0xFFFFFFFFu;
}

static void Put16(NSMutableData *d, uint16_t v) { uint8_t b[2] = { (uint8_t)(v & 0xFF), (uint8_t)(v >> 8) }; [d appendBytes:b length:2]; }
static void Put32(NSMutableData *d, uint32_t v) { uint8_t b[4] = { (uint8_t)(v & 0xFF), (uint8_t)((v >> 8) & 0xFF), (uint8_t)((v >> 16) & 0xFF), (uint8_t)(v >> 24) }; [d appendBytes:b length:4]; }

#pragma mark - Static XML parts

static NSString *const kXMLHead = @"<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?>\n";

static NSString *const kPptxNS = @"xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\"";

static NSString *const kPptxMaster =
    @"<p:sldMaster xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\">"
    @"<p:cSld><p:bg><p:bgRef idx=\"1001\"><a:schemeClr val=\"bg1\"/></p:bgRef></p:bg><p:spTree>"
    @"<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>"
    @"<p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/><a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"0\" cy=\"0\"/></a:xfrm></p:grpSpPr>"
    @"</p:spTree></p:cSld>"
    @"<p:clrMap bg1=\"lt1\" tx1=\"dk1\" bg2=\"lt2\" tx2=\"dk2\" accent1=\"accent1\" accent2=\"accent2\" accent3=\"accent3\" accent4=\"accent4\" accent5=\"accent5\" accent6=\"accent6\" hlink=\"hlink\" folHlink=\"folHlink\"/>"
    @"<p:sldLayoutIdLst><p:sldLayoutId id=\"2147483649\" r:id=\"rId1\"/></p:sldLayoutIdLst>"
    @"</p:sldMaster>";

static NSString *const kPptxLayout =
    @"<p:sldLayout xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\" xmlns:p=\"http://schemas.openxmlformats.org/presentationml/2006/main\" type=\"blank\" preserve=\"1\">"
    @"<p:cSld name=\"Blank\"><p:spTree>"
    @"<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>"
    @"<p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/><a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"0\" cy=\"0\"/></a:xfrm></p:grpSpPr>"
    @"</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sldLayout>";

static NSString *const kPptxTheme =
    @"<a:theme xmlns:a=\"http://schemas.openxmlformats.org/drawingml/2006/main\" name=\"Office Theme\"><a:themeElements>"
    @"<a:clrScheme name=\"Office\"><a:dk1><a:sysClr val=\"windowText\" lastClr=\"000000\"/></a:dk1><a:lt1><a:sysClr val=\"window\" lastClr=\"FFFFFF\"/></a:lt1>"
    @"<a:dk2><a:srgbClr val=\"44546A\"/></a:dk2><a:lt2><a:srgbClr val=\"E7E6E6\"/></a:lt2>"
    @"<a:accent1><a:srgbClr val=\"4472C4\"/></a:accent1><a:accent2><a:srgbClr val=\"ED7D31\"/></a:accent2><a:accent3><a:srgbClr val=\"A5A5A5\"/></a:accent3>"
    @"<a:accent4><a:srgbClr val=\"FFC000\"/></a:accent4><a:accent5><a:srgbClr val=\"5B9BD5\"/></a:accent5><a:accent6><a:srgbClr val=\"70AD47\"/></a:accent6>"
    @"<a:hlink><a:srgbClr val=\"0563C1\"/></a:hlink><a:folHlink><a:srgbClr val=\"954F72\"/></a:folHlink></a:clrScheme>"
    @"<a:fontScheme name=\"Office\"><a:majorFont><a:latin typeface=\"Calibri Light\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/></a:majorFont>"
    @"<a:minorFont><a:latin typeface=\"Calibri\"/><a:ea typeface=\"\"/><a:cs typeface=\"\"/></a:minorFont></a:fontScheme>"
    @"<a:fmtScheme name=\"Office\"><a:fillStyleLst>"
    @"<a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill>"
    @"</a:fillStyleLst><a:lnStyleLst>"
    @"<a:ln w=\"6350\" cap=\"flat\" cmpd=\"sng\" algn=\"ctr\"><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:prstDash val=\"solid\"/><a:miter lim=\"800000\"/></a:ln>"
    @"<a:ln w=\"12700\" cap=\"flat\" cmpd=\"sng\" algn=\"ctr\"><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:prstDash val=\"solid\"/><a:miter lim=\"800000\"/></a:ln>"
    @"<a:ln w=\"19050\" cap=\"flat\" cmpd=\"sng\" algn=\"ctr\"><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:prstDash val=\"solid\"/><a:miter lim=\"800000\"/></a:ln>"
    @"</a:lnStyleLst><a:effectStyleLst><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle><a:effectStyle><a:effectLst/></a:effectStyle></a:effectStyleLst>"
    @"<a:bgFillStyleLst><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill><a:solidFill><a:schemeClr val=\"phClr\"/></a:solidFill></a:bgFillStyleLst>"
    @"</a:fmtScheme></a:themeElements><a:objectDefaults/><a:extraClrSchemeLst/></a:theme>";

static NSString *const kXlsxStyles =
    @"<styleSheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">"
    @"<fonts count=\"2\"><font><sz val=\"11\"/><name val=\"Calibri\"/></font><font><b/><sz val=\"11\"/><name val=\"Calibri\"/></font></fonts>"
    @"<fills count=\"3\"><fill><patternFill patternType=\"none\"/></fill><fill><patternFill patternType=\"gray125\"/></fill>"
    @"<fill><patternFill patternType=\"solid\"><fgColor rgb=\"FFE8EDF5\"/><bgColor indexed=\"64\"/></patternFill></fill></fills>"
    @"<borders count=\"1\"><border><left/><right/><top/><bottom/><diagonal/></border></borders>"
    @"<cellStyleXfs count=\"1\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\"/></cellStyleXfs>"
    @"<cellXfs count=\"2\"><xf numFmtId=\"0\" fontId=\"0\" fillId=\"0\" borderId=\"0\" xfId=\"0\"/>"
    @"<xf numFmtId=\"0\" fontId=\"1\" fillId=\"2\" borderId=\"0\" xfId=\"0\" applyFont=\"1\" applyFill=\"1\"/></cellXfs>"
    @"<cellStyles count=\"1\"><cellStyle name=\"Normal\" xfId=\"0\" builtinId=\"0\"/></cellStyles></styleSheet>";

#pragma mark - Writers

@implementation FileBlocks

+ (NSArray<NSDictionary *> *)archiveEntriesFromBody:(NSString *)body { return EntriesFromBody(body); }

+ (NSData *)zipDataWithEntries:(NSArray<NSDictionary *> *)entries {
    NSMutableData *out = [NSMutableData data];
    NSMutableData *central = [NSMutableData data];
    uint16_t count = 0;
    for (NSDictionary *entry in entries) {
        NSString *name = entry[@"name"];
        NSData *data = entry[@"data"];
        if (![name isKindOfClass:[NSString class]] || name.length == 0 || ![data isKindOfClass:[NSData class]]) continue;
        if (count == UINT16_MAX || out.length + data.length > 0xF0000000u) break;
        NSData *nameData = UTF8(name);
        uint32_t crc = CRC32Of(data);
        uint32_t offset = (uint32_t)out.length;
        // local file header
        Put32(out, 0x04034B50); Put16(out, 20); Put16(out, 0x0800); Put16(out, 0); Put16(out, 0); Put16(out, 0x0021);
        Put32(out, crc); Put32(out, (uint32_t)data.length); Put32(out, (uint32_t)data.length);
        Put16(out, (uint16_t)nameData.length); Put16(out, 0);
        [out appendData:nameData];
        [out appendData:data];
        // central directory record
        Put32(central, 0x02014B50); Put16(central, 20); Put16(central, 20); Put16(central, 0x0800); Put16(central, 0); Put16(central, 0); Put16(central, 0x0021);
        Put32(central, crc); Put32(central, (uint32_t)data.length); Put32(central, (uint32_t)data.length);
        Put16(central, (uint16_t)nameData.length); Put16(central, 0); Put16(central, 0); Put16(central, 0); Put16(central, 0);
        Put32(central, 0); Put32(central, offset);
        [central appendData:nameData];
        count++;
    }
    uint32_t centralOffset = (uint32_t)out.length;
    [out appendData:central];
    Put32(out, 0x06054B50); Put16(out, 0); Put16(out, 0); Put16(out, count); Put16(out, count);
    Put32(out, (uint32_t)central.length); Put32(out, centralOffset); Put16(out, 0);
    return out;
}

static NSDictionary *Entry(NSString *name, NSString *text) { return @{ @"name": name, @"data": UTF8(text) }; }

// ---- DOCX -------------------------------------------------------------------------------------------------------------

// Inline **bold**, *italic* and `code` -> runs.
static NSString *DocxRuns(NSString *text, BOOL boldAll, NSInteger halfPoints) {
    NSMutableString *out = [NSMutableString string];
    NSUInteger i = 0, n = text.length;
    __block BOOL bold = NO, italic = NO, code = NO;
    NSMutableString *buffer = [NSMutableString string];
    void (^flush)(void) = ^{
        if (buffer.length == 0) return;
        NSMutableString *props = [NSMutableString string];
        if (bold || boldAll) [props appendString:@"<w:b/>"];
        if (italic) [props appendString:@"<w:i/>"];
        if (code) [props appendString:@"<w:rFonts w:ascii=\"Consolas\" w:hAnsi=\"Consolas\" w:cs=\"Consolas\"/>"];
        if (halfPoints > 0) [props appendFormat:@"<w:sz w:val=\"%ld\"/>", (long)halfPoints];
        [out appendFormat:@"<w:r>%@<w:t xml:space=\"preserve\">%@</w:t></w:r>", props.length ? [NSString stringWithFormat:@"<w:rPr>%@</w:rPr>", props] : @"", XMLEscape(buffer)];
        [buffer setString:@""];
    };
    while (i < n) {
        unichar c = [text characterAtIndex:i];
        if (c == '`') { flush(); code = !code; i++; continue; }
        if (!code && c == '*' && i + 1 < n && [text characterAtIndex:i + 1] == '*') { flush(); bold = !bold; i += 2; continue; }
        if (!code && c == '*' && i + 1 < n && [text characterAtIndex:i + 1] != ' ') { flush(); italic = !italic; i++; continue; }
        if (!code && c == '*' && italic) { flush(); italic = NO; i++; continue; }
        [buffer appendFormat:@"%C", c];
        i++;
    }
    flush();
    return out;
}

static NSString *DocxParagraph(NSString *text, BOOL bold, NSInteger size, NSInteger leftTwips, NSInteger hangingTwips, NSInteger afterTwips) {
    NSMutableString *ppr = [NSMutableString string];
    [ppr appendFormat:@"<w:spacing w:after=\"%ld\"/>", (long)afterTwips];
    if (leftTwips > 0) [ppr appendFormat:@"<w:ind w:left=\"%ld\" w:hanging=\"%ld\"/>", (long)leftTwips, (long)hangingTwips];
    return [NSString stringWithFormat:@"<w:p><w:pPr>%@</w:pPr>%@</w:p>", ppr, DocxRuns(text, bold, size)];
}

static NSArray<NSString *> *TableCells(NSString *line) {
    NSString *t = Trimmed(line);
    if ([t hasPrefix:@"|"]) t = [t substringFromIndex:1];
    if ([t hasSuffix:@"|"]) t = [t substringToIndex:t.length - 1];
    NSMutableArray *cells = [NSMutableArray array];
    for (NSString *c in [t componentsSeparatedByString:@"|"]) [cells addObject:Trimmed(c)];
    return cells;
}

static BOOL IsTableSeparator(NSString *line) {
    NSString *t = Trimmed(line);
    if (![t containsString:@"-"]) return NO;
    for (NSUInteger i = 0; i < t.length; i++) {
        unichar c = [t characterAtIndex:i];
        if (!(c == '|' || c == '-' || c == ':' || c == ' ')) return NO;
    }
    return YES;
}

+ (NSData *)docxDataFromMarkdown:(NSString *)text {
    NSMutableString *body = [NSMutableString string];
    NSArray<NSString *> *lines = LinesOf(text ?: @"");
    for (NSUInteger idx = 0; idx < lines.count; idx++) {
        NSString *raw = lines[idx];
        NSString *line = Trimmed(raw);
        if (line.length == 0) continue;
        if ([line hasPrefix:@"|"]) {                       // a table: every following line that starts with |
            NSMutableArray<NSArray *> *rows = [NSMutableArray array];
            NSUInteger j = idx;
            while (j < lines.count && [Trimmed(lines[j]) hasPrefix:@"|"]) {
                if (!IsTableSeparator(lines[j])) [rows addObject:TableCells(lines[j])];
                j++;
            }
            idx = j - 1;
            NSUInteger columns = 0;
            for (NSArray *r in rows) columns = MAX(columns, r.count);
            if (columns == 0) continue;
            [body appendString:@"<w:tbl><w:tblPr><w:tblW w:w=\"0\" w:type=\"auto\"/><w:tblBorders>"];
            for (NSString *side in @[@"top", @"left", @"bottom", @"right", @"insideH", @"insideV"])
                [body appendFormat:@"<w:%@ w:val=\"single\" w:sz=\"4\" w:space=\"0\" w:color=\"999999\"/>", side];
            [body appendString:@"</w:tblBorders></w:tblPr><w:tblGrid>"];
            for (NSUInteger c = 0; c < columns; c++) [body appendString:@"<w:gridCol w:w=\"2000\"/>"];
            [body appendString:@"</w:tblGrid>"];
            for (NSUInteger r = 0; r < rows.count; r++) {
                [body appendString:@"<w:tr>"];
                for (NSUInteger c = 0; c < columns; c++) {
                    NSString *cell = c < rows[r].count ? rows[r][c] : @"";
                    [body appendFormat:@"<w:tc><w:tcPr><w:tcW w:w=\"2000\" w:type=\"dxa\"/></w:tcPr>%@</w:tc>", DocxParagraph(cell, r == 0, 0, 0, 0, 40)];
                }
                [body appendString:@"</w:tr>"];
            }
            [body appendString:@"</w:tbl><w:p/>"];
            continue;
        }
        NSUInteger hashes = 0;
        while (hashes < line.length && [line characterAtIndex:hashes] == '#') hashes++;
        if (hashes > 0 && hashes <= 6 && hashes < line.length && [line characterAtIndex:hashes] == ' ') {
            NSInteger sizes[] = { 40, 32, 28, 26, 24, 22 };
            [body appendString:DocxParagraph(Trimmed([line substringFromIndex:hashes]), YES, sizes[hashes - 1], 0, 0, 160)];
            continue;
        }
        if ([line isEqualToString:@"---"] || [line isEqualToString:@"***"]) continue;
        NSUInteger lead = 0;                               // indentation of the raw line decides the bullet depth
        while (lead < raw.length && [raw characterAtIndex:lead] == ' ') lead++;
        if (([line hasPrefix:@"- "] || [line hasPrefix:@"* "] || [line hasPrefix:@"+ "]) && line.length > 2) {
            NSInteger level = (NSInteger)MIN(lead / 2, (NSUInteger)3);
            [body appendString:DocxParagraph([@"•  " stringByAppendingString:Trimmed([line substringFromIndex:2])], NO, 0, 540 + level * 360, 360, 60)];
            continue;
        }
        NSUInteger digits = 0;
        while (digits < line.length && [line characterAtIndex:digits] >= '0' && [line characterAtIndex:digits] <= '9') digits++;
        if (digits > 0 && digits + 1 < line.length && [line characterAtIndex:digits] == '.' && [line characterAtIndex:digits + 1] == ' ') {
            [body appendString:DocxParagraph(line, NO, 0, 540, 360, 60)];
            continue;
        }
        if ([line hasPrefix:@"> "]) { [body appendString:DocxParagraph([line substringFromIndex:2], NO, 0, 540, 0, 120)]; continue; }
        [body appendString:DocxParagraph(line, NO, 0, 0, 0, 120)];
    }
    if (body.length == 0) [body appendString:@"<w:p/>"];

    NSString *document = [NSString stringWithFormat:@"%@<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\"><w:body>%@"
                          @"<w:sectPr><w:pgSz w:w=\"11906\" w:h=\"16838\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\" w:header=\"708\" w:footer=\"708\" w:gutter=\"0\"/></w:sectPr></w:body></w:document>", kXMLHead, body];
    NSString *types = [kXMLHead stringByAppendingString:@"<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
                       @"<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>"
                       @"<Override PartName=\"/word/document.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml\"/></Types>"];
    NSString *rels = [kXMLHead stringByAppendingString:@"<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                      @"<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"word/document.xml\"/></Relationships>"];
    return [self zipDataWithEntries:@[Entry(@"[Content_Types].xml", types), Entry(@"_rels/.rels", rels), Entry(@"word/document.xml", document)]];
}

// ---- XLSX -------------------------------------------------------------------------------------------------------------

static NSArray<NSString *> *CSVFields(NSString *line) {
    NSMutableArray *fields = [NSMutableArray array];
    NSMutableString *cur = [NSMutableString string];
    BOOL quoted = NO;
    for (NSUInteger i = 0; i < line.length; i++) {
        unichar c = [line characterAtIndex:i];
        if (quoted) {
            if (c == '"') {
                if (i + 1 < line.length && [line characterAtIndex:i + 1] == '"') { [cur appendString:@"\""]; i++; }
                else quoted = NO;
            } else [cur appendFormat:@"%C", c];
        } else if (c == '"' && cur.length == 0) quoted = YES;
        else if (c == ',') { [fields addObject:[cur copy]]; [cur setString:@""]; }
        else [cur appendFormat:@"%C", c];
    }
    [fields addObject:[cur copy]];
    return fields;
}

static NSString *ColumnName(NSUInteger index) {
    NSMutableString *s = [NSMutableString string];
    index += 1;
    while (index > 0) { NSUInteger r = (index - 1) % 26; [s insertString:[NSString stringWithFormat:@"%C", (unichar)('A' + r)] atIndex:0]; index = (index - 1) / 26; }
    return s;
}

static BOOL LooksNumeric(NSString *s) {
    if (s.length == 0 || s.length > 18) return NO;
    NSUInteger i = 0;
    if ([s characterAtIndex:0] == '-') i = 1;
    NSUInteger digits = 0, dots = 0;
    for (; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c >= '0' && c <= '9') digits++;
        else if (c == '.' && ++dots == 1) continue;
        else return NO;
    }
    if (digits == 0) return NO;
    // keep leading zeros (codes, phone numbers) as text
    NSString *t = [s hasPrefix:@"-"] ? [s substringFromIndex:1] : s;
    if (t.length > 1 && [t characterAtIndex:0] == '0' && [t characterAtIndex:1] != '.') return NO;
    return YES;
}

static NSString *SheetNameSafe(NSString *name, NSUInteger fallbackIndex, NSMutableSet *used) {
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = 0; i < name.length; i++) {
        unichar c = [name characterAtIndex:i];
        if (c == '[' || c == ']' || c == ':' || c == '*' || c == '?' || c == '/' || c == '\\' || c < 0x20) continue;
        [s appendFormat:@"%C", c];
    }
    NSString *base = Trimmed(s);
    if (base.length > 31) base = [base substringToIndex:31];
    if (base.length == 0) base = [NSString stringWithFormat:@"Sheet%lu", (unsigned long)fallbackIndex];
    NSString *candidate = base;
    NSUInteger n = 2;
    while ([used containsObject:candidate.lowercaseString]) {
        NSString *suffix = [NSString stringWithFormat:@" (%lu)", (unsigned long)n++];
        candidate = [(base.length + suffix.length > 31 ? [base substringToIndex:31 - suffix.length] : base) stringByAppendingString:suffix];
    }
    [used addObject:candidate.lowercaseString];
    return candidate;
}

+ (NSData *)xlsxDataFromText:(NSString *)text {
    // Sheets: "## name" starts one (or "# name"), every other non-empty line is a CSV row. Values starting with = are formulas.
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSMutableArray<NSMutableArray *> *sheets = [NSMutableArray array];
    for (NSString *raw in LinesOf(text ?: @"")) {
        NSString *line = raw;
        if ([Trimmed(line) hasPrefix:@"#"]) {
            NSString *t = Trimmed(line);
            while ([t hasPrefix:@"#"]) t = [t substringFromIndex:1];
            t = Trimmed(t);
            if ([t.lowercaseString hasPrefix:@"sheet:"]) t = Trimmed([t substringFromIndex:6]);
            [names addObject:t];
            [sheets addObject:[NSMutableArray array]];
            continue;
        }
        if (Trimmed(line).length == 0) continue;
        if (sheets.count == 0) { [names addObject:@""]; [sheets addObject:[NSMutableArray array]]; }
        [sheets.lastObject addObject:CSVFields(line)];
    }
    if (sheets.count == 0) { [names addObject:@""]; [sheets addObject:[NSMutableArray array]]; }

    NSMutableArray *entries = [NSMutableArray array];
    NSMutableString *types = [NSMutableString stringWithFormat:@"%@<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
        @"<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>"
        @"<Override PartName=\"/xl/workbook.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml\"/>"
        @"<Override PartName=\"/xl/styles.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml\"/>", kXMLHead];
    NSMutableString *workbook = [NSMutableString stringWithFormat:@"%@<workbook xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\" xmlns:r=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships\"><sheets>", kXMLHead];
    NSMutableString *wbRels = [NSMutableString stringWithFormat:@"%@<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">", kXMLHead];
    NSMutableSet *used = [NSMutableSet set];
    NSUInteger sheetCount = MIN(sheets.count, (NSUInteger)64);
    for (NSUInteger s = 0; s < sheetCount; s++) {
        NSString *sheetName = SheetNameSafe(names[s], s + 1, used);
        NSArray *rows = sheets[s];
        NSMutableArray<NSNumber *> *widths = [NSMutableArray array];
        NSMutableString *data = [NSMutableString string];
        for (NSUInteger r = 0; r < rows.count && r < 100000; r++) {
            NSArray<NSString *> *fields = rows[r];
            [data appendFormat:@"<row r=\"%lu\">", (unsigned long)(r + 1)];
            for (NSUInteger c = 0; c < fields.count && c < 200; c++) {
                NSString *value = Trimmed(fields[c]);
                if (value.length == 0) continue;
                NSString *ref = [NSString stringWithFormat:@"%@%lu", ColumnName(c), (unsigned long)(r + 1)];
                NSString *style = r == 0 ? @" s=\"1\"" : @"";
                while (widths.count <= c) [widths addObject:@8];
                if (value.length > widths[c].unsignedIntegerValue) widths[c] = @(MIN(value.length, (NSUInteger)60));
                if ([value hasPrefix:@"="] && value.length > 1) {
                    [data appendFormat:@"<c r=\"%@\"%@><f>%@</f></c>", ref, style, XMLEscape([value substringFromIndex:1])];
                } else if (LooksNumeric(value)) {
                    [data appendFormat:@"<c r=\"%@\"%@><v>%@</v></c>", ref, style, value];
                } else {
                    [data appendFormat:@"<c r=\"%@\"%@ t=\"inlineStr\"><is><t xml:space=\"preserve\">%@</t></is></c>", ref, style, XMLEscape(value)];
                }
            }
            [data appendString:@"</row>"];
        }
        NSMutableString *cols = [NSMutableString string];
        if (widths.count > 0) {
            [cols appendString:@"<cols>"];
            for (NSUInteger c = 0; c < widths.count; c++)
                [cols appendFormat:@"<col min=\"%lu\" max=\"%lu\" width=\"%lu\" customWidth=\"1\"/>", (unsigned long)(c + 1), (unsigned long)(c + 1), (unsigned long)(widths[c].unsignedIntegerValue + 3)];
            [cols appendString:@"</cols>"];
        }
        NSString *sheetXml = [NSString stringWithFormat:@"%@<worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\">%@<sheetData>%@</sheetData></worksheet>", kXMLHead, cols, data];
        [entries addObject:Entry([NSString stringWithFormat:@"xl/worksheets/sheet%lu.xml", (unsigned long)(s + 1)], sheetXml)];
        [types appendFormat:@"<Override PartName=\"/xl/worksheets/sheet%lu.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml\"/>", (unsigned long)(s + 1)];
        [workbook appendFormat:@"<sheet name=\"%@\" sheetId=\"%lu\" r:id=\"rId%lu\"/>", XMLEscape(sheetName), (unsigned long)(s + 1), (unsigned long)(s + 1)];
        [wbRels appendFormat:@"<Relationship Id=\"rId%lu\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet\" Target=\"worksheets/sheet%lu.xml\"/>", (unsigned long)(s + 1), (unsigned long)(s + 1)];
    }
    [types appendString:@"</Types>"];
    [workbook appendString:@"</sheets></workbook>"];
    [wbRels appendFormat:@"<Relationship Id=\"rId%lu\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles\" Target=\"styles.xml\"/></Relationships>", (unsigned long)(sheetCount + 1)];
    NSString *rootRels = [kXMLHead stringByAppendingString:@"<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                          @"<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"xl/workbook.xml\"/></Relationships>"];
    NSMutableArray *all = [NSMutableArray arrayWithObjects:Entry(@"[Content_Types].xml", types), Entry(@"_rels/.rels", rootRels),
                           Entry(@"xl/workbook.xml", workbook), Entry(@"xl/_rels/workbook.xml.rels", wbRels),
                           Entry(@"xl/styles.xml", [kXMLHead stringByAppendingString:kXlsxStyles]), nil];
    [all addObjectsFromArray:entries];
    return [self zipDataWithEntries:all];
}

// ---- PPTX -------------------------------------------------------------------------------------------------------------

static NSString *PptxRun(NSString *text, NSInteger size, BOOL bold, NSString *color) {
    return [NSString stringWithFormat:@"<a:r><a:rPr lang=\"en-US\" sz=\"%ld\"%@ dirty=\"0\"><a:solidFill><a:srgbClr val=\"%@\"/></a:solidFill></a:rPr><a:t>%@</a:t></a:r>",
            (long)size, bold ? @" b=\"1\"" : @"", color, XMLEscape(text)];
}

static NSString *PptxTextBox(int ident, NSString *name, long x, long y, long cx, long cy, NSString *anchor, NSString *paragraphs) {
    return [NSString stringWithFormat:@"<p:sp><p:nvSpPr><p:cNvPr id=\"%d\" name=\"%@\"/><p:cNvSpPr txBox=\"1\"/><p:nvPr/></p:nvSpPr>"
            @"<p:spPr><a:xfrm><a:off x=\"%ld\" y=\"%ld\"/><a:ext cx=\"%ld\" cy=\"%ld\"/></a:xfrm><a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:noFill/></p:spPr>"
            @"<p:txBody><a:bodyPr wrap=\"square\" lIns=\"91440\" tIns=\"45720\" rIns=\"91440\" bIns=\"45720\" rtlCol=\"0\" anchor=\"%@\"><a:normAutofit/></a:bodyPr><a:lstStyle/>%@</p:txBody></p:sp>",
            ident, XMLEscape(name), x, y, cx, cy, anchor, paragraphs];
}

+ (NSData *)pptxDataFromText:(NSString *)text {
    // Slides are separated by a line with ---. "# Title" is the slide title; "- item" (indent two spaces for a sub-item) is a bullet;
    // any other line is a plain paragraph (on a slide that has only a title it becomes the subtitle).
    NSMutableArray<NSMutableArray<NSString *> *> *slides = [NSMutableArray array];
    NSMutableArray<NSString *> *current = [NSMutableArray array];
    for (NSString *raw in LinesOf(text ?: @"")) {
        NSString *t = Trimmed(raw);
        if ([t isEqualToString:@"---"] || [t isEqualToString:@"***"]) {
            if (current.count > 0) { [slides addObject:current]; current = [NSMutableArray array]; }
            continue;
        }
        if (t.length == 0) continue;
        [current addObject:raw];
    }
    if (current.count > 0) [slides addObject:current];
    if (slides.count == 0) [slides addObject:[NSMutableArray arrayWithObject:@"# "]];
    if (slides.count > 100) [slides removeObjectsInRange:NSMakeRange(100, slides.count - 100)];

    NSMutableArray *entries = [NSMutableArray array];
    NSMutableString *types = [NSMutableString stringWithFormat:@"%@<Types xmlns=\"http://schemas.openxmlformats.org/package/2006/content-types\">"
        @"<Default Extension=\"rels\" ContentType=\"application/vnd.openxmlformats-package.relationships+xml\"/><Default Extension=\"xml\" ContentType=\"application/xml\"/>"
        @"<Override PartName=\"/ppt/presentation.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.presentation.main+xml\"/>"
        @"<Override PartName=\"/ppt/slideMasters/slideMaster1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slideMaster+xml\"/>"
        @"<Override PartName=\"/ppt/slideLayouts/slideLayout1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slideLayout+xml\"/>"
        @"<Override PartName=\"/ppt/theme/theme1.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.theme+xml\"/>", kXMLHead];
    NSMutableString *sldIds = [NSMutableString string];
    NSMutableString *presRels = [NSMutableString stringWithFormat:@"%@<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
        @"<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster\" Target=\"slideMasters/slideMaster1.xml\"/>", kXMLHead];

    for (NSUInteger s = 0; s < slides.count; s++) {
        NSString *title = nil;
        NSMutableArray<NSDictionary *> *items = [NSMutableArray array];   // @{ text, level (-1 = plain paragraph) }
        for (NSString *raw in slides[s]) {
            NSString *t = Trimmed(raw);
            if ([t hasPrefix:@"#"] && !title) {
                while ([t hasPrefix:@"#"]) t = [t substringFromIndex:1];
                title = Trimmed(t);
                continue;
            }
            NSUInteger lead = 0;
            while (lead < raw.length && [raw characterAtIndex:lead] == ' ') lead++;
            if (([t hasPrefix:@"- "] || [t hasPrefix:@"* "] || [t hasPrefix:@"+ "]) && t.length > 2) {
                [items addObject:@{ @"text": Trimmed([t substringFromIndex:2]), @"level": @(lead >= 2 ? 1 : 0) }];
            } else {
                [items addObject:@{ @"text": t, @"level": @(-1) }];
            }
        }
        BOOL titleSlide = (s == 0 && title.length > 0 && ![[items valueForKeyPath:@"level"] containsObject:@0]);
        NSMutableString *shapes = [NSMutableString string];
        // thin accent bar on the left of content slides
        if (!titleSlide) {
            [shapes appendString:@"<p:sp><p:nvSpPr><p:cNvPr id=\"4\" name=\"Accent\"/><p:cNvSpPr/><p:nvPr/></p:nvSpPr><p:spPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"228600\" cy=\"6858000\"/></a:xfrm>"
                                @"<a:prstGeom prst=\"rect\"><a:avLst/></a:prstGeom><a:solidFill><a:srgbClr val=\"4472C4\"/></a:solidFill><a:ln><a:noFill/></a:ln></p:spPr>"
                                @"<p:txBody><a:bodyPr rtlCol=\"0\" anchor=\"ctr\"/><a:lstStyle/><a:p><a:endParaRPr lang=\"en-US\"/></a:p></p:txBody></p:sp>"];
        }
        if (titleSlide) {
            NSString *tp = [NSString stringWithFormat:@"<a:p><a:pPr algn=\"ctr\"/>%@</a:p>", PptxRun(title, 5400, YES, @"1F2937")];
            [shapes appendString:PptxTextBox(2, @"Title", 914400, 1900000, 10363200, 1700000, @"b", tp)];
            NSMutableString *sub = [NSMutableString string];
            for (NSDictionary *it in items) [sub appendFormat:@"<a:p><a:pPr algn=\"ctr\"/>%@</a:p>", PptxRun(it[@"text"], 2400, NO, @"6B7280")];
            if (sub.length == 0) [sub appendString:@"<a:p><a:endParaRPr lang=\"en-US\"/></a:p>"];
            [shapes appendString:PptxTextBox(3, @"Subtitle", 914400, 3750000, 10363200, 1500000, @"t", sub)];
        } else {
            NSString *tp = [NSString stringWithFormat:@"<a:p>%@</a:p>", PptxRun(title.length ? title : @" ", 3600, YES, @"1F2937")];
            [shapes appendString:PptxTextBox(2, @"Title", 640080, 365760, 10911840, 1000000, @"ctr", tp)];
            NSInteger bulletCount = (NSInteger)items.count;
            NSInteger baseSize = bulletCount > 10 ? 1600 : (bulletCount > 7 ? 1800 : (bulletCount > 5 ? 2000 : 2400));
            NSMutableString *paragraphs = [NSMutableString string];
            for (NSDictionary *it in items) {
                NSInteger level = [it[@"level"] integerValue];
                if (level < 0) {
                    [paragraphs appendFormat:@"<a:p><a:pPr><a:spcBef><a:spcPts val=\"600\"/></a:spcBef></a:pPr>%@</a:p>", PptxRun(it[@"text"], baseSize, NO, @"374151")];
                } else {
                    long marL = level == 0 ? 342900 : 742950;
                    [paragraphs appendFormat:@"<a:p><a:pPr marL=\"%ld\" indent=\"-285750\"><a:spcBef><a:spcPts val=\"600\"/></a:spcBef><a:buFont typeface=\"Arial\"/><a:buChar char=\"%@\"/></a:pPr>%@</a:p>",
                     marL, level == 0 ? @"•" : @"–", PptxRun(it[@"text"], level == 0 ? baseSize : baseSize - 200, NO, @"374151")];
                }
            }
            if (paragraphs.length == 0) [paragraphs appendString:@"<a:p><a:endParaRPr lang=\"en-US\"/></a:p>"];
            [shapes appendString:PptxTextBox(3, @"Content", 640080, 1463040, 10911840, 4754880, @"t", paragraphs)];
        }
        NSString *slide = [NSString stringWithFormat:@"%@<p:sld %@><p:cSld><p:bg><p:bgPr><a:solidFill><a:srgbClr val=\"FFFFFF\"/></a:solidFill><a:effectLst/></p:bgPr></p:bg><p:spTree>"
                           @"<p:nvGrpSpPr><p:cNvPr id=\"1\" name=\"\"/><p:cNvGrpSpPr/><p:nvPr/></p:nvGrpSpPr>"
                           @"<p:grpSpPr><a:xfrm><a:off x=\"0\" y=\"0\"/><a:ext cx=\"0\" cy=\"0\"/><a:chOff x=\"0\" y=\"0\"/><a:chExt cx=\"0\" cy=\"0\"/></a:xfrm></p:grpSpPr>%@"
                           @"</p:spTree></p:cSld><p:clrMapOvr><a:masterClrMapping/></p:clrMapOvr></p:sld>", kXMLHead, kPptxNS, shapes];
        NSUInteger n = s + 1;
        [entries addObject:Entry([NSString stringWithFormat:@"ppt/slides/slide%lu.xml", (unsigned long)n], slide)];
        [entries addObject:Entry([NSString stringWithFormat:@"ppt/slides/_rels/slide%lu.xml.rels", (unsigned long)n],
            [kXMLHead stringByAppendingString:@"<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"><Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout\" Target=\"../slideLayouts/slideLayout1.xml\"/></Relationships>"])];
        [types appendFormat:@"<Override PartName=\"/ppt/slides/slide%lu.xml\" ContentType=\"application/vnd.openxmlformats-officedocument.presentationml.slide+xml\"/>", (unsigned long)n];
        [sldIds appendFormat:@"<p:sldId id=\"%lu\" r:id=\"rId%lu\"/>", (unsigned long)(255 + n), (unsigned long)(n + 1)];
        [presRels appendFormat:@"<Relationship Id=\"rId%lu\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slide\" Target=\"slides/slide%lu.xml\"/>", (unsigned long)(n + 1), (unsigned long)n];
    }
    [types appendString:@"</Types>"];
    [presRels appendFormat:@"<Relationship Id=\"rId%lu\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme\" Target=\"theme/theme1.xml\"/></Relationships>", (unsigned long)(slides.count + 2)];
    NSString *presentation = [NSString stringWithFormat:@"%@<p:presentation %@><p:sldMasterIdLst><p:sldMasterId id=\"2147483648\" r:id=\"rId1\"/></p:sldMasterIdLst>"
                              @"<p:sldIdLst>%@</p:sldIdLst><p:sldSz cx=\"12192000\" cy=\"6858000\"/><p:notesSz cx=\"6858000\" cy=\"9144000\"/></p:presentation>", kXMLHead, kPptxNS, sldIds];
    NSString *rootRels = [kXMLHead stringByAppendingString:@"<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"
                          @"<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument\" Target=\"ppt/presentation.xml\"/></Relationships>"];
    NSString *relsHead = [kXMLHead stringByAppendingString:@"<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\">"];
    NSMutableArray *all = [NSMutableArray arrayWithObjects:Entry(@"[Content_Types].xml", types), Entry(@"_rels/.rels", rootRels),
        Entry(@"ppt/presentation.xml", presentation), Entry(@"ppt/_rels/presentation.xml.rels", presRels),
        Entry(@"ppt/slideMasters/slideMaster1.xml", [kXMLHead stringByAppendingString:kPptxMaster]),
        Entry(@"ppt/slideMasters/_rels/slideMaster1.xml.rels", [relsHead stringByAppendingString:
            @"<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideLayout\" Target=\"../slideLayouts/slideLayout1.xml\"/>"
            @"<Relationship Id=\"rId2\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/theme\" Target=\"../theme/theme1.xml\"/></Relationships>"]),
        Entry(@"ppt/slideLayouts/slideLayout1.xml", [kXMLHead stringByAppendingString:kPptxLayout]),
        Entry(@"ppt/slideLayouts/_rels/slideLayout1.xml.rels", [relsHead stringByAppendingString:
            @"<Relationship Id=\"rId1\" Type=\"http://schemas.openxmlformats.org/officeDocument/2006/relationships/slideMaster\" Target=\"../slideMasters/slideMaster1.xml\"/></Relationships>"]),
        Entry(@"ppt/theme/theme1.xml", [kXMLHead stringByAppendingString:kPptxTheme]), nil];
    [all addObjectsFromArray:entries];
    return [self zipDataWithEntries:all];
}

#pragma mark - Parsing the reply

static NSString *SafeFileName(NSString *name, NSString *fallback) {
    NSString *base = [[name stringByReplacingOccurrencesOfString:@"\\" withString:@"/"] lastPathComponent];
    NSMutableString *s = [NSMutableString string];
    for (NSUInteger i = 0; i < base.length; i++) {
        unichar c = [base characterAtIndex:i];
        if (c < 0x20 || c == '/' || c == ':' || c == '*' || c == '?' || c == '"' || c == '<' || c == '>' || c == '|') continue;
        [s appendFormat:@"%C", c];
    }
    NSString *clean = Trimmed(s);
    while ([clean hasPrefix:@"."]) clean = [clean substringFromIndex:1];
    if (clean.length > 90) clean = [clean substringToIndex:90];
    return clean.length ? clean : fallback;
}

static NSString *StripFences(NSString *body) {
    NSString *t = Trimmed(body);
    if (![t hasPrefix:@"```"]) return body;
    NSRange firstNewline = [t rangeOfString:@"\n"];
    if (firstNewline.location == NSNotFound) return body;
    NSString *rest = [t substringFromIndex:firstNewline.location + 1];
    NSString *tr = Trimmed(rest);
    if ([tr hasSuffix:@"```"]) rest = [tr substringToIndex:tr.length - 3];
    return rest;
}

static NSString *MimeForName(NSString *name) {
    return [FileWriter mimeForExtension:name.pathExtension];
}

// [[[entry: path/name.ext]]] starts each file inside an archive; returns @[ @{ name, data } ].
static NSArray<NSDictionary *> *EntriesFromBody(NSString *body) {
    NSMutableArray *entries = [NSMutableArray array];
    __block NSString *entryName = nil;
    NSMutableString *entryBody = [NSMutableString string];
    void (^flush)(void) = ^{
        if (!entryName) return;
        NSString *content = StripFences(entryBody);
        while ([content hasPrefix:@"\n"]) content = [content substringFromIndex:1];
        while ([content hasSuffix:@"\n"]) content = [content substringToIndex:content.length - 1];
        [entries addObject:@{ @"name": entryName, @"data": UTF8([content stringByAppendingString:@"\n"]) }];
    };
    for (NSString *line in LinesOf(body)) {
        NSString *t = Trimmed(line);
        if ([t.lowercaseString hasPrefix:@"[[[entry:"] && [t hasSuffix:@"]]]"]) {
            flush();
            NSString *path = Trimmed([t substringWithRange:NSMakeRange(9, t.length - 12)]);
            NSMutableArray *parts = [NSMutableArray array];
            for (NSString *p in [[path stringByReplacingOccurrencesOfString:@"\\" withString:@"/"] componentsSeparatedByString:@"/"]) {
                if (p.length == 0 || [p isEqualToString:@"."] || [p isEqualToString:@".."]) continue;   // no absolute paths, no ..
                [parts addObject:p];
            }
            entryName = parts.count ? [parts componentsJoinedByString:@"/"] : [NSString stringWithFormat:@"file%lu.txt", (unsigned long)entries.count + 1];
            [entryBody setString:@""];
        } else if (entryName) {
            [entryBody appendFormat:@"%@\n", line];
        }
    }
    flush();
    return entries;
}

static NSData *BuildFile(NSString *name, NSString *body, BOOL base64) {
    NSString *ext = name.pathExtension.lowercaseString;
    if (base64) {
        NSString *raw = [[StripFences(body) componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] componentsJoinedByString:@""];
        return [[NSData alloc] initWithBase64EncodedString:raw options:NSDataBase64DecodingIgnoreUnknownCharacters];
    }
    if ([ext isEqualToString:@"docx"]) return [FileBlocks docxDataFromMarkdown:StripFences(body)];
    if ([ext isEqualToString:@"xlsx"]) return [FileBlocks xlsxDataFromText:StripFences(body)];
    if ([ext isEqualToString:@"pptx"]) return [FileBlocks pptxDataFromText:StripFences(body)];
    if ([ext isEqualToString:@"zip"]) {
        NSArray *entries = EntriesFromBody(body);
        return entries.count ? [FileBlocks zipDataWithEntries:entries] : nil;
    }
    {
        NSData *extra = [FileWriter dataForName:name body:StripFences(body)];
        if (extra.length > 0) return extra;
        NSString *e2 = ext;
        if ([@[@"pdf", @"rtf", @"doc", @"odt", @"ods", @"epub", @"tar", @"tgz", @"gz", @"sqlite", @"sqlite3", @"db", @"db3"] containsObject:e2]) return nil;   // a writer exists but the content was unusable
    }
    NSString *content = StripFences(body);
    while ([content hasPrefix:@"\n"]) content = [content substringFromIndex:1];
    while ([content hasSuffix:@"\n"] || [content hasSuffix:@" "]) content = [content substringToIndex:content.length - 1];
    if (content.length == 0) return nil;
    return UTF8([content stringByAppendingString:@"\n"]);
}

// Moves `start` back over a code-fence line directly before the block, and `end` forward over one directly after it.
static NSRange RangeWithFences(NSString *text, NSRange block) {
    NSUInteger start = block.location, end = NSMaxRange(block);
    NSUInteger i = start;
    while (i > 0 && ([text characterAtIndex:i - 1] == ' ' || [text characterAtIndex:i - 1] == '\t')) i--;
    if (i > 0 && [text characterAtIndex:i - 1] == '\n') {
        NSUInteger lineEnd = i - 1, lineStart = lineEnd;
        while (lineStart > 0 && [text characterAtIndex:lineStart - 1] != '\n') lineStart--;
        NSString *line = Trimmed([text substringWithRange:NSMakeRange(lineStart, lineEnd - lineStart)]);
        if ([line hasPrefix:@"```"] && line.length <= 16) start = lineStart;
    }
    NSUInteger j = end;
    while (j < text.length && ([text characterAtIndex:j] == ' ' || [text characterAtIndex:j] == '\t')) j++;
    if (j < text.length && [text characterAtIndex:j] == '\n') {
        NSUInteger lineStart = j + 1, lineEnd = lineStart;
        while (lineEnd < text.length && [text characterAtIndex:lineEnd] != '\n') lineEnd++;
        NSString *line = Trimmed([text substringWithRange:NSMakeRange(lineStart, lineEnd - lineStart)]);
        if ([line isEqualToString:@"```"]) end = lineEnd;
    }
    return NSMakeRange(start, end - start);
}

+ (NSString *)processReply:(NSString *)reply conversation:(NSString *)conversationId attachments:(NSArray **)attachmentsOut imageJobs:(NSArray **)jobsOut {
    NSMutableArray *attachments = [NSMutableArray array];
    NSMutableArray *jobs = [NSMutableArray array];
    if (attachmentsOut) *attachmentsOut = attachments;
    if (jobsOut) *jobsOut = jobs;
    if (reply.length == 0 || [reply rangeOfString:@"[[["].location == NSNotFound) return reply;

    NSError *rxError = nil;
    NSRegularExpression *open = [NSRegularExpression regularExpressionWithPattern:@"\\[\\[\\[(file|image)\\s*:?\\s*([^\\]\\n]*?)\\s*\\]\\]\\]"
                                                                          options:NSRegularExpressionCaseInsensitive error:&rxError];
    if (!open) return reply;
    NSMutableString *clean = [NSMutableString string];
    NSUInteger cursor = 0;
    NSUInteger made = 0;
    while (cursor < reply.length) {
        NSTextCheckingResult *m = [open firstMatchInString:reply options:0 range:NSMakeRange(cursor, reply.length - cursor)];
        if (!m) break;
        NSString *kind = [reply substringWithRange:[m rangeAtIndex:1]].lowercaseString;
        NSString *arg = [reply substringWithRange:[m rangeAtIndex:2]];
        NSString *closeTag = [NSString stringWithFormat:@"[[[/%@]]]", kind];
        NSUInteger bodyStart = NSMaxRange(m.range);
        NSRange close = [reply rangeOfString:closeTag options:NSCaseInsensitiveSearch range:NSMakeRange(bodyStart, reply.length - bodyStart)];
        NSUInteger bodyEnd = close.location == NSNotFound ? reply.length : close.location;   // an unfinished block (cut off) still counts
        NSRange whole = NSMakeRange(m.range.location, (close.location == NSNotFound ? reply.length : NSMaxRange(close)) - m.range.location);
        NSRange withFences = RangeWithFences(reply, whole);
        if (withFences.location < cursor) withFences = whole;
        [clean appendString:[reply substringWithRange:NSMakeRange(cursor, withFences.location - cursor)]];
        cursor = NSMaxRange(withFences);
        NSString *body = [reply substringWithRange:NSMakeRange(bodyStart, bodyEnd - bodyStart)];

        if ([kind isEqualToString:@"image"]) {
            NSString *prompt = Trimmed(StripFences(body));
            NSString *size = @"1024x1024", *format = @"";
            NSSet *formats = [NSSet setWithObjects:@"png", @"jpg", @"jpeg", @"gif", @"bmp", @"tif", @"tiff", @"ico", nil];
            for (NSString *tok in [arg componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]) {
                NSString *low = tok.lowercaseString;
                if ([low rangeOfString:@"x"].location != NSNotFound && low.length >= 3 && isdigit([low characterAtIndex:0])) size = low;
                else if ([formats containsObject:low]) format = low;
            }
            if (prompt.length > 0 && jobs.count < 4) [jobs addObject:@{ @"prompt": prompt, @"size": size, @"format": format }];
            continue;
        }
        if (made >= kMaxFilesPerReply) continue;
        NSArray *argParts = [arg componentsSeparatedByString:@"|"];
        BOOL asBase64 = argParts.count > 1 && [[Trimmed(argParts[1]).lowercaseString] hasPrefix:@"base64"];
        NSString *name = SafeFileName(Trimmed(argParts.firstObject), [NSString stringWithFormat:@"file-%lu.txt", (unsigned long)made + 1]);
        if (name.pathExtension.length == 0) name = [name stringByAppendingString:@".txt"];
        NSData *data = BuildFile(name, body, asBase64);
        if (data.length == 0 || data.length > kMaxFileBytes) {
            [DiagnosticLog log:@"file block skipped: %@ (empty or too large)", name];
            continue;
        }
        NSString *errorKey = nil;
        NSDictionary *att = [AttachmentStore importGeneratedFileData:data name:name mime:MimeForName(name) conversation:conversationId errorKey:&errorKey];
        if (att) { [attachments addObject:att]; made++; [DiagnosticLog log:@"file created: %@ bytes=%lu", name, (unsigned long)data.length]; }
        else [DiagnosticLog log:@"file could not be stored: %@ (%@)", name, errorKey ?: @"?"];
    }
    if (cursor < reply.length) [clean appendString:[reply substringFromIndex:cursor]];
    NSString *result = [clean copy];
    while ([result containsString:@"\n\n\n"]) result = [result stringByReplacingOccurrencesOfString:@"\n\n\n" withString:@"\n\n"];
    return Trimmed(result);
}

#pragma mark - Instruction for the model

+ (NSString *)instructionForModel:(NSString *)modelId {
    NSString *lower = modelId.lowercaseString ?: @"";
    BOOL nativeImages = [lower containsString:@"image"] || [lower containsString:@"nano-banana"];
    NSMutableString *s = [NSMutableString stringWithString:
        @"\n\n[FILE CREATION] The app can turn a marked block in your reply into a real file that the user can open and share. "
        @"Use it whenever the user asks you to create, make, export or send a file (Word, Excel, PowerPoint, ZIP, text, code, CSV, JSON, HTML ...). "
        @"Write the block exactly like this, outside any code fence, then add one short sentence about what you made:\n"
        @"[[[file: name.ext]]]\ncontent\n[[[/file]]]\n"
        @"Content by type: .docx = Markdown (# headings, - bullets, 1. numbers, **bold**, *italic*, | tables |). "
        @".xlsx = CSV rows; start each sheet with a line \"## Sheet name\"; a value starting with = is a formula; the first row is the header. "
        @".pptx = one slide after another separated by a line with ---; \"# title\", \"- bullet\" (two spaces before - for a sub-bullet); a first slide with only a title and plain lines is the title slide. "
        @".pdf, .rtf, .odt, .epub = the same Markdown as .docx (for .epub each top-level # heading starts a new chapter). .doc = Markdown too; the app writes it as RTF, which Word opens. "
        @".ods = CSV rows like .xlsx (\"## Sheet name\" lines start a sheet; formulas are stored as text, so use .xlsx when the user needs working formulas). "
        @".zip, .tar, .tgz or .tar.gz = several files: before each file write [[[entry: folder/name.ext]]] and then its text. .gz = one text file compressed. "
        @".sqlite, .sqlite3 or .db = an SQL script (CREATE TABLE ... ; INSERT ...) that the app runs to build a real database. "
        @"Any text format = the exact text of the file: txt, md, csv, json, xml, html, htm, css, svg, yaml, yml, toml, ini, cfg, conf, log, tex, sql, bat, sh, "
        @"py, java, c, cpp, cs, js, ts, php, rb, go, swift, kt, m, obj, stl (ASCII), dxf, eml ... "
        @"For any other format whose bytes you can really produce yourself (a tiny BMP, ICO, GIF ...), write [[[file: name.ext | base64]]] with the Base64 of the bytes; never invent Base64 you cannot compute. "
        @"Write the real, complete content; never put placeholders in it. Write the file in the user's language unless asked otherwise. "
        @"Only say you made a file if you wrote the block. Formats the app cannot create (EXE, MSI, APK, DMG, ISO, DLL, PSD, AI, EPS, INDD, CDR, DWG, FBX, BLEND and other 3D or design projects, "
        @"old binary .xls and .ppt, RAR, 7Z, MOBI, AZW, DJVU, Pages, Numbers, Keynote, fonts, videos, audio): say so plainly and offer the closest format you can make (for example .xlsx instead of .xls, .pptx instead of .ppt, .zip instead of .rar). "
        @"Files the user sends are read for you: text and code as they are; DOCX, PPTX, XLSX, ODT, ODS, EPUB, RTF, PDF, ZIP, TAR, GZ and SQLite databases as their content; "
        @"images (JPG, PNG, GIF, BMP, TIFF, WEBP, ICO ...) and short videos as pictures; every other binary file (EXE, DLL, DOC, XLS, PSD, fonts, ...) as a summary of its size, checksum and readable strings, so say honestly that you could not open its real content."];
    if (!nativeImages) {
        [s appendString:@" For a picture, when the user asks you to draw or generate an image, write [[[image: 1024x1024]]] a detailed English description of the picture [[[/image]]] "
                        @"(sizes 1024x1024, 1024x1536 or 1536x1024; add png, jpg, gif, bmp, tiff or ico after the size, for example [[[image: 1024x1024 gif]]], when the user wants that file type); the app generates it with an image model and shows it in the chat. Do not describe a picture in words when the user asked for one."];
    } else {
        [s appendString:@" You can generate pictures yourself: when the user asks for an image, produce it directly."];
    }
    return s;
}

@end

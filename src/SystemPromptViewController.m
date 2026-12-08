#import "SystemPromptViewController.h"
#import "Strings.h"
#import "Theme.h"
#import "Material.h"
#import "AppSettings.h"
#import "InstructionFile.h"

@interface SystemPromptViewController () <UITextViewDelegate, UIDocumentPickerDelegate>
@property (strong, nonatomic) UIButton *importButton;
@property (strong, nonatomic) UIButton *deleteButton;
@property (copy, nonatomic) NSString *tailText;        // a very large text: what comes after the part shown in the editor, kept as it is
@property (strong, nonatomic) UILabel *hintLabel;
@property (strong, nonatomic) UITextView *textView;
@property (strong, nonatomic) UILabel *placeholderLabel;
@property (strong, nonatomic) UILabel *counterLabel;
@property (assign, nonatomic) CGFloat keyboardOverlap;
@property (assign, nonatomic) BOOL largeMode;          // a very large text: only its beginning is shown, the whole text is kept
@property (copy, nonatomic) NSString *fullText;
@property (assign, nonatomic) NSUInteger largeLineCount;
@end

@implementation SystemPromptViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.perConversation ? L(@"chat_prompt_title") : L(@"system_prompt_title");
    self.view.backgroundColor = [Theme background];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:L(@"done") style:UIBarButtonItemStyleDone target:self action:@selector(doneTapped)];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.text = self.perConversation ? L(@"chat_prompt_hint") : L(@"system_prompt_hint");
    self.hintLabel.font = [UIFont systemFontOfSize:14];
    self.hintLabel.textColor = [Theme secondaryText];
    self.hintLabel.numberOfLines = 0;
    [self.view addSubview:self.hintLabel];

    self.importButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.importButton setTitle:L(@"instr_import_button") forState:UIControlStateNormal];
    [self.importButton setTitleColor:[Theme accent] forState:UIControlStateNormal];
    self.importButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.importButton.layer.cornerRadius = MR(12, 21);   // half of the 42 pt height
    self.importButton.layer.borderWidth = 1.5;
    self.importButton.layer.borderColor = [Theme accent].CGColor;
    [self.importButton addTarget:self action:@selector(importTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.importButton];

    self.deleteButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.deleteButton setTitle:L(@"instr_delete_button") forState:UIControlStateNormal];
    [self.deleteButton setTitleColor:[Theme error] forState:UIControlStateNormal];
    [self.deleteButton setTitleColor:[[Theme error] colorWithAlphaComponent:0.35] forState:UIControlStateDisabled];
    self.deleteButton.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.deleteButton.layer.cornerRadius = MR(12, 21);
    self.deleteButton.layer.borderWidth = 1.5;
    self.deleteButton.layer.borderColor = [Theme error].CGColor;
    [self.deleteButton addTarget:self action:@selector(deleteTapped) forControlEvents:UIControlEventTouchUpInside];
    self.deleteButton.accessibilityLabel = L(@"instr_delete_button");
    [self.view addSubview:self.deleteButton];

    self.textView = [[UITextView alloc] init];
    self.textView.backgroundColor = [Theme surface];
    self.textView.layer.cornerRadius = MR(12, 16);
    self.textView.layer.borderWidth = 1;
    self.textView.layer.borderColor = [Theme border].CGColor;
    self.textView.font = [UIFont systemFontOfSize:16];
    self.textView.textColor = [Theme text];
    self.textView.tintColor = [Theme accent];
    self.textView.keyboardAppearance = [Theme keyboardAppearance];
    self.textView.textContainerInset = UIEdgeInsetsMake(12, 10, 12, 10);
    self.textView.delegate = self;
    [self.view addSubview:self.textView];
    NSString *rawInitial = self.perConversation ? (self.initialText ?: @"") : [AppSettings systemPrompt];
    [self showPromptText:rawInitial];

    self.placeholderLabel = [[UILabel alloc] init];
    self.placeholderLabel.text = L(@"system_prompt_placeholder");
    self.placeholderLabel.font = [UIFont systemFontOfSize:16];
    self.placeholderLabel.textColor = [UIColor colorWithWhite:0.6 alpha:1];
    self.placeholderLabel.numberOfLines = 0;
    self.placeholderLabel.hidden = self.textView.text.length > 0;
    [self.textView addSubview:self.placeholderLabel];

    self.counterLabel = [[UILabel alloc] init];
    self.counterLabel.font = [UIFont systemFontOfSize:12];
    self.counterLabel.textAlignment = NSTextAlignmentRight;
    [self.view addSubview:self.counterLabel];
    [self updateCounter];

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self selector:@selector(keyboardWillChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [center addObserver:self selector:@selector(keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    NSString *finalText = [self currentFullText];   // a large text is kept whole: the edited beginning plus the untouched rest
    if (self.perConversation) {
        if (self.onSave) self.onSave([AppSettings cleanedPrompt:finalText]);
    } else {
        [AppSettings setSystemPrompt:finalText];
    }
}

// Up to this many characters the text is edited here as usual. A longer one (a file with hundreds of thousands of lines) is kept
// whole and used in full, but only its beginning is shown and it cannot be edited here: a text view with millions of
// characters would freeze the screen. Import another file to replace it.
static const NSUInteger kEditableLimitChars = 200000;
static const NSUInteger kPreviewChars = 30000;

static NSUInteger CountLines(NSString *text) {
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
    const unsigned char *bytes = utf8.bytes;
    NSUInteger length = utf8.length, lines = length > 0 ? 1 : 0, position = 0;
    while (position < length) {
        const unsigned char *hit = memchr(bytes + position, '\n', length - position);
        if (!hit) break;
        lines++;
        position = (NSUInteger)(hit - bytes) + 1;
    }
    return lines;
}

- (void)showPromptText:(NSString *)text {
    NSString *clean = [AppSettings cleanedPrompt:text];
    if (clean.length > kEditableLimitChars) {
        // Only the beginning goes into the editor (a text view with millions of characters would freeze the screen); it can be
        // edited, and the rest is kept as it is and joined back when saving.
        self.largeMode = YES;
        self.fullText = clean;
        self.largeLineCount = CountLines(clean);
        NSRange safe = [clean rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, kPreviewChars)];
        self.textView.text = [clean substringWithRange:safe];
        self.tailText = [clean substringFromIndex:NSMaxRange(safe)];
        self.textView.editable = YES;
    } else {
        self.largeMode = NO;
        self.fullText = nil;
        self.tailText = nil;
        self.textView.editable = YES;
        self.textView.text = clean;
    }
    self.placeholderLabel.hidden = self.textView.text.length > 0;
    [self updateCounter];
    [self updateDeleteState];
}

- (NSString *)currentFullText {
    if (!self.largeMode) return self.textView.text ?: @"";
    return [(self.textView.text ?: @"") stringByAppendingString:self.tailText ?: @""];
}

- (void)updateDeleteState {
    BOOL hasText = [self currentFullText].length > 0;
    self.deleteButton.enabled = hasText;
    self.deleteButton.layer.borderColor = (hasText ? [Theme error] : [[Theme error] colorWithAlphaComponent:0.35]).CGColor;
}

- (void)deleteTapped {
    [self.view endEditing:YES];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:L(@"instr_delete_title") message:L(@"instr_delete_msg") preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:L(@"cancel") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:L(@"instr_delete_confirm") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        SystemPromptViewController *me = weakSelf;
        if (!me) return;
        [me showPromptText:@""];
        // saved at once, so leaving the screen by any way keeps the deletion
        if (me.perConversation) { if (me.onSave) me.onSave(@""); }
        else [AppSettings setSystemPrompt:@""];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat width = self.view.bounds.size.width;
    CGFloat height = self.view.bounds.size.height;
    CGFloat safeBottom = 0;
    if (@available(iOS 11.0, *)) safeBottom = self.view.safeAreaInsets.bottom;
    CGFloat bottom = MAX(self.keyboardOverlap, safeBottom);

    CGSize hint = [self.hintLabel sizeThatFits:CGSizeMake(width - 32, CGFLOAT_MAX)];
    self.hintLabel.frame = CGRectMake(16, 14, width - 32, ceil(hint.height));
    CGFloat deleteWidth = MIN(150, MAX(96, (width - 32) * 0.34));
    CGFloat buttonsTop = CGRectGetMaxY(self.hintLabel.frame) + 12;
    self.importButton.frame = CGRectMake(16, buttonsTop, width - 32 - deleteWidth - 10, 42);
    self.deleteButton.frame = CGRectMake(width - 16 - deleteWidth, buttonsTop, deleteWidth, 42);
    CGFloat top = CGRectGetMaxY(self.importButton.frame) + 12;
    self.counterLabel.frame = CGRectMake(16, height - bottom - 24, width - 32, 18);
    self.textView.frame = CGRectMake(16, top, width - 32, MAX(80, height - bottom - 30 - top));
    CGSize ph = [self.placeholderLabel sizeThatFits:CGSizeMake(width - 32 - 32, CGFLOAT_MAX)];
    self.placeholderLabel.frame = CGRectMake(15, 12, width - 32 - 30, ceil(ph.height));
}

- (void)updateCounter {
    if (self.largeMode) {
        self.counterLabel.text = [NSString stringWithFormat:L(@"instr_large_counter"), (unsigned long)[self currentFullText].length, (unsigned long)self.tailText.length];
        self.counterLabel.textColor = [Theme secondaryText];
        return;
    }
    NSUInteger count = self.textView.text.length;
    self.counterLabel.text = [NSString stringWithFormat:@"%lu / %lu", (unsigned long)count, (unsigned long)kEditableLimitChars];
    self.counterLabel.textColor = count >= kEditableLimitChars ? [Theme error] : [Theme secondaryText];
}

- (BOOL)textView:(UITextView *)textView shouldChangeTextInRange:(NSRange)range replacementText:(NSString *)text {
    NSString *currentText = textView.text ?: @"";
    NSUInteger current = currentText.length;
    NSUInteger safeLoc = MIN(range.location, current);
    NSUInteger safeLen = MIN(range.length, current - safeLoc);
    NSRange safeRange = NSMakeRange(safeLoc, safeLen);

    NSUInteger remainingAfterDelete = current - safeLen;
    if (remainingAfterDelete >= kEditableLimitChars && text.length > 0) {
        [self updateCounter];
        return NO;
    }

    if (remainingAfterDelete + text.length > kEditableLimitChars) {
        NSUInteger allowedLen = kEditableLimitChars - remainingAfterDelete;
        NSRange seqRange = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, MIN(allowedLen, text.length))];
        NSString *fitted = [text substringWithRange:seqRange];
        NSString *updated = [currentText stringByReplacingCharactersInRange:safeRange withString:fitted];
        textView.text = updated;
        NSUInteger caret = safeLoc + fitted.length;
        textView.selectedRange = NSMakeRange(caret, 0);
        [self textViewDidChange:textView];
        return NO;
    }

    return YES;
}

- (void)textViewDidChange:(UITextView *)textView {
    if (textView.text.length > kEditableLimitChars) {
        NSString *cleaned = [AppSettings cleanedPrompt:textView.text];
        textView.text = cleaned.length > kEditableLimitChars ? [cleaned substringToIndex:kEditableLimitChars] : cleaned;
    }
    self.placeholderLabel.hidden = textView.text.length > 0;
    [self updateCounter];
    [self updateDeleteState];
}

#pragma mark - Import from a file

- (void)importTapped {
    [self.view endEditing:YES];
    // .clmn is a plain text file under another name: any file can be picked, the content is read as text.
    UIDocumentPickerViewController *picker =
        [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.data", @"public.text", @"public.content"] inMode:UIDocumentPickerModeImport];
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (urls.firstObject) [self importFromURL:urls.firstObject];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {}

- (void)importFromURL:(NSURL *)url {
    __weak typeof(self) weakSelf = self;
    [InstructionFile importFromURL:url presenter:self existing:[self currentFullText] apply:^(NSString *finalText) {
        SystemPromptViewController *me = weakSelf;
        if (!me) return;
        [me showPromptText:finalText];
        me.textView.selectedRange = NSMakeRange(0, 0);
        [me.textView scrollRangeToVisible:NSMakeRange(0, 0)];
    }];
}

- (void)doneTapped {
    [self.view endEditing:YES];
    [self.navigationController popViewControllerAnimated:YES];
}

#pragma mark - Keyboard

- (void)keyboardWillChange:(NSNotification *)note {
    CGRect endFrame = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect local = [self.view convertRect:endFrame fromView:nil];
    self.keyboardOverlap = MAX(0, CGRectGetMaxY(self.view.bounds) - local.origin.y);
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)keyboardWillHide:(NSNotification *)note {
    self.keyboardOverlap = 0;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

@end

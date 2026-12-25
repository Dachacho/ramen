// Native macOS WKWebView host for Ramen.
// Runs the bundled Blood `ramen-server` in `--headless` mode and displays the
// real `web/` UI in a native AppKit + WebKit window (no Chromium/Electron).

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <signal.h>
#include <unistd.h>

static NSString *kRamenBgHex = @"#16130f";

static NSColor *RamenBgColor(void) {
    return [NSColor colorWithSRGBRed:22.0 / 255.0
                               green:19.0 / 255.0
                                blue:15.0 / 255.0
                               alpha:1.0];
}

static BOOL ShouldExecServerDirectly(int argc, const char *argv[]) {
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        if (strcmp(a, "--headless") == 0 ||
            strcmp(a, "-headless") == 0 ||
            strcmp(a, "--version") == 0 ||
            strcmp(a, "-version") == 0 ||
            strcmp(a, "--help") == 0 ||
            strcmp(a, "-help") == 0 ||
            strcmp(a, "-h") == 0 ||
            strcmp(a, "--preview") == 0 ||
            strcmp(a, "--smoke") == 0 ||
            strcmp(a, "--e2e-scripted") == 0) {
            return YES;
        }
    }
    return NO;
}

@interface RamenAppDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate>
@property (strong) NSWindow *window;
@property (strong) WKWebView *webView;
@property (strong) NSTask *serverTask;
@property (strong) NSPipe *stderrPipe;
@property (strong) NSMutableString *stderrBuffer;
@property (copy) NSString *lastErrorLine;
@property (strong) NSURL *targetURL;
@property (assign) NSInteger navRetries;
@property (assign) BOOL didLoadURL;
@property (assign) BOOL shuttingDown;
@property (strong) NSArray<NSString *> *extraArgs;
@end

@implementation RamenAppDelegate

- (void)setupMainMenu {
    NSMenu *mainMenu = [[NSMenu alloc] init];

    // App menu
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:appItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"Hide Ramen" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *hideOthers = [appMenu addItemWithTitle:@"Hide Others" action:@selector(hideOtherApplications:) keyEquivalent:@"h"];
    hideOthers.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit Ramen" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;

    // Edit menu (required for Cmd+C/V/X/A/Z in WKWebView)
    NSMenuItem *editItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    NSMenuItem *redo = [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    redo.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;

    // View menu
    NSMenuItem *viewItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:viewItem];
    NSMenu *viewMenu = [[NSMenu alloc] initWithTitle:@"View"];
    [viewMenu addItemWithTitle:@"Reload" action:@selector(reloadPage:) keyEquivalent:@"r"];
    [viewMenu addItem:[NSMenuItem separatorItem]];
    [viewMenu addItemWithTitle:@"Actual Size" action:@selector(resetZoom:) keyEquivalent:@"0"];
    [viewMenu addItemWithTitle:@"Zoom In" action:@selector(zoomIn:) keyEquivalent:@"+"];
    [viewMenu addItemWithTitle:@"Zoom Out" action:@selector(zoomOut:) keyEquivalent:@"-"];
    viewItem.submenu = viewMenu;

    // Window menu
    NSMenuItem *winItem = [[NSMenuItem alloc] init];
    [mainMenu addItem:winItem];
    NSMenu *winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [winMenu addItemWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
    [winMenu addItem:[NSMenuItem separatorItem]];
    [winMenu addItemWithTitle:@"Close Window" action:@selector(performClose:) keyEquivalent:@"w"];
    winItem.submenu = winMenu;

    [NSApp setMainMenu:mainMenu];
    [NSApp setWindowsMenu:winMenu];
}

- (void)reloadPage:(id)sender {
    (void)sender;
    [self.webView reload];
}

- (void)resetZoom:(id)sender {
    (void)sender;
    self.webView.pageZoom = 1.0;
}

- (void)zoomIn:(id)sender {
    (void)sender;
    self.webView.pageZoom = MIN(2.0, self.webView.pageZoom + 0.1);
}

- (void)zoomOut:(id)sender {
    (void)sender;
    self.webView.pageZoom = MAX(0.6, self.webView.pageZoom - 0.1);
}

- (void)setupWindow {
    NSRect frame = NSMakeRect(0, 0, 1280, 840);
    NSWindowStyleMask style = NSWindowStyleMaskTitled |
                              NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable |
                              NSWindowStyleMaskResizable;
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:style
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
    self.window.title = @"ramen";
    self.window.minSize = NSMakeSize(720, 520);
    self.window.backgroundColor = RamenBgColor();
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.titlebarAppearsTransparent = YES;
    self.window.delegate = self;
    [self.window center];
    [self.window setFrameAutosaveName:@"RamenMainWindow"];

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.preferences.elementFullscreenEnabled = YES;

    self.webView = [[WKWebView alloc] initWithFrame:self.window.contentView.bounds configuration:cfg];
    self.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.webView.navigationDelegate = self;
    self.webView.UIDelegate = self;
    [self.webView setValue:@NO forKey:@"drawsBackground"];
    if (@available(macOS 13.3, *)) {
        self.webView.inspectable = YES;
    }

    [self.window.contentView addSubview:self.webView];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)loadTargetURL {
    if (!self.targetURL) {
        return;
    }
    self.didLoadURL = YES;
    NSURLRequest *req = [NSURLRequest requestWithURL:self.targetURL];
    [self.webView loadRequest:req];
}

- (void)handleStderrLine:(NSString *)line {
    if (line.length == 0) {
        return;
    }
    fprintf(stderr, "%s\n", line.UTF8String);
    self.lastErrorLine = line;

    NSRange openRange = [line rangeOfString:@"open http://"];
    if (openRange.location == NSNotFound) {
        openRange = [line rangeOfString:@"open https://"];
    }
    if (openRange.location != NSNotFound && !self.didLoadURL) {
        NSString *urlStr = [[line substringFromIndex:openRange.location + 5]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (url) {
            self.targetURL = url;
            self.navRetries = 0;
            dispatch_async(dispatch_get_main_queue(), ^{
                [self loadTargetURL];
            });
        }
    }
}

- (void)startServer {
    NSString *exeDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
    NSString *serverBin = [exeDir stringByAppendingPathComponent:@"ramen-server"];
    NSString *webDir = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"web"];

    NSMutableArray<NSString *> *args = [NSMutableArray arrayWithObject:@"--headless"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:webDir]) {
        [args addObject:@"--static-root"];
        [args addObject:webDir];
    }
    if (self.extraArgs.count > 0) {
        [args addObjectsFromArray:self.extraArgs];
    }

    self.stderrPipe = [NSPipe pipe];
    self.stderrBuffer = [NSMutableString string];

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:serverBin];
    task.arguments = args;
    task.standardError = self.stderrPipe;

    __weak typeof(self) weakSelf = self;
    self.stderrPipe.fileHandleForReading.readabilityHandler = ^(NSFileHandle *handle) {
        NSData *data = [handle availableData];
        if (data.length == 0) {
            handle.readabilityHandler = nil;
            return;
        }
        NSString *chunk = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!chunk) {
            return;
        }
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        @synchronized(strongSelf.stderrBuffer) {
            [strongSelf.stderrBuffer appendString:chunk];
            while (YES) {
                NSRange nl = [strongSelf.stderrBuffer rangeOfString:@"\n"];
                if (nl.location == NSNotFound) {
                    break;
                }
                NSString *line = [strongSelf.stderrBuffer substringToIndex:nl.location];
                [strongSelf.stderrBuffer deleteCharactersInRange:NSMakeRange(0, nl.location + 1)];
                [strongSelf handleStderrLine:line];
            }
        }
    };

    task.terminationHandler = ^(NSTask *finished) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.shuttingDown) {
            return;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (strongSelf.shuttingDown) {
                return;
            }
            NSAlert *alert = [[NSAlert alloc] init];
            alert.alertStyle = NSAlertStyleCritical;
            alert.messageText = @"Ramen server stopped";
            alert.informativeText = strongSelf.lastErrorLine.length > 0
                ? strongSelf.lastErrorLine
                : [NSString stringWithFormat:@"ramen-server exited with status %d.", finished.terminationStatus];
            [alert addButtonWithTitle:@"Quit"];
            [alert runModal];
            [NSApp terminate:nil];
        });
    };

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        NSAlert *alert = [[NSAlert alloc] init];
        alert.alertStyle = NSAlertStyleCritical;
        alert.messageText = @"Failed to launch Ramen server";
        alert.informativeText = err.localizedDescription ?: serverBin;
        [alert addButtonWithTitle:@"Quit"];
        [alert runModal];
        [NSApp terminate:nil];
        return;
    }
    self.serverTask = task;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [self setupMainMenu];
    [self setupWindow];
    [self startServer];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    if (!flag) {
        [self.window makeKeyAndOrderFront:nil];
    }
    return YES;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    self.shuttingDown = YES;
    self.stderrPipe.fileHandleForReading.readabilityHandler = nil;
    if (self.serverTask && self.serverTask.isRunning) {
        [self.serverTask terminate];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
        while (self.serverTask.isRunning && [deadline timeIntervalSinceNow] > 0) {
            usleep(20000);
        }
        if (self.serverTask.isRunning) {
            kill(self.serverTask.processIdentifier, SIGKILL);
        }
    }
}

#pragma mark - WKNavigationDelegate

- (BOOL)isLocalServerURL:(NSURL *)url {
    if (!url || !self.targetURL) {
        return NO;
    }
    NSString *h1 = url.host.lowercaseString ?: @"";
    NSString *h2 = self.targetURL.host.lowercaseString ?: @"";
    NSNumber *p1 = url.port;
    NSNumber *p2 = self.targetURL.port;
    BOOL sameHost = [h1 isEqualToString:h2] ||
                    (([h1 isEqualToString:@"localhost"] || [h1 isEqualToString:@"127.0.0.1"]) &&
                     ([h2 isEqualToString:@"localhost"] || [h2 isEqualToString:@"127.0.0.1"]));
    BOOL samePort = (p1 == nil && p2 == nil) || [p1 isEqualToNumber:p2];
    return sameHost && samePort;
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction
decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSURL *url = navigationAction.request.URL;
    if (navigationAction.navigationType == WKNavigationTypeLinkActivated &&
        url && ![self isLocalServerURL:url] &&
        ([url.scheme isEqualToString:@"http"] || [url.scheme isEqualToString:@"https"])) {
        [[NSWorkspace sharedWorkspace] openURL:url];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)webView:(WKWebView *)webView
didFailProvisionalNavigation:(WKNavigation *)navigation
      withError:(NSError *)error {
    (void)webView;
    (void)navigation;
    (void)error;
    // Server prints `open http://...` just before binding; retry briefly.
    if (self.targetURL && self.navRetries < 40 && !self.shuttingDown) {
        self.navRetries += 1;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            [self loadTargetURL];
        });
    }
}

#pragma mark - WKUIDelegate

- (WKWebView *)webView:(WKWebView *)webView
createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
   forNavigationAction:(WKNavigationAction *)navigationAction
        windowFeatures:(WKWindowFeatures *)windowFeatures {
    (void)webView;
    (void)configuration;
    (void)windowFeatures;
    NSURL *url = navigationAction.request.URL;
    if (url) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
    return nil;
}

- (void)webView:(WKWebView *)webView
runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(NSArray<NSURL *> * _Nullable))completionHandler {
    (void)webView;
    (void)frame;
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.allowsMultipleSelection = parameters.allowsMultipleSelection;
    panel.canChooseDirectories = parameters.allowsDirectories;
    panel.canChooseFiles = YES;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse result) {
        if (result == NSModalResponseOK) {
            completionHandler(panel.URLs);
        } else {
            completionHandler(nil);
        }
    }];
}

- (void)webView:(WKWebView *)webView
runJavaScriptAlertPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(void))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        (void)r;
        completionHandler();
    }];
}

- (void)webView:(WKWebView *)webView
runJavaScriptConfirmPanelWithMessage:(NSString *)message
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(BOOL))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = message ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Cancel"];
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        completionHandler(r == NSAlertFirstButtonReturn);
    }];
}

- (void)webView:(WKWebView *)webView
runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt
    defaultText:(NSString *)defaultText
initiatedByFrame:(WKFrameInfo *)frame
completionHandler:(void (^)(NSString * _Nullable))completionHandler {
    (void)webView;
    (void)frame;
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = prompt ?: @"";
    [alert addButtonWithTitle:@"OK"];
    [alert addButtonWithTitle:@"Cancel"];
    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 280, 24)];
    input.stringValue = defaultText ?: @"";
    alert.accessoryView = input;
    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse r) {
        if (r == NSAlertFirstButtonReturn) {
            completionHandler(input.stringValue);
        } else {
            completionHandler(nil);
        }
    }];
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (ShouldExecServerDirectly(argc, argv)) {
            NSString *exeDir = [[[NSBundle mainBundle] executablePath] stringByDeletingLastPathComponent];
            NSString *serverBin = [exeDir stringByAppendingPathComponent:@"ramen-server"];
            char **execArgs = calloc((size_t)argc + 1, sizeof(char *));
            execArgs[0] = strdup(serverBin.UTF8String);
            for (int i = 1; i < argc; i++) {
                execArgs[i] = strdup(argv[i]);
            }
            execv(execArgs[0], execArgs);
            perror("execv ramen-server");
            return 127;
        }

        NSMutableArray<NSString *> *extra = [NSMutableArray array];
        for (int i = 1; i < argc; i++) {
            NSString *arg = [NSString stringWithUTF8String:argv[i]];
            // Ignore macOS LaunchServices process serial number flag.
            if ([arg hasPrefix:@"-psn_"]) {
                continue;
            }
            [extra addObject:arg];
        }

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];

        RamenAppDelegate *delegate = [[RamenAppDelegate alloc] init];
        delegate.extraArgs = extra;
        [NSApp setDelegate:delegate];
        [NSApp run];
    }
    return 0;
}

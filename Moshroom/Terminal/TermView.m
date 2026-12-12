////////////////////////////////////////////////////////////////////////////////
//
// M O S H R O O M
//
// Copyright (C) 2026 Moshroom
//
// This file is part of Moshroom.
//
// Moshroom is free software: you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation, either version 3 of the License, or
// (at your option) any later version.
//
// Moshroom is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with Moshroom. If not, see <http://www.gnu.org/licenses/>.
//
////////////////////////////////////////////////////////////////////////////////

#import "TermView.h"
#import "TermDevice.h"
#import "MoshroomDefaults.h"
#import "MoshFont.h"
#import "MoshTheme.h"
#import "TermJS.h"
#import <AVFoundation/AVFoundation.h>

#import "Moshroom-Swift.h"

NSString * TermViewReadyNotificationKey = @"TermViewReadyNotificationKey";
NSString * TermViewTitleDidChangeNotificationKey = @"TermViewTitleDidChangeNotificationKey";

struct winsize __winSizeFromJSON(NSDictionary *json) {
  struct winsize res;
  res.ws_col = [json[@"cols"] integerValue];
  res.ws_row = [json[@"rows"] integerValue];
  res.ws_xpixel = 0;
  res.ws_ypixel = 0;
  
  return res;
}


@interface TermView () <WKScriptMessageHandler, WKUIDelegate, WKNavigationDelegate>
@end

@implementation TermView {
  WKWebViewGesturesInteraction *_gestureInteraction;
  // Select-to-copy: gestures, handles, the copy pill and the clipboard (TerminalSelection.swift).
  TerminalSelectionController *_selection;
  
  BOOL _webViewConstrained;
  BOOL _jsIsBusy;
  dispatch_queue_t _jsQueue;
  NSMutableString *_jsBuffer;
  
  UIView *_coverView;

  // The program's own terminal title (OSC 0/2), captured live from JS on every change and stored
  // here so the tab name survives even if WKWebView.title lags behind document.title. See -title.
  NSString *_oscTitle;

  // WebKit jettison recovery (see webViewWebContentProcessDidTerminate:): the next terminalReady
  // is a RECOVERY, not a first load — re-apply live UI state and nudge the session to repaint.
  BOOL _recoveringFromJettison;
  // The process died while this tab was hidden/backgrounded — reload deferred to the moment the
  // tab is next shown (reloading a hidden tab under memory pressure would just get killed again).
  BOOL _needsReloadOnReveal;
  // Composer sends that arrived while the page was not ready: each is [text, submit], delivered in
  // order once it is (see -pasteString:submit:).
  NSMutableArray<NSArray *> *_pendingPastes;
  // Local prompt input that arrived before the page was ready (see -processKB:).
  NSMutableString *_pendingKB;
  // When this terminal last opened a link (see -_openLink:).
  NSTimeInterval _lastLinkOpen;

#if DEBUG
  // Dev-only JS console poller (see _startDebugJSProbe).
  NSTimer *_debugProbeTimer;
#endif
}


- (instancetype)initWithFrame:(CGRect)frame termUIState:(TermUIState *)termUIState
{
  self = [super initWithFrame:frame];

  if (!self) {
    return self;
  }

  _jsQueue = dispatch_queue_create(@"TermView.js".UTF8String, DISPATCH_QUEUE_SERIAL);
  _jsBuffer = [[NSMutableString alloc] init];

  self.termUIState = termUIState;

  [self _addWebView];
  
  _coverView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, frame.size.width, frame.size.height)];
  _coverView.backgroundColor = [UIColor moshroomBackground];
  [self addSubview:_coverView];
  
  return self;
}

- (void)setBackgroundColor:(UIColor *)backgroundColor {
  if (!backgroundColor) {
    return;
  }
  [super setBackgroundColor:backgroundColor];
  _webView.backgroundColor = backgroundColor;
  // Keep the webview's own scroll layer the terminal colour too, so any region WebKit hasn't
  // painted yet during a fast TUI scroll shows the theme background, never a black strip.
  _webView.scrollView.backgroundColor = backgroundColor;
  _coverView.backgroundColor = backgroundColor;
}

- (void)layoutSubviews {
  [super layoutSubviews];

  _coverView.frame = self.bounds;
  [self bringSubviewToFront:_coverView];
  // The loader rides above the cover too: it is transparent, so during a first load it turns over
  // the plain cover instead of waiting under it and blinking when the cover goes.
  if (self.moshroomOverlay) {
    [self bringSubviewToFront:self.moshroomOverlay];
  }
}


// SpaceController already pins the terminal inside the safe area (with the floating-bar strips), so
// the web view fills this view edge-to-edge — report a zero inset so the framework doesn't inset it
// a second time.
- (UIEdgeInsets)safeAreaInsets {
  return UIEdgeInsetsZero;
}

- (BOOL)canBecomeFirstResponder {
  return NO;
}

- (void)setUserInteractionEnabled:(BOOL)userInteractionEnabled {
  [super setUserInteractionEnabled:userInteractionEnabled];
  [_webView setUserInteractionEnabled:userInteractionEnabled];
}

#if DEBUG
// MOSHROOM DEV PROBE (DEBUG builds only) — a file-driven JS console for the terminal web view, so a
// rendering question ("what does hterm think its scroll state is?") can be answered from the CLI
// without attaching a debugger. Write JS into <AppSupport>/Moshroom/jsq.txt; the result lands in
// jsout.txt. Never compiled into a release build.
- (NSString *)_debugProbeDir
{
  NSString *dir = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject
                   stringByAppendingPathComponent:@"Moshroom"];
  [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
  return dir;
}

- (void)_startDebugJSProbe
{
  if ([NSProcessInfo.processInfo.arguments containsObject:@"-moshroom-store-capture"]) { return; }
  if (_debugProbeTimer) {
    return;
  }
  __weak typeof(self) weakSelf = self;
  _debugProbeTimer = [NSTimer scheduledTimerWithTimeInterval:0.35 repeats:YES block:^(NSTimer *timer) {
    typeof(self) sself = weakSelf;
    // Only the VISIBLE terminal answers. With the "show only the current terminal" invariant in
    // SpaceController, exactly one live terminal is ever unhidden, so this identifies the current tab
    // unambiguously (before that fix several tabs qualified and whichever timer fired first consumed
    // the query, which made answers come from arbitrary tabs).
    if (!sself || sself.window == nil || sself.isHidden) {
      return;
    }
    NSString *qPath = [[sself _debugProbeDir] stringByAppendingPathComponent:@"jsq.txt"];
    NSString *js = [NSString stringWithContentsOfFile:qPath encoding:NSUTF8StringEncoding error:nil];
    if (js.length == 0) {
      return;
    }
    [[NSFileManager defaultManager] removeItemAtPath:qPath error:nil];
    NSString *outPath = [[sself _debugProbeDir] stringByAppendingPathComponent:@"jsout.txt"];
    [sself->_webView evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
      NSString *out = error ? [NSString stringWithFormat:@"ERROR: %@", error.localizedDescription]
                            : [NSString stringWithFormat:@"%@", result];
      [out writeToFile:outPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }];
  }];
}
#endif

- (void)_addWebView
{
  WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
  if (@available(iOS 18.0, *)) {
    configuration.writingToolsBehavior = UIWritingToolsBehaviorNone;
  }
  configuration.defaultWebpagePreferences.preferredContentMode = WKContentModeDesktop;
//  configuration.limitsNavigationsToAppBoundDomains = YES;
  [configuration.userContentController addScriptMessageHandler:self name:@"interOp"];

  _webView = [[SmarterTermInput alloc] initWithFrame:CGRectZero configuration:configuration];
  _webView.UIDelegate = self;
  // Only for webViewWebContentProcessDidTerminate: — WebKit killing the content process of a
  // (typically hidden) terminal used to leave the tab blank forever; now it recovers. See below.
  _webView.navigationDelegate = self;
  // An opaque WKWebView ignores its backgroundColor for not-yet-painted regions and shows WebKit's
  // own default backing — which is what flashes as a black strip during a fast TUI scroll. Making it
  // non-opaque composites it over backgroundColor / scrollView.backgroundColor (both synced to the
  // terminal colour in setBackgroundColor:), so an unpainted area is always the theme background.
  _webView.opaque = NO;

#if DEBUG
  // Dev builds only: let Safari's Web Inspector attach to the terminal, and start the file-driven
  // JS probe used to diagnose rendering/scroll behaviour from the command line.
  if (@available(iOS 16.4, *)) {
    _webView.inspectable = YES;
  }
  [self _startDebugJSProbe];
#endif

   _gestureInteraction = [[WKWebViewGesturesInteraction alloc] initWithJsScrollerPath:@"t.scrollPort_.scroller_"];
  [_webView addInteraction:_gestureInteraction];
  
  [self addSubview:_webView];

  // After the web view: the handles and the pill ride ABOVE it, in this view, so their touches
  // never reach the web view's own recognizers.
  _selection = [[TerminalSelectionController alloc] initWithWebView:_webView host:self];
  _gestureInteraction.selection = _selection;
  __weak typeof(self) weakSelf = self;
  _selection.onSelectionStateChange = ^{
    [weakSelf.device viewSelectionChanged];
  };
}

- (void)didMoveToWindow {
  [super didMoveToWindow];
  if (!self.window || _webViewConstrained) return;
  _webViewConstrained = YES;

  // SpaceController already reserves the safe area and the floating bars.
  // Leave the glyphs a small margin, or use the external display's insets.
  UIEdgeInsets inset = self.window.screen == UIScreen.mainScreen
    ? UIEdgeInsetsMake(6, 6, 6, 6) : self.window.safeAreaInsets;
  _webView.translatesAutoresizingMaskIntoConstraints = NO;
  NSLayoutConstraint *keyboard = [_webView.bottomAnchor constraintEqualToAnchor:self.keyboardLayoutGuide.topAnchor];
  keyboard.priority = UILayoutPriorityDefaultHigh;
  [NSLayoutConstraint activateConstraints:@[
    [_webView.topAnchor constraintEqualToAnchor:self.topAnchor constant:inset.top],
    [_webView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:inset.left],
    [_webView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-inset.right],
    [_webView.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-inset.bottom],
    [_webView.heightAnchor constraintGreaterThanOrEqualToConstant:50],
    keyboard
  ]];
}

- (NSString *)title {
  // Prefer the OSC title captured live from JS (reliable the instant opencode/ssh/vim set it);
  // fall back to the web view's document title.
  if (_oscTitle.length) {
    return _oscTitle;
  }
  return _webView.title;
}

- (void)load
{
  [_webView.configuration.userContentController addUserScript:[self _termInitScriptWithTermUIState:self.termUIState]];

  NSString *path = [[NSBundle mainBundle] pathForResource:@"term" ofType:@"html"];
  NSURL *url = [NSURL fileURLWithPath:path];
  [_webView loadFileURL:url allowingReadAccessToURL:url];
}

// The terminal page may only ever be term.html itself (the first load, and the reload after a
// jettison). Anything else a page could try (a link, a script setting location, a form) is
// cancelled: links reach the device through the native openLink path, never by navigating here.
- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
  NSURL *url = navigationAction.request.URL;
  NSString *termPath = [[NSBundle mainBundle] pathForResource:@"term" ofType:@"html"];
  BOOL ownPage = url.isFileURL && termPath
    && [url.URLByResolvingSymlinksInPath.path isEqualToString:[NSURL fileURLWithPath:termPath].URLByResolvingSymlinksInPath.path];
  BOOL blank = [url.absoluteString isEqualToString:@"about:blank"];
  decisionHandler((ownPage || blank) ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

// WebKit silently killed this terminal's web content process (memory pressure — typically it
// picks a hidden background tab). The native session is untouched: only the RENDERER died,
// taking hterm and the on-screen transcript with it — without recovery the tab stays blank
// forever. Reload term.html (the init user script is still registered on the
// userContentController, so hterm rebuilds and posts terminalReady again) — but only while
// actually being looked at: a hidden tab defers to moshroomReloadIfNeeded, fired when it is
// next shown, so memory pressure can't start a kill/reload churn loop.
- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView
{
  _isReady = NO;
  // The renderer may have died in the MIDDLE of an evaluateJavaScript, and that call's completion
  // handler — the only thing that clears _jsIsBusy — will then never arrive. Left latched, -write:
  // would append to _jsBuffer forever and the recovered tab, live session and all, would never
  // print another byte: a terminal that looks fine and is permanently mute. Unlatch here; the
  // buffered output is flushed once the reloaded page reports ready.
  [self _resetJSPipelineLatch];
  BOOL visible = self.window != nil && !self.isHidden
    && self.window.windowScene.activationState == UISceneActivationStateForegroundActive;
  [MoshLogBridge log:@"session" message:[NSString stringWithFormat:@"renderer gone (visible=%@)", visible ? @"yes" : @"no"]];
  if (visible) {
    [self _reloadAfterJettison];
  } else {
    _needsReloadOnReveal = YES;
  }
}

- (void)_resetJSPipelineLatch
{
  dispatch_async(_jsQueue, ^{
    _jsIsBusy = NO;
  });
}

- (void)moshroomReloadIfNeeded
{
  if (!_needsReloadOnReveal) {
    return;
  }
  _needsReloadOnReveal = NO;
  [self _reloadAfterJettison];
}

- (void)_reloadAfterJettison
{
  _recoveringFromJettison = YES;
  [MoshLogBridge log:@"session" message:@"rebuilding the terminal page"];
  id tc = self.termController;
  if ([tc respondsToSelector:@selector(moshroomTermViewWillRebuild)]) {
    [tc performSelector:@selector(moshroomTermViewWillRebuild)];
  }
  // Re-issue the original file load rather than -reload — after a process crash a file URL's
  // sandbox extension can be stale. The init user script is NOT re-added: it is still registered.
  NSString *path = [[NSBundle mainBundle] pathForResource:@"term" ofType:@"html"];
  NSURL *url = [NSURL fileURLWithPath:path];
  [_webView loadFileURL:url allowingReadAccessToURL:url];
}

- (void)applyTermUIState:(TermUIState *)termUIState
{
  // The grid size belongs to the page that is up: an archived state (a restored tab) carries the
  // size of the run it was saved in.
  if (_isReady && termUIState != _termUIState) {
    termUIState.rows = _termUIState.rows;
    termUIState.cols = _termUIState.cols;
  }
  self.termUIState = termUIState;

  NSArray<NSString *> *commands = [self _jsCommandsForTermUIState:termUIState];
  NSString *js = [commands componentsJoinedByString:@"\n"];
  [_webView evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
    [self _syncTerminalState];
  }];
}

// Reads back terminal-side state after JS changes. Currently just bgColor,
// but could grow into a larger state dict as needed.
- (void)_syncTerminalState
{
  [_webView evaluateJavaScript:@"_colorComponents(t.scrollPort_.screen_.style.backgroundColor)"
             completionHandler:^(NSArray *bgColor, NSError *error) {
    if (bgColor && [bgColor count] == 3) {
      self.backgroundColor = [UIColor colorWithRed:[bgColor[0] floatValue] / 255.0f
                                             green:[bgColor[1] floatValue] / 255.0f
                                              blue:[bgColor[2] floatValue] / 255.0f
                                             alpha:1];
    }
  }];
}

- (void)setWidth:(NSInteger)count
{
  [_webView evaluateJavaScript:term_setWidth(count) completionHandler:nil];
}

- (void)cleanSelection
{
  [_selection clear];
}

- (BOOL)hasSelection
{
  return _selection.hasSelection;
}

- (CGRect)selectionRect
{
  return [_selection selectionRect];
}

- (TerminalSelectionController *)selectionController
{
  return _selection;
}

- (void)setCursorBlink:(BOOL)state
{
  [_webView evaluateJavaScript:term_setCursorBlink(state) completionHandler:nil];
}

- (void)increaseFontSize
{
  [_webView evaluateJavaScript:term_increaseFontSize() completionHandler:nil];
}

- (void)decreaseFontSize
{
  [_webView evaluateJavaScript:term_decreaseFontSize() completionHandler:nil];
}

- (void)resetFontSize
{
  [_webView evaluateJavaScript:term_setFontSize([MoshroomDefaults selectedFontSize]) completionHandler:nil];
}

- (void)setClipboardWrite:(BOOL)state {
  [_webView evaluateJavaScript:term_setClipboardWrite(state) completionHandler:nil];
}

- (void)focus {
  _gestureInteraction.focused = YES;
}

- (void)blur {
  _gestureInteraction.focused = NO;
}

- (void)processKB:(NSString *)str {
  // The local prompt's line editor lives in the page: input that arrives before the page is ready
  // (a Quick Connect tap while a fresh launch is still loading WebKit) waits for it instead of vanishing.
  if (!_isReady) {
    if (!_pendingKB) {
      _pendingKB = [NSMutableString string];
    }
    if (_pendingKB.length < 4096) {
      [_pendingKB appendString:str ?: @""];
    }
    return;
  }
  [self _evalJSScript: term_processKB(str)];
}

- (void)displayInput:(NSString *)input {
  [self _evalJSScript: term_displayInput(input, NO)];
}

// Write data to terminal control
- (void)write:(NSString *)data
{
  dispatch_async(_jsQueue, ^{
    [_jsBuffer appendString:data];

    if (_jsIsBusy) {
      return;
    }
    // No terminal page to write into: it is being rebuilt after WebKit killed its renderer. Hold the
    // output for the ready (which flushes it); evaluated now it would land in a page with no terminal
    // yet and vanish, which is how a session resumed at that moment lost its first full screen and
    // left only later differences on a blank page. Bounded: a session that streams while its renderer
    // is gone would otherwise grow this without end; what gets dropped, mosh repaints and anything
    // else redraws on the recovery resize (see TermController.moshroomTermViewDidRecover).
    if (!_isReady) {
      if (_jsBuffer.length > 1024 * 1024) {
        [_jsBuffer setString:@""];
      }
      return;
    }

    NSString * buffer = _jsBuffer;
    if (buffer.length == 0) {
      return;
    }
  
    _jsIsBusy = YES;
    _jsBuffer = [[NSMutableString alloc] init];
    
    NSString *jsScript = term_write(buffer);
    [self _evalJSScript:jsScript];
  });
}

// Whether the terminal shows any text right now (see TermController's catch-up loader). A page that
// is not there, or not ready, answers no.
- (void)moshroomScreenHasContent:(void (^)(BOOL hasContent))completion
{
  if (!_isReady) {
    completion(NO);
    return;
  }
  [_webView evaluateJavaScript:@"term_screenHasContent();" completionHandler:^(id result, NSError *error) {
    completion(!error && [result respondsToSelector:@selector(boolValue)] && [result boolValue]);
  }];
}

// Moshroom: the user just sent input to the session — bring the viewport back to the live end (see
// term_scrollToBottom in term.js). Called from TermDevice's single input choke point, so it covers
// every way input reaches a session: the composer, quick keys, the hardware-keyboard probe, control
// bytes and pastes. Cheap and idempotent (JS bails when already at the end), and NOT serialized
// behind the output pipeline: it must land promptly, and any output that follows keeps the viewport
// pinned at the end anyway.
- (void)moshroomScrollToBottom
{
  dispatch_async(dispatch_get_main_queue(), ^{
    // Already at the live end (the overwhelmingly common case, every keystroke of a TUI session):
    // skip the round trip entirely. The native scroll view and hterm's viewport are two views of
    // the same offset, so this flag cannot disagree with the page about where it is.
    if (!_isReady || _gestureInteraction.isTailing) {
      return;
    }
    [_webView evaluateJavaScript:@"term_scrollToBottom();" completionHandler:nil];
  });
}

- (BOOL)moshroomIsTailing
{
  return _gestureInteraction.isTailing;
}

// Moshroom: reset latched display modes (alternate screen, hidden cursor, mouse reporting,
// scroll region) once a child session has returned to the local prompt. Serialized behind the
// output pipeline: it runs only after every byte the dying child wrote has been interpreted,
// so a half-flushed final frame can never re-dirty the state right after the reset.
- (void)moshroomSanitizeModes
{
  // 40 retries x 50ms = a 2s patience window. Weak self + a cap, because a webview torn down
  // mid-eval never fires its completion, _jsIsBusy would stay YES, and an uncapped strong retry
  // chain would spin forever and keep the closed tab's TermView alive.
  [self _moshroomSanitizeModesAttempt:40];
}

- (void)_moshroomSanitizeModesAttempt:(int)attemptsLeft
{
  __weak typeof(self) weakSelf = self;
  dispatch_async(_jsQueue, ^{
    typeof(self) sself = weakSelf;
    if (!sself) {
      return;
    }
    if (sself->_jsIsBusy || sself->_jsBuffer.length > 0 || !sself->_isReady) {
      if (attemptsLeft <= 0) {
        return;
      }
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), sself->_jsQueue, ^{
        [weakSelf _moshroomSanitizeModesAttempt:attemptsLeft - 1];
      });
      return;
    }
    sself->_jsIsBusy = YES;
    [sself _evalJSScript:@"term_sanitizeModes();"];
  });
}

// Runs `js` only once every byte already handed to the page has been interpreted (same patience
// window as -moshroomSanitizeModes). The completion runs on main with the result, or nil when the
// page never became idle.
- (void)moshroomEvaluateAfterPendingOutput:(NSString *)js completion:(void (^)(id _Nullable result))completion
{
  [self _moshroomEvaluate:js afterPendingOutput:40 completion:completion];
}

- (void)_moshroomEvaluate:(NSString *)js afterPendingOutput:(int)attemptsLeft completion:(void (^)(id _Nullable result))completion
{
  __weak typeof(self) weakSelf = self;
  dispatch_async(_jsQueue, ^{
    typeof(self) sself = weakSelf;
    if (!sself) {
      dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
      return;
    }
    if (sself->_jsIsBusy || sself->_jsBuffer.length > 0 || !sself->_isReady) {
      if (attemptsLeft <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(nil); });
        return;
      }
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(50 * NSEC_PER_MSEC)), sself->_jsQueue, ^{
        [weakSelf _moshroomEvaluate:js afterPendingOutput:attemptsLeft - 1 completion:completion];
      });
      return;
    }
    sself->_jsIsBusy = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
      typeof(self) mself = weakSelf;
      if (!mself) {
        completion(nil);
        return;
      }
      [mself->_webView evaluateJavaScript:js completionHandler:^(id result, NSError *error) {
        completion(error ? nil : result);
        typeof(self) cself = weakSelf;
        if (!cself) {
          return;
        }
        dispatch_async(cself->_jsQueue, ^{
          cself->_jsIsBusy = NO;
          if (cself->_jsBuffer.length > 0) {
            [cself write:@""];
          }
        });
      }];
    });
  });
}

- (void)writeB64:(NSData *)data
{
  dispatch_async(_jsQueue, ^{
    // Same as -write: while the page is being rebuilt. These are the rare chunks that are not valid
    // UTF-8, so they cannot join the text buffer; the recovery repaint redraws what they carried.
    if (!_isReady) {
      return;
    }
    _jsIsBusy = YES;

    NSString * buffer = _jsBuffer;
    _jsBuffer = [[NSMutableString alloc] init];
    
    NSString *jsScript = term_writeB64(data);
    
    if (buffer.length > 0) {
      jsScript = [term_write(buffer) stringByAppendingString:jsScript];
    }
    [self _evalJSScript:jsScript];
  });
}

- (void)_evalJSScript:(NSString *)jsScript
{
  dispatch_async(dispatch_get_main_queue(), ^{
    [_webView evaluateJavaScript: jsScript completionHandler:^(id result, NSError *error) {
      dispatch_async(_jsQueue, ^{
        _jsIsBusy = NO;
        if (_jsBuffer.length > 0) {
          [self write:@""];
        }
      });
    }];
  });
}

//  Since TermView is a WKScriptMessageHandler, it must implement the userContentController:didReceiveScriptMessage method. This is the method that is triggered each time 'interOp' is sent a message from the JavaScript code.
- (void)userContentController:(WKUserContentController *)userContentController
      didReceiveScriptMessage:(WKScriptMessage *)message
{
  NSDictionary *sentData = (NSDictionary *)message.body;
  NSString *operation = sentData[@"op"];
  NSDictionary *data = sentData[@"data"] ?: @{};

  if ([operation isEqualToString:@"sigwinch"]) {
    struct winsize newWinSize = __winSizeFromJSON(data);
    _termUIState.rows = newWinSize.ws_row;
    _termUIState.cols = newWinSize.ws_col;
    [_device viewWinSizeChanged:newWinSize];
  } else if ([operation isEqualToString:@"terminalReady"]) {
    [self _onTerminalReady:data];
  } else if ([operation isEqualToString:@"fontSizeChanged"]) {
    NSInteger size = [data[@"size"] integerValue];
    _termUIState.fontSize = size;
    [_device viewFontSizeChanged:size];
  } else if ([operation isEqualToString:@"copy"]) {
    [_device viewCopyString: data[@"content"]];
  } else if ([operation isEqualToString:@"alert"]) {
    [_device viewShowAlert:data[@"title"] andMessage:data[@"message"]];
  } else if ([operation isEqualToString:@"sendString"]) {
    // The page tags what is not plain user input (see sendString in term.js).
    NSString *string = data[@"string"];
    id device = _device;
    if ([data[@"auto"] boolValue] && [device respondsToSelector:@selector(viewSendReply:)]) {
      [device viewSendReply:string];
    } else if ([data[@"paste"] boolValue] && [device respondsToSelector:@selector(viewSendPastedString:)]) {
      [device viewSendPastedString:string];
    } else {
      [_device viewSendString:string];
    }
  } else if ([operation isEqualToString:@"line"]) {
    [_device viewSubmitLine:data[@"text"]];
  } else if ([operation isEqualToString:@"api"]) {
    [_device viewAPICall:data[@"name"] andJSONRequest:data[@"request"]];
  } else if ([operation isEqualToString:@"notify"]) {
    [data setValue:[NSNumber numberWithInt:MoshNotificationTypeOsc] forKey:@"type"];
    [_device viewNotify:data];
  } else if ([operation isEqualToString:@"ring-bell"]) {
    [_device viewDidReceiveBellRing];
  } else if ([operation isEqualToString:@"setTitle"]) {
    // The program set its terminal title (OSC 0/2) — remember it for the tab name, and tell the tab
    // chrome so the pill next to the Tabs button follows a name we do not own. Only on a real change:
    // a TUI can re-set the same title repeatedly.
    NSString *title = data[@"title"];
    if (title != _oscTitle && ![title isEqualToString:_oscTitle]) {
      _oscTitle = title;
      [[NSNotificationCenter defaultCenter] postNotificationName:TermViewTitleDidChangeNotificationKey object:self];
    }
  } else if ([operation isEqualToString:@"openLink"]) {
    [self _openLink:data[@"url"]];
  } else if ([operation isEqualToString:@"log"]) {
    [MoshLogBridge log:data[@"area"] ?: @"terminal" message:data[@"message"] ?: @""];
  }
}

// A tapped/clicked terminal hyperlink (OSC 8 anchor or a URL in the rendered text) opens on the
// DEVICE. One tap can reach here more than once — on the Mac a real DOM click on an OSC 8 anchor
// fires alongside the native tap dispatch, and a double-click doubles both — so anything inside
// a short window collapses into a single open (per terminal: a link tapped in another tab or window
// right after is a different tap). Links only ever open from a user tap (hterm calls
// openUrl exclusively from click handlers), and only web/mail schemes qualify: a remote program
// must not be able to poke tel:, facetime:, or app-custom schemes at the user.
- (void)_openLink:(NSString *)urlString
{
  NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
  if (now - _lastLinkOpen < 0.6) {
    return;
  }

  NSURL *url = [NSURL URLWithString:urlString ?: @""];
  NSString *scheme = url.scheme.lowercaseString;
  if (!scheme || !([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"] || [scheme isEqualToString:@"mailto"])) {
    return;
  }

  _lastLinkOpen = now;
  [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

- (void)_onTerminalReady:(NSDictionary *)data
{
  [_webView ready];
  // A (re)built page holds no selection: drop whatever native still showed for the old one.
  [_selection pageDidReload];
  NSArray *bgColor = data[@"bgColor"];
  if (bgColor && bgColor.count == 3) {
    UIColor *color = [UIColor colorWithRed:[bgColor[0] floatValue] / 255.0f
                                           green:[bgColor[1] floatValue] / 255.0f
                                            blue:[bgColor[2] floatValue] / 255.0f
                                           alpha:1];
    self.backgroundColor = color;
    _gestureInteraction.indicatorStyle = color.isLight ? UIScrollViewIndicatorStyleBlack : UIScrollViewIndicatorStyleWhite;
  } else {
    _gestureInteraction.indicatorStyle = UIScrollViewIndicatorStyleDefault;
  }
  
  struct winsize size = __winSizeFromJSON(data[@"size"]);
  _termUIState.rows = size.ws_row;
  _termUIState.cols = size.ws_col;
  [_device viewWinSizeChanged:size];

  BOOL recovered = _recoveringFromJettison;
  _recoveringFromJettison = NO;

  // What the session wrote while the renderer was dead is still held. A session that is about to
  // redraw the whole screen itself (a running mosh client) only wrote differences against the screen
  // that was lost, plus replays of its last bell and clipboard copy: drop it, the redraw brings
  // everything back. Decided BEFORE the page counts as ready, or the next write from that session
  // would flush the stale output into the rebuilt page first.
  id tc = self.termController;
  BOOL repaintsItself = recovered
    && [tc respondsToSelector:@selector(moshroomRecoveryRepaintsWholeScreen)]
    && [tc moshroomRecoveryRepaintsWholeScreen];
  if (repaintsItself) {
    id device = _device;
    if ([device respondsToSelector:@selector(moshroomQuietReplay)]) {
      [device moshroomQuietReplay];
    }
    dispatch_sync(_jsQueue, ^{
      [_jsBuffer setString:@""];
    });
  }

  _isReady = YES;
  if (_pendingKB.length > 0) {
    NSString *pending = [_pendingKB copy];
    [_pendingKB setString:@""];
    [self processKB:pending];
  }
  [self setDirectCursor:_directCursor];
  [_device viewIsReady];
  [[NSNotificationCenter defaultCenter] postNotificationName:TermViewReadyNotificationKey object:self];

  // On a jettison-recovery ready there is no cover view any more — guard it.
  if (_coverView) {
    [UIView transitionFromView:_coverView toView:_webView duration:0.3 options:UIViewAnimationOptionTransitionCrossDissolve completion:^(BOOL finished) {
      [_coverView removeFromSuperview];
      _coverView = nil;
    }];
    // The transition re-adds the web view on top of everything: the loader belongs above it.
    if (self.moshroomOverlay) {
      [self bringSubviewToFront:self.moshroomOverlay];
    }
  }

  if (recovered) {
    // The init user script re-applied the UI state captured at FIRST load — re-apply the live
    // one (font size / theme may have changed since), then let the controller nudge the session
    // into repainting the fresh, blank hterm.
    [self applyTermUIState:self.termUIState];
    // Anything that does not redraw itself gets its held output flushed into the rebuilt hterm.
    if (!repaintsItself) {
      [self write:@""];
    }
    if ([tc respondsToSelector:@selector(moshroomTermViewDidRecover)]) {
      [tc performSelector:@selector(moshroomTermViewDidRecover)];
    }
    [self _deliverPendingPastesAfter:0.5];
  } else {
    // Output held because the page was not ready yet (see -write:): deliver it. A no-op when empty.
    [self write:@""];
    [self _deliverPendingPastesAfter:0];
  }
}

- (BOOL)isFocused {
  return _gestureInteraction.focused;
}

- (void)apiResponse:(NSString *)name response:(NSString *)response {
  [_webView evaluateJavaScript:term_apiResponse(name, response) completionHandler:nil];
}

- (void)pasteSelection:(id)sender
{
  __weak typeof(self) weakSelf = self;
  [_selection fetchTextWithRaw:NO oneLine:NO completion:^(NSString *str) {
    TermView *sself = weakSelf;
    if (str) {
      [sself->_webView evaluateJavaScript:term_paste(str) completionHandler:nil];
    }
    [sself cleanSelection];
  }];
}

// Cmd+C (and the selection's own Copy): the page builds the text from the row model, already
// trimmed of row padding and with wrapped rows joined (see term_selText).
- (void)copy:(id)sender
{
  [_selection copyWithRaw:NO];
}

// Cmd+Shift+C: the same, keeping trailing blanks.
- (void)copyRaw:(id)sender
{
  [_selection copyWithRaw:YES];
}

- (void)paste:(id)sender
{
  NSString *str = [UIPasteboard generalPasteboard].string;
  if (str) {
    [_webView evaluateJavaScript:term_paste(str) completionHandler:nil];
  }

  [self cleanSelection];
}

// The paste goes through the page (hterm frames it as a bracketed paste when the program asked for
// that), the Enter natively a beat later so it lands outside the paste's end marker and the program
// does not read it as part of the same burst. The beat starts only once the text is OUT: the
// evaluation's completion arrives after the page has already handed the text over (its sendString
// message travels first on the same connection), so the Enter can never overtake its text, however
// busy the page is. It used to leave on a timer started next to the evaluation, which a page busy
// drawing output could outlast. An evaluation that fails (the page died under it) sends no Enter:
// submitting text that never arrived is worse than not submitting. A page being rebuilt holds both.
// Main thread (the composer).
- (void)pasteString:(NSString *)str submit:(BOOL)submit completion:(void (^)(void))completion {
  [self _pasteString:str submit:submit then:completion];
}

// `then` runs once this paste (and its Enter) has gone out, or straight away when there was nothing
// to send. A paste that has to be held keeps it until it is delivered.
- (void)_pasteString:(NSString *)str submit:(BOOL)submit then:(void (^)(void))then {
  if (!str) {
    if (then) {
      then();
    }
    return;
  }
  if (!_isReady) {
    if (!_pendingPastes) {
      _pendingPastes = [[NSMutableArray alloc] init];
    }
    [_pendingPastes addObject:@[str, @(submit), then ? [then copy] : [NSNull null]]];
    return;
  }
  __weak typeof(self) weakSelf = self;
  // Ends on a plain value, so success never depends on how an undefined result is reported.
  NSString *script = [term_paste(str) stringByAppendingString:@"true;"];
  [_webView evaluateJavaScript:script completionHandler:^(id result, NSError *error) {
    if (!submit || error) {
      if (then) {
        then();
      }
      return;
    }
    // An Enter that lands on the heels of its paste is read by the agent as part of it, a new line and
    // not "send" (Codex, for one, turns an Enter within ~120 ms of pasted input into a newline), and a
    // long text takes longer to cross the connection than a short one. tmux tabs also wait for tmux to
    // confirm the paste (see heldAfterPaste); ssh and mosh only have this beat.
    NSTimeInterval beat = str.length <= 256 ? 0.25 : MIN(1.2, 0.3 + str.length / 40000.0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(beat * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      // Part of the paste, so it is never held behind it (see TermDevice).
      id device = weakSelf.device;
      if ([device respondsToSelector:@selector(viewSendPastedString:)]) {
        [device viewSendPastedString:@"\r"];
      } else {
        [device viewSendString:@"\r"];
      }
      if (then) {
        then();
      }
    });
  }];
}

// Deliver the held composer sends, one after another, each only once the previous one (Enter
// included) has gone out. After a rebuild the page only knows the program's paste mode once the
// session has redrawn, hence the delay before the first.
- (void)_deliverPendingPastesAfter:(NSTimeInterval)delay {
  NSArray<NSArray *> *pending = _pendingPastes;
  _pendingPastes = nil;
  if (pending.count == 0) {
    return;
  }
  __weak typeof(self) weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf _deliverPastes:pending from:0];
  });
}

- (void)_deliverPastes:(NSArray<NSArray *> *)pastes from:(NSUInteger)index {
  if (index >= pastes.count) {
    return;
  }
  if (!_isReady) {
    // The page went away again: hold what is left, in order, for the next ready.
    NSArray *rest = [pastes subarrayWithRange:NSMakeRange(index, pastes.count - index)];
    if (!_pendingPastes) {
      _pendingPastes = [[NSMutableArray alloc] init];
    }
    [_pendingPastes addObjectsFromArray:rest];
    return;
  }
  NSArray *paste = pastes[index];
  void (^done)(void) = paste[2] == [NSNull null] ? nil : paste[2];
  __weak typeof(self) weakSelf = self;
  [self _pasteString:paste[0] submit:[paste[1] boolValue] then:^{
    if (done) {
      done();
    }
    [weakSelf _deliverPastes:pastes from:index + 1];
  }];
}

- (NSString *)_detectFontFamilyFromContent:(NSString *)content
{
  NSRegularExpression *regex = [NSRegularExpression
                                regularExpressionWithPattern:@"font-family:\\s*([^;]+);"
                                options:NSRegularExpressionCaseInsensitive
                                error:nil];
  __block NSString *result = nil;
  [regex enumerateMatchesInString:content
                          options:0
                            range:NSMakeRange(0, [content length])
                       usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop)
  {
    if (match && match.numberOfRanges == 2) {
     result = [content substringWithRange:[match rangeAtIndex:1]];
    }
    *stop = YES;
  }];
  return result;
}

- (NSArray<NSString *> *)_jsCommandsForTermUIState:(TermUIState *)termUIState
{
  NSMutableArray *commands = [[NSMutableArray alloc] init];
  BOOL lockdownMode = [[NSUserDefaults.standardUserDefaults objectForKey:@"LDMGlobalEnabled"] boolValue];
  MoshFont *selectedFont = [MoshFont withName: termUIState.fontName ?: [MoshroomDefaults selectedFontName]];
  MoshFont *font = (lockdownMode && selectedFont.isCustom) ? nil : selectedFont;
  NSString *fontFamily = font.name ?: (lockdownMode ? @"monospace" : nil);
  NSString *content = font.content;
  if (font && font.isCustom && content) {
    [commands addObject:term_appendUserCss(content)];
    fontFamily = [self _detectFontFamilyFromContent:content] ?: font.name;
  }

  if (fontFamily) {
    [commands addObject:term_setFontFamily(fontFamily, font.systemWide ? @"dom" : @"canvas")];
  }

  [commands addObject:term_setBoldEnabled(termUIState.enableBold)];
  [commands addObject:term_setBoldAsBright(termUIState.boldAsBright)];

  NSString *themeContent = [[MoshTheme withName: termUIState.themeName ?: [MoshroomDefaults selectedThemeName]] content];
  if (themeContent) {
    [commands addObject:themeContent];
  }

  [commands addObject:term_setFontSize(termUIState.fontSize == 0 ? [MoshroomDefaults selectedFontSize] : @(termUIState.fontSize))];
  [commands addObject:term_setCursorBlink([MoshroomDefaults isCursorBlink])];
  // LAST, because it reads back what the theme above just set.
  [commands addObject:term_blendPaletteBlack()];
  [commands addObject:[NSString stringWithFormat:@"term_setDirectCursor(%@);", _directCursor ? @"true" : @"false"]];

  return commands;
}

- (WKUserScript *)_termInitScriptWithTermUIState:(TermUIState *)termUIState;
{
  BOOL lockdownMode = [[NSUserDefaults.standardUserDefaults objectForKey:@"LDMGlobalEnabled"] boolValue];
  NSArray<NSString *> *commands = [self _jsCommandsForTermUIState:termUIState];

  NSMutableArray *script = [[NSMutableArray alloc] init];
  [script addObject:@"function applyUserSettings() {"];
  [script addObjectsFromArray:commands];
  [script addObject:@"};"];
  [script addObject:term_init(UIAccessibilityIsVoiceOverRunning(), lockdownMode)];

  return [[WKUserScript alloc] initWithSource:
          [script componentsJoinedByString:@"\n"]
                                injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                             forMainFrameOnly:YES];
}

- (void)setDirectCursor:(BOOL)directCursor {
  _directCursor = directCursor;
  if (_isReady) {
    [_webView evaluateJavaScript:[NSString stringWithFormat:@"term_setDirectCursor(%@);", directCursor ? @"true" : @"false"] completionHandler:nil];
  }
}

- (void)terminate
{
  _device = nil;
  // Disconnect message handler
  [_webView terminate];
  [_webView.configuration.userContentController removeScriptMessageHandlerForName:@"interOp"];
}


- (void)dealloc {
  [self terminate];
  [_webView removeInteraction:_gestureInteraction];
  _gestureInteraction = nil;
#if DEBUG
  [_debugProbeTimer invalidate];
  _debugProbeTimer = nil;
#endif
}

@end

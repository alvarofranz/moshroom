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

#import "TermDevice.h"
#import "Moshroom-Swift.h"

static int __sizeOfIncompleteSequenceAtTheEnd(const char *buffer, size_t len) {
  // Find the first UTF mark and compare with the iterator.
  int i = 1;
  size_t count = ((len >= 3) ? 3 : len);
  for (; i <= count; i++) {
    unsigned char c = buffer[len - i];
    
    if (i == 1 && (c & 0x80) == 0) {
      // Single simple character, all good
      return 0;
    }
    
    // 10XXX XXXX
    if (c >> 6 == 0x02) {
      continue;
    }
    
    // Check if the character corresponds to the sequence by ORing with it
    if ((i == 2 && ((c | 0xDF) == 0xDF)) || // 110X XXXX 1 1101 1111
        (i == 3 && ((c | 0xEF) == 0xEF)) || // 1110 XXXX 2 1110 1111
        (i == 4 && ((c | 0xF7) == 0xF7))) { // 1111 0XXX 3 1111 0111
      // Complete sequence
      return 0;
    } else {
      return i;
    }
  }
  return 0;
}

@interface ViewStream: NSObject
  @property TermView *view;
@end

@implementation ViewStream {
  dispatch_data_t _splitChar;
  dispatch_io_t _channel;
}

- (instancetype) initWithQueue:(dispatch_queue_t) queue fd:(dispatch_fd_t)fd
{
  if (self = [super init]) {
    // The channel never closes the descriptor it reads: its cleanup handler is where the owner does,
    // once the channel is closed (or failed to open). Without it every closed tab kept this fd.
    _channel = dispatch_io_create(DISPATCH_IO_STREAM, fd, queue,
                                   ^(int error) {
                                     if (error) {
                                       printf("Error creating channel");
                                     }
                                     close(fd);
                                   });
    dispatch_io_set_low_water(_channel, 1);
    dispatch_io_read(_channel, 0, SIZE_MAX, queue, [self _streamHandler]);
  }
  return self;
}

- (dispatch_io_handler_t)_streamHandler {
  return ^(bool done, dispatch_data_t data, int error) {
    if (!data) {
      return;
    }

    if (_splitChar) {
      data = dispatch_data_create_concat(_splitChar, data);
      _splitChar = nil;
    }
    
    const void * buffer;
    size_t len;
    data = dispatch_data_create_map(data, &buffer, &len);
    
    NSString *output = [[NSString alloc] initWithBytes:buffer length:len encoding:NSUTF8StringEncoding];
    
    // Best case. We got good utf8 seq.
    if (output) {
      [_view write:output];
      return;
    }
    
    // May be we have incomplete utf8 seq at the end;
    int incompleteSize = __sizeOfIncompleteSequenceAtTheEnd(buffer, len);
    
    if (incompleteSize == 0) {
      // No, we didn't find any incomplete seq at the end.
      // We have wrong seq in the middle. Pass base64 data. JS will heal it.
      [_view writeB64:[NSData dataWithBytes:buffer length:len]];
      return;
    }
    
    // Save splitted sequences
    _splitChar = dispatch_data_create_subrange(data, len - incompleteSize, incompleteSize);
    
    // We stripped incomplete seq.
    // Let's try to create string again with range
    
    output = [[NSString alloc] initWithBytes:buffer length:len - incompleteSize encoding:NSUTF8StringEncoding];
    if (output) {
      // Good seq. Write it as string.
      [_view write:output];
      return;
    }
    
    // Nope, fallback to base64
    [_view writeB64:[NSData dataWithBytes:buffer length:len - incompleteSize]];
  };
}

- (void) close {
  dispatch_io_close(_channel, DISPATCH_IO_STOP);
}

@end


// The TermStream is the PTYDevice
// They might actually be different. The Device listens, the stream is lower level.
// The PTY never listens. The Device or Wigdget is a way to indicate that
@implementation TermDevice {
  // Initialized from stream, and make the stream duplicate itself.
  // The stream then has access to the "device" or "widget"
  // The Widget then has functions to read from the stream and pass it.
  int _pinput[2];
  int _poutput[2];
  int _perror[2];
  
  dispatch_queue_t _queue;
  
  ViewStream *_outStream;
  ViewStream *_errStream;
  
  void (^_receiveLine)(NSString *);
  BOOL _closed;
  _Atomic(BOOL) _moshroomLocalShellPrompt;

  // A paste still on its way out through the page (see -sendBracketedPaste:submit:), and the input
  // that arrived behind it, in order: an NSString to write, or @[text, @(submit)] for another paste.
  // Guarded by @synchronized(self): -write: can come from any thread.
  BOOL _pasteInFlight;
  NSUInteger _pasteGeneration;
  NSMutableArray *_heldInput;

  // Until when a replayed bell or clipboard copy is let through silently (see moshroomQuietReplay).
  _Atomic(CFAbsoluteTime) _quietReplayUntil;
}

// Make win accesible on Swift
@synthesize win = win;

- (id)init
{
  self = [super init];
  
  if (self) {
    _isReady = FALSE;
    _heldInput = [[NSMutableArray alloc] init];

    // Out of descriptors (EMFILE): a device with no streams, which writes and prints nowhere,
    // instead of FILEs built on descriptors that do not exist.
    int pin[2] = {-1, -1}, pout[2] = {-1, -1}, perr[2] = {-1, -1};
    if (pipe(pin) != 0 || pipe(pout) != 0 || pipe(perr) != 0) {
      [MoshLogBridge log:@"terminal" message:[NSString stringWithFormat:@"could not create the terminal pipes (errno %d)", errno]];
      for (int i = 0; i < 2; i++) {
        if (pin[i] >= 0) close(pin[i]);
        if (pout[i] >= 0) close(pout[i]);
        if (perr[i] >= 0) close(perr[i]);
      }
      _pinput[0] = _pinput[1] = _poutput[0] = _poutput[1] = _perror[0] = _perror[1] = -1;
      _stream = [[TermStream alloc] init];
      return self;
    }
    memcpy(_pinput, pin, sizeof(pin));
    memcpy(_poutput, pout, sizeof(pout));
    memcpy(_perror, perr, sizeof(perr));

    // TODO: Change the interface
    // Initialize on the stream
    _stream = [[TermStream alloc] init];
    _stream.in = fdopen(_pinput[0], "rb");
    _stream.out = fdopen(_poutput[1], "wb");
    _stream.err = fdopen(_perror[1], "wb");
    if (!_stream.in || !_stream.out || !_stream.err) {
      if (!_stream.in) close(_pinput[0]);
      if (!_stream.out) close(_poutput[1]);
      if (!_stream.err) close(_perror[1]);
      close(_pinput[1]);
      close(_poutput[0]);
      close(_perror[0]);
      [_stream close];
      _pinput[0] = _pinput[1] = _poutput[0] = _poutput[1] = _perror[0] = _perror[1] = -1;
      return self;
    }
    setvbuf(_stream.out, NULL, _IONBF, 0);
    setvbuf(_stream.err, NULL, _IONBF, 0);
    setvbuf(_stream.in, NULL, _IONBF, 0);
    
    // Create channel with a callback
    
    _queue = dispatch_queue_create("moshroom.TermDevice", NULL);
    
    _outStream = [[ViewStream alloc] initWithQueue:_queue fd:_poutput[0]];
    _errStream = [[ViewStream alloc] initWithQueue:_queue fd:_perror[0]];
  }
  
  return self;
}

- (struct winsize *)window
{
  return &win;
}

- (void)write:(NSString *)input
{
  // Moshroom: this is the ONE door every piece of user input walks through (composer sends, quick
  // keys, the hardware-keyboard probe, ^C/^D, Moshnector's connect line, per-host on-connect). Any
  // of them means "I am driving this terminal now", so the viewport must be at the live end — parked
  // up in the scrollback, the answer to what you just sent lands off-screen and the terminal reads
  // as frozen on stale text.
  [self.view moshroomScrollToBottom];
  _moshroomLastUserInputAt = CFAbsoluteTimeGetCurrent();

  // Behind a paste that has not gone out yet: wait for it, or these bytes would reach the program
  // before the text (and the Enter) that was sent first.
  @synchronized (self) {
    if (_pasteInFlight || _heldInput.count > 0) {
      if (input) {
        [_heldInput addObject:input];
      }
      return;
    }
  }
  [self _writeInput:input];
}

// The input itself, cooked or raw, with no viewport or ordering concerns (see -write:).
- (void)_writeInput:(NSString *)input
{
  NSString *ctrlC = @"\x03";
  NSString *ctrlD = @"\x04";

  if (_rawMode) {
    [self writeInDirectly: input];
    return;
  }
  
  // Cook
  if ([input isEqualToString:ctrlC] || [input isEqualToString:ctrlD]) {
    [self _EOT];
    if ([input isEqualToString: ctrlC] && _stream.err) {
      fprintf(_stream.err, "^C\n");
    }
    if ([input isEqualToString: ctrlD] && _stream.err) {
      fprintf(_stream.err, "^D\n");
    }
    // NOTE This should send specific signals instead of handling the control openly, but won't change for now.
    [self.readlineListener handleControl: input];
    return;
  }
  
  // Ignore some C0 Control codes - https://wezfurlong.org/wezterm/escape-sequences.html#c0-control-codes
  NSArray *ignoredSequences = [NSArray arrayWithObjects:@"\x1c", @"\x1d", @"\x1e", @"\x1f", nil];
  if ([ignoredSequences containsObject:input]) {
    return;
  }
  
  // On the Moshroom prompt, atm this is a special mode as it doesn't have a "readline" per-se.
  [self.view processKB:input];
}

- (void)writeInDirectly:(NSString *)input
{
  NSUInteger len = [input lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
  write(_pinput[1], input.UTF8String, len);
}

- (void)sendBracketedPaste:(NSString *)input
{
  [self sendBracketedPaste:input submit:NO];
}

// Main thread. The paste leaves through the page and its Enter a beat after that, so a key typed
// right after the send could reach the program first. Until both have gone out, every later -write:
// and paste waits here, then they follow in the order they came.
- (void)sendBracketedPaste:(NSString *)input submit:(BOOL)submit
{
  // A paste is user input too — same reason as -write:.
  [self.view moshroomScrollToBottom];
  _moshroomLastUserInputAt = CFAbsoluteTimeGetCurrent();
  @synchronized (self) {
    if (_pasteInFlight || _heldInput.count > 0) {
      [_heldInput addObject:@[input ?: @"", @(submit)]];
      return;
    }
  }
  [self _startPaste:input submit:submit];
}

- (void)_startPaste:(NSString *)input submit:(BOOL)submit
{
  NSUInteger generation;
  @synchronized (self) {
    _pasteInFlight = YES;
    generation = ++_pasteGeneration;
  }
  __weak typeof(self) weakSelf = self;
  // Never for good: a page that does not come back must not swallow every key typed after.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weakSelf _pasteDidGoOut:generation];
  });
  id delegate = self.delegate;
  if ([delegate respondsToSelector:@selector(deviceSendsPaste:submit:completion:)] &&
      [delegate deviceSendsPaste:input ?: @"" submit:submit completion:^{
        [weakSelf _pasteDidGoOut:generation];
      }]) {
    return;
  }
  [self.view pasteString:input submit:submit completion:^{
    [weakSelf _pasteDidGoOut:generation];
  }];
}

- (void)_pasteDidGoOut:(NSUInteger)generation
{
  @synchronized (self) {
    if (!_pasteInFlight || generation != _pasteGeneration) {
      return;
    }
    _pasteInFlight = NO;
  }
  // What waited, in order, until the next paste among it starts (and holds the rest again).
  while (YES) {
    id next = nil;
    @synchronized (self) {
      if (_pasteInFlight || _heldInput.count == 0) {
        return;
      }
      next = _heldInput.firstObject;
      [_heldInput removeObjectAtIndex:0];
    }
    if ([next isKindOfClass:[NSArray class]]) {
      [self _startPaste:next[0] submit:[next[1] boolValue]];
    } else {
      [self _writeInput:next];
    }
  }
}

- (void)moshroomQuietReplay
{
  _quietReplayUntil = CFAbsoluteTimeGetCurrent() + 2.0;
}

- (BOOL)_isQuietReplay
{
  return CFAbsoluteTimeGetCurrent() < _quietReplayUntil;
}

- (void)close
{
  _delegate = NULL;
  _readlineListener = NULL;
  @synchronized (self) {
    if (_closed) return;
    _closed = YES;
    [self closeReadline];
    [_heldInput removeAllObjects];
  }
  
  // Closing the Device streams. These are the main device, usually duped in Sessions.
  [_stream close];
  [_outStream close];
  [_errStream close];
  // The write end of stdin is ours alone (-writeInDirectly:); the read ends of output close with
  // their channels (see ViewStream).
  int stdinWrite = _pinput[1];
  _pinput[1] = -1;
  // The read end went with [_stream close]; forget its number so a late _EOT cannot close it twice
  // (by then it may belong to another tab).
  _pinput[0] = -1;
  if (stdinWrite >= 0) {
    close(stdinWrite);
  }
}

- (void)attachView:(TermView *)termView
{
  if (termView) {
    _view = termView;
    _view.device = self;
    _outStream.view = termView;
    _errStream.view = termView;
  } else {
    _outStream.view = nil;
    _errStream.view = nil;
    _view.device = nil;
    _view = nil;
  }
}

- (void)setRawMode:(BOOL)rawMode
{
  if (_stream.out) {
    if (rawMode) {
      [self setAutoCR: FALSE];
    } else {
      [self setAutoCR: TRUE];
    }
  }
  _rawMode = rawMode;
}

- (void)setAutoCR:(BOOL)autoCR {
  if (!_stream.out) {
    _autoCR = autoCR;
    return;
  }
  if (autoCR) {
    fprintf(_stream.out, "\x1b]1337;MoshroomAutoCR=1\x07");
  } else {
    fprintf(_stream.out, "\x1b]1337;MoshroomAutoCR=0\x07");
  }
  
  _autoCR = autoCR;
}

- (void)prompt:(NSString *)prompt secure:(BOOL)secure shell:(BOOL)shell {
  @synchronized (self) {
    [self closeReadline];
    if (!_closed) [self _showPrompt:prompt secure:secure shell:shell];
  }
}

- (void)_showPrompt:(NSString *)prompt secure:(BOOL)secure shell:(BOOL)shell {
  _moshroomLocalShellPrompt = shell && !secure;

  // Through the setter, so the page's carriage-return translation comes back with cooked mode. A
  // child that left without restoring raw mode (a parked mosh client leaves its thread before its
  // own cleanup runs) used to leave the page translating nothing, and local messages stair-stepped.
  self.rawMode = NO;
  
  
  NSDictionary *dict = @{
    @"prompt": prompt ?: @"",
    @"secure": @(secure),
    @"shell": @(shell)
  };
  
  NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:kNilOptions error:nil];
  NSString *cmd = [NSString stringWithFormat: @"\x1b]1337;MoshroomPrompt=%@\x07", [data base64EncodedStringWithOptions:kNilOptions]];
  
  if (_stream.out) {
    fprintf(_stream.out, "%s", cmd.UTF8String);
  }
}

- (BOOL)readingLine {
  @synchronized (self) {
    return _receiveLine != nil;
  }
}

- (NSString *)readline:(NSString *)prompt secure:(BOOL)secure {
  // Register before publishing the prompt. A fast submit or a closing tab
  // must wake this exact caller, even if the next prompt has already started.
  dispatch_semaphore_t ready = dispatch_semaphore_create(0);
  __block NSString *answer = nil;
  @synchronized (self) {
    if (_closed || !_stream.out) return nil;
    [self closeReadline];
    _receiveLine = ^(NSString *line) {
      answer = line;
      dispatch_semaphore_signal(ready);
    };
    [self _showPrompt:prompt secure:secure shell:NO];
  }
  dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
  return answer;
}

- (void)closeReadline {
  @synchronized (self) {
    if (_receiveLine) {
      _receiveLine(nil);
      _receiveLine = nil;
    }
  }
}

- (void)_EOT {
  // On EOT, a PTY on the kernel would release linereads, etc... without closing the stream.
  // We do not have that kind of access, so we "simulate" it by recycling stdin. Then we give an opportunity
  // through the Terminal Delegate so sessions can "restore" stdin and continue reading from it if necessary.
  // TODO We should return the last input we have from the device, but not easy to do atm.
  [self closeReadline];
  if (_pinput[0] < 0) {
    // Already closed with the device.
    return;
  }
  close(_pinput[1]);
  if (_stream.in) fclose(_stream.in);
  _stream.in = NULL;
  if (pipe(_pinput) != 0) {
    _pinput[0] = _pinput[1] = -1;
    return;
  }
  _stream.in = fdopen(_pinput[0], "rb");
  if (!_stream.in) {
    close(_pinput[0]);
    close(_pinput[1]);
    _pinput[0] = _pinput[1] = -1;
    return;
  }
  setvbuf(_stream.in, NULL, _IONBF, 0);
}

- (void)setSecureTextEntry:(BOOL)secureTextEntry
{
  _secureTextEntry = secureTextEntry;
  dispatch_async(dispatch_get_main_queue(), ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:@"MoshroomSecureEntryChanged" object:self];
    if (secureTextEntry == _input.secureTextEntry) {
      return;
    }
    _input.secureTextEntry = secureTextEntry;
    [_input reset];
    [_input reloadInputViews];
  });
}

- (void)dealloc
{
  [self close];
  _input = nil;
  _view = nil;
}

- (NSInteger)rows {
  return win.ws_row;
}

- (void)setRows:(NSInteger)rows {
  win.ws_row = rows;
}

- (NSInteger)cols {
  return win.ws_col;
}

- (void)setCols:(NSInteger)cols {
  win.ws_col = cols;
}

- (void)attachInput:(UIView<TermInput> *)termInput
{
  _input = termInput;
  if (!_input) {
    [_view blur];
  }
  
  if (_input.device != self) {
    [_input.device attachInput:nil];
    [_input reset];
  }
  
  _input.device = self;
  [_input setHasSelection:_view.hasSelection];
  
  if (_secureTextEntry != _input.secureTextEntry) {
    _input.secureTextEntry = _secureTextEntry;
    [_input reset];
    [_input reloadInputViews];
  }
}

- (void)focus {
  [_view focus];
  [_delegate deviceFocused];
}

- (void)blur {
  [_view blur];
}


#pragma mark - TermViewDeviceProtocol

- (void)viewNotify:(NSDictionary *)data {
  [_delegate viewNotify:data];
}

- (void)viewDidReceiveBellRing {
  if ([self _isQuietReplay]) {
    return;
  }
  [_delegate viewDidReceiveBellRing];
}

- (void)viewAPICall:(NSString *)api andJSONRequest:(NSString *)request {
  [_delegate apiCall:api andRequest:request];
}

- (void)viewIsReady
{
  _isReady = TRUE;
  [_delegate deviceIsReady];
}

- (void)viewFontSizeChanged:(NSInteger)size
{
  [_delegate viewFontSizeChanged:size];
}

- (void)viewWinSizeChanged:(struct winsize)newWinSize
{
  if (win.ws_col == newWinSize.ws_col && win.ws_row == newWinSize.ws_row) {
    return;
  }

  win.ws_col = newWinSize.ws_col;
  win.ws_row = newWinSize.ws_row;

  [_delegate deviceSizeChanged];
}

- (void)onSubmit:(NSString *)line {
  @synchronized (self) {
    if (_closed) return;
    if (_receiveLine) {
      _receiveLine(line);
      _receiveLine = nil;
      return;
    }
  }
  [_readlineListener lineSubmitted:line];
}

- (void)viewSendString:(NSString *)data
{
  [self write:data];
}

// The terminal answering by itself (device attributes, cursor position, colour queries, focus
// reports): not the user's input, so it never moves the viewport, and never waits behind a paste.
- (void)viewSendReply:(NSString *)data
{
  [self _writeInput:data];
}

// The bytes of a paste, and the Enter that submits it: they ARE the paste in flight, so they go now.
- (void)viewSendPastedString:(NSString *)data
{
  [self.view moshroomScrollToBottom];
  _moshroomLastUserInputAt = CFAbsoluteTimeGetCurrent();
  [self _writeInput:data];
}

- (void)viewSubmitLine:(NSString *)line {
  // Only the local shell, never readline authentication. Post before onSubmit can start a child.
  if (_moshroomLocalShellPrompt && !self.readingLine && !self.rawMode && !self.secureTextEntry) {
    [[NSNotificationCenter defaultCenter] postNotificationName:@"MoshroomLocalLineSubmitted"
                                                       object:self userInfo:@{@"line": line ?: @""}];
  }
  [self onSubmit:line];
}

// A program writing the clipboard (OSC 52). It may only do that from the terminal the user is looking
// at (a hidden tab or a backgrounded app never gets to overwrite what the user copied), with a sane
// size, and the copy stays on this device (no Universal Clipboard). Anything else is dropped silently.
- (void)viewCopyString:(NSString *)text
{
  // A restored client's first frame replays the remote's LAST copy: it must not overwrite whatever
  // the user copied since.
  if ([self _isQuietReplay]) {
    return;
  }
  if (text.length == 0 || [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 256 * 1024) {
    return;
  }
  UIView *view = _view;
  UISceneActivationState state = view.window.windowScene.activationState;
  if (view.window == nil || view.isHidden
      || (state != UISceneActivationStateForegroundActive && state != UISceneActivationStateForegroundInactive)) {
    return;
  }
  [[UIPasteboard generalPasteboard] setItems:@[@{@"public.utf8-plain-text": text}]
                                     options:@{UIPasteboardOptionLocalOnly: @YES}];
}

- (void)viewSelectionChanged {
  [_input setHasSelection:_view.hasSelection];
}

- (void)viewShowAlert:(NSString *)title andMessage:(NSString *)message {
  UIAlertController *alertController = [UIAlertController alertControllerWithTitle:title
                                                                           message:message
                                                                    preferredStyle:UIAlertControllerStyleAlert];
  __weak UIAlertController *weakAlertController = alertController;
  [alertController addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"OK", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
    [weakAlertController dismissViewControllerAnimated:YES completion:nil];
  }]];
  
  [_delegate.viewController presentViewController:alertController animated:YES completion:nil];
}


@end

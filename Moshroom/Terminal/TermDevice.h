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

#import <Foundation/Foundation.h>
#import "TermStream.h"
#import "TermView.h"
#include <sys/ioctl.h>

@class TermDevice;

@protocol TermInput <NSObject>

@property (weak) TermDevice *device;
@property BOOL secureTextEntry;

- (void)setHasSelection:(BOOL)value;
- (void)reset;

@end

@protocol TermDeviceReadlineListener
- (void)lineSubmitted:(NSString *)line;
- (void)handleControl:(NSString *)control;
@end

@protocol TermDeviceDelegate

- (void)deviceIsReady;
- (void)deviceSizeChanged;
- (void)viewFontSizeChanged:(NSInteger)size;
- (void)deviceFocused;
- (void)apiCall:(NSString *)api andRequest:(NSString *)request;
- (void)viewNotify:(NSDictionary *)data;
- (void)viewDidReceiveBellRing;
- (UIViewController *)viewController;

@optional
// A paste (a composer send) that the session can deliver itself, without the page: tmux tabs do, so the
// program gets a real paste whatever mode this terminal believes it is in. YES = taken; `completion`
// runs on the main queue once the text (and its Enter, when `submit`) has gone out.
- (BOOL)deviceSendsPaste:(NSString *)text submit:(BOOL)submit completion:(void (^)(void))completion;

@end

@interface TermDevice : NSObject {
  @public struct winsize win;
}

@property (nonatomic) struct winsize win;
@property (readonly) TermStream *stream;
@property (readonly) TermView *view;
@property (readonly) UIView<TermInput> *input;
@property id<TermDeviceDelegate> delegate;
@property id<TermDeviceReadlineListener> readlineListener;
@property (nonatomic) BOOL rawMode;
@property (readonly) BOOL readingLine;
@property (nonatomic) BOOL autoCR;
@property (nonatomic) BOOL secureTextEntry;
@property (nonatomic) BOOL shouldBlockFirstResponder;
@property (nonatomic) BOOL isReady;
@property (nonatomic) NSInteger rows;
@property (nonatomic) NSInteger cols;
// When the user last sent input through this device (typing, a key, a paste, a composer send), as
// CFAbsoluteTime; 0 = never. The terminal's own automatic replies (cursor position, device attributes,
// focus reports) do not count. tmux reads it to tell a person typing from the terminal answering.
@property (atomic, readonly) CFAbsoluteTime moshroomLastUserInputAt;

// Offer the pointer as it is a struct on itself. This is helpful because on Swift,
// we cannot used a synthesized expression to get the UnsafeMutablePointer.
- (struct winsize *)window;
- (void)attachInput:(UIView<TermInput> *)termInput;
- (void)attachView:(TermView *)termView;

- (void)onSubmit:(NSString *)line;
- (void)prompt:(NSString *)prompt secure:(BOOL)secure shell:(BOOL)shell;
- (NSString *)readline:(NSString *)prompt secure:(BOOL)secure;
- (void)closeReadline;

- (void)focus;
- (void)blur;

- (void)write:(NSString *)input;
- (void)writeInDirectly:(NSString *)input;
// Send text as a bracketed paste (via the terminal's paste path — framed with ESC[200~/201~ when
// the remote program enabled bracketed-paste mode) rather than as raw keystrokes. Wraps the view's
// `pasteString:submit:completion:`. Named to avoid Swift's `paste`-family import collision with UIResponder.
- (void)sendBracketedPaste:(NSString *)input;
// The same, followed by an Enter once the paste has gone out (the composer's send). Text and Enter
// travel together, so they reach the program in order even while the terminal page is being rebuilt,
// and any -write: or paste that comes after waits until both have gone out.
- (void)sendBracketedPaste:(NSString *)input submit:(BOOL)submit;
// A client restored from a checkpoint is about to draw its first frame against a blank screen, which
// replays the remote's last bell and last clipboard copy. For a couple of seconds, both pass silently.
// Callable from any thread.
- (void)moshroomQuietReplay;
- (void)close;


@end

@interface TermDevice () <TermViewDeviceProtocol>
@end

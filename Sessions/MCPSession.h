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

#import "TermDevice.h"
#import "Session.h"


@class MCPParams;
@class MoshroomSSH;

@interface MCPSession : Session <TermDeviceReadlineListener>

@property (strong) MCPParams *sessionParams;
// The app put this session to sleep (suspend) and has not woken it yet (moshroomResume). Its ONLY use
// is deciding, when a mosh client parks, whether to keep it parked or wake it straight away: it never
// decides whether something ended (only the client's own checkpoint says it parked).
// atomic: set on the main thread, read on the command queue.
@property (atomic) BOOL moshroomSuspended;

- (void)registerSSHClient:(id __weak)sshClient;
- (void)unregisterSSHClient:(id __weak)sshClient;

- (void)enqueueCommand:(NSString *)cmd;
- (void)enqueueCommand:(NSString *)cmd skipHistoryRecord: (BOOL) skipHistoryRecord;
- (bool)isRunningCmd;

// Moshroom: the terminal's web view was reloaded after WebKit jettisoned its content process —
// the rendered transcript (and with it the prompt line) is gone. If the shell is sitting idle at
// its prompt, print it again so the recovered tab reads as a live shell, not an empty void.
- (void)moshroomReprintPromptIfIdle;

// Wake the session after a suspend: a parked mosh session continues from its checkpoint.
- (void)moshroomResume;
// The app parks every tab at once: ask each to park (no waiting), then wait for all against one
// deadline. -suspend is both in one, for a single tab.
- (void)moshroomRequestPark;
- (void)moshroomAwaitParkUntil:(NSDate *)deadline;
// A mosh checkpoint landed or was consumed; tells the delegate on the main queue.
- (void)moshroomCheckpointDidChange;
// The terminal view was rebuilt: a mosh session repaints it itself (answers YES when it has it covered).
- (BOOL)moshroomRepaintMoshSession;
// A running mosh client would redraw a rebuilt view on its own (moshroomRepaintMoshSession).
- (BOOL)moshroomMoshCanRepaint;
// Reconnect in place: let the tab's mosh session go and run `command` (e.g. `mosh <host>`).
- (void)moshroomReconnectWith:(NSString *)command;
// The visible tmux tab checks its connection and takes the shared window's size back from another device.
- (void)moshroomFocusTmux;
@property (nonatomic, readonly) BOOL moshroomTmuxReadyForInput;
// A composer send into a tmux tab goes through tmux's own paste (see MoshroomTmux moshroomPaste).
// NO when the current child is not a running tmux session: the caller sends it through the page.
- (BOOL)moshroomTmuxPaste:(NSString *)text submit:(BOOL)submit completion:(void (^)(void))completion;

- (void)updateAllowedPaths;
- (void)setActiveSession;

@end

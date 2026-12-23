//! Gives the terminal back in a usable state, however the program ends.
//!
//! `restore` uses system calls only, so signal handlers may call it.
const std = @import("std");
const posix = std.posix;

/// End a synchronized frame, pop the kitty keyboard mode, end bracketed paste
/// and in-band resize reports, reset colours, show the cursor, leave the
/// alternate screen.
const reset = "\x1b[?2026l\x1b[<u\x1b[?2004l\x1b[?2048l\x1b[?2027l\x1b[?2031l\x1b[m\x1b[?25h\x1b[?1049l";

var tty: posix.fd_t = -1;
var saved: posix.termios = undefined;
var active: std.atomic.Value(bool) = .init(false);

const fatal = [_]posix.SIG{ .TERM, .HUP, .INT, .QUIT, .ABRT };

/// Call it after the terminal was put in raw mode. `original` are the settings
/// from before that.
pub fn guard(fd: posix.fd_t, original: posix.termios) void {
    tty = fd;
    saved = original;
    active.store(true, .release);
    const act: posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = posix.sigemptyset(),
        // The handler runs once. The second time the signal ends the program.
        .flags = posix.SA.RESETHAND | posix.SA.NODEFER,
    };
    for (fatal) |s| posix.sigaction(s, &act, null);
}

pub fn restore() void {
    if (!active.swap(false, .acq_rel)) return;
    _ = posix.system.write(tty, reset, reset.len);
    // Not `posix.tcsetattr`: with libc on Linux its struct has another size.
    if (@import("builtin").os.tag == .linux) {
        _ = std.os.linux.tcsetattr(tty, .FLUSH, &saved);
    } else posix.tcsetattr(tty, .FLUSH, saved) catch {};
}

fn onSignal(sig: posix.SIG) callconv(.c) void {
    restore();
    posix.raise(sig) catch {};
}

fn restoreThenPanic(message: []const u8, address: ?usize) noreturn {
    restore();
    std.debug.defaultPanic(message, address);
}

pub const Panic = std.debug.FullPanic(restoreThenPanic);

/// For `pub const debug` in the root file, which std looks up.
pub const debug = struct {
    pub fn handleSegfault(address: ?usize, name: []const u8, context: ?std.debug.CpuContextPtr) noreturn {
        restore();
        std.debug.defaultHandleSegfault(address, name, context);
    }
};

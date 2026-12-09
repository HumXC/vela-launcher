const std = @import("std");
const dvui = @import("dvui");

pub const max_bytes = 512;
pub const Status = enum { empty, ready, invalid_input, too_long };
pub const Result = struct {
    edited: bool = false,
    submit: bool = false,
    cancel: bool = false,
    status: Status = .empty,
};

/// Keep at a stable address after first use. Never preload a stored credential.
/// The caller must reset after Save completion/rejection, navigation, or Cancel.
/// Only this buffer, its tails, and consumed mutable text events are wiped here;
/// SDL/AccessKit/IME input storage and backend logging are outside this module.
pub const Editor = struct {
    bytes: [max_bytes + 1]u8 = @splat(0),
    len: usize = 0,
    address: ?usize = null,
    status: Status = .empty,

    pub fn reset(self: *Editor) void {
        self.pin();
        std.crypto.secureZero(u8, &self.bytes);
        self.len = 0;
        self.status = .empty;
    }

    pub fn deinit(self: *Editor) void {
        self.reset();
    }

    pub fn readyForSave(self: *const Editor) bool {
        self.checkAddress();
        return self.status == .ready and self.len > 0 and self.len <= max_bytes and printable(self.bytes[0..self.len]);
    }

    /// Borrow only until the next edit/reset. Copy into an owned job before reset.
    pub fn borrowForSave(self: *const Editor) error{InvalidKey}![]const u8 {
        if (!self.readyForSave()) return error.InvalidKey;
        return self.bytes[0..self.len];
    }

    pub fn draw(self: *Editor, src: std.builtin.SourceLocation, opts: dvui.Options) Result {
        _ = src;
        var entry: dvui.TextEntryWidget = undefined;
        self.initEntry(&entry, opts);
        defer self.finishEntry(&entry);
        var result: Result = .{};
        for (dvui.events()) |*event| {
            // matchEvent has passive touch side effects even for handled events.
            const matched = entry.matchEvent(event);
            lockExports(&entry);
            if (!matched) continue;
            if (result.cancel) {
                discard(&entry, event);
            } else {
                self.dispatch(&entry, event, &result);
            }
            self.sync(&entry);
        }
        if (result.cancel) {
            self.reset();
            entry.setLen(0);
            entry.textLayout.selection.* = .{};
        }
        self.sync(&entry);
        @import("surface.zig").textEntryDraw(&entry, true);
        lockExports(&entry);
        // Replace TextLayout's teardown cursor loop without its passive matching.
        for (dvui.events()) |*event| {
            if (event.evt == .mouse and event.evt.mouse.action == .position and
                dvui.eventMatchSimple(event, entry.textLayout.data()))
                dvui.cursorSet(.ibeam);
        }
        result.edited = entry.text_changed or result.cancel;
        result.submit = entry.enter_pressed and !result.cancel and self.readyForSave();
        result.status = self.status;
        return result;
    }

    fn initEntry(self: *Editor, entry: *dvui.TextEntryWidget, opts: dvui.Options) void {
        self.pin();
        self.wipeTail();
        var safe = opts;
        // A module-owned source location plus the stable instance address cannot
        // inherit an ordinary text entry's persisted touch toolbar state.
        safe.id_extra = @intFromPtr(self);
        safe.role = .password_input;
        safe.name = "CurseForgeKeyEditor";
        safe.tag = null;
        safe.label = .{ .text = "CurseForge API key" };
        safe.background = false;
        safe.color_border = .{ .color = dvui.Color.transparent };
        entry.init(@src(), .{
            .text = .{ .buffer = self.bytes[0..max_bytes] },
            .password_char = "*",
            .multiline = false,
            .placeholder = null,
            .cache_layout = false,
            .tree_sitter = null,
        }, safe);
        lockExports(entry);
        if (dvui.accesskit_enabled) {
            if (entry.data().accesskit_node()) |node| {
                dvui.AccessKit.nodeClearValue(node);
                inline for (unsupported_actions) |name|
                    dvui.AccessKit.nodeRemoveAction(node, @field(dvui.AccessKit.Action, name));
            }
        }
    }

    fn finishEntry(self: *Editor, entry: *dvui.TextEntryWidget) void {
        self.sync(entry);
        // Disable teardown's matchEvent loop BEFORE it can re-enable context.
        // TextLayout then persists false, blocking next init's copy/cut toolbar.
        lockExports(entry);
        @import("surface.zig").textEntryDeinit(entry);
    }

    fn dispatch(self: *Editor, entry: *dvui.TextEntryWidget, event: *dvui.Event, result: *Result) void {
        defer lockExports(entry);
        switch (event.evt) {
            .key => |key| {
                if (key.matchBind("copy") or key.matchBind("cut")) {
                    event.handle(@src(), entry.data());
                    return;
                }
                if (key.matchBind("paste")) {
                    event.handle(@src(), entry.data());
                    if (key.action == .down) self.insert(entry, dvui.clipboardText(), false);
                    return;
                }
                if (key.code == .escape and key.action == .down) {
                    event.handle(@src(), entry.data());
                    result.cancel = true;
                    return;
                }
            },
            .text => |text| switch (text.action) {
                .value => |value| {
                    defer std.crypto.secureZero(u8, value.txt);
                    event.handle(@src(), entry.data());
                    self.insert(entry, value.txt, value.selected);
                    return;
                },
                .selection => {},
            },
            .mouse => |mouse| {
                if (mouse.action == .press and mouse.button == .middle) {
                    event.handle(@src(), entry.data());
                    dvui.focusWidget(entry.data().id, null, event.num);
                    self.insert(entry, dvui.primarySelectionText(), false);
                    return;
                }
            },
            else => {},
        }
        const prior_len = entry.len;
        entry.processEvent(event);
        if (entry.len != prior_len) self.status = if (entry.len == 0) .empty else .ready;
    }

    fn insert(self: *Editor, entry: *dvui.TextEntryWidget, input: []const u8, selected: bool) void {
        if (!printable(input)) {
            self.status = .invalid_input;
            return;
        }
        const selection = entry.textLayout.selectionGet(entry.len);
        if (selection.end < selection.start) {
            self.status = .invalid_input;
            return;
        }
        const remaining = entry.len - (selection.end - selection.start);
        if (input.len > max_bytes - remaining) {
            self.status = .too_long;
            return;
        }
        // Validation precedes DVUI's selection deletion, CR/LF stripping and
        // capacity truncation, so rejected replacements leave the key intact.
        if (input.len == 0 and selection.start == selection.end) return;
        entry.textTyped(input, selected);
        self.status = if (entry.len == 0) .empty else .ready;
        self.sync(entry);
    }

    fn sync(self: *Editor, entry: *const dvui.TextEntryWidget) void {
        self.len = entry.len;
        self.wipeTail();
        if (self.status == .ready and self.len == 0) self.status = .empty;
    }

    fn wipeTail(self: *Editor) void {
        std.crypto.secureZero(u8, self.bytes[self.len..]);
    }

    fn pin(self: *Editor) void {
        self.checkAddress();
        self.address = @intFromPtr(self);
    }

    fn checkAddress(self: *const Editor) void {
        if (self.address) |address| {
            if (address != @intFromPtr(self)) @panic("credential editor moved after first use");
        }
    }
};

const unsupported_actions = [_][]const u8{
    "replace_selected_text",
    "scroll_into_view",
    "show_context_menu",
    "custom_action",
};

fn lockExports(entry: *dvui.TextEntryWidget) void {
    entry.textLayout.state.te_show_context_menu = false;
    entry.textLayout.process_events_in_deinit = false;
}

fn discard(entry: *dvui.TextEntryWidget, event: *dvui.Event) void {
    if (event.evt == .text and event.evt.text.action == .value)
        std.crypto.secureZero(u8, event.evt.text.action.value.txt);
    event.handle(@src(), entry.data());
}

fn printable(input: []const u8) bool {
    for (input) |byte| if (byte < 33 or byte > 126) return false;
    return true;
}

fn testAdvance(fixture: *dvui.testing) !void {
    _ = try fixture.window.end(.{});
    try fixture.window.begin(fixture.window.frame_time_ns + 100 * std.time.ns_per_ms);
}

fn testKey(entry: *dvui.TextEntryWidget, code: dvui.enums.Key, mod: dvui.enums.Mod) dvui.Event {
    return .{ .target_widgetId = entry.data().id, .evt = .{ .key = .{
        .code = code,
        .mod = mod,
        .action = .down,
    } } };
}

fn testDispatch(editor: *Editor, entry: *dvui.TextEntryWidget, event: *dvui.Event) !void {
    const matched = entry.matchEvent(event);
    lockExports(entry);
    try std.testing.expect(matched);
    var result: Result = .{};
    editor.dispatch(entry, event, &result);
    editor.sync(entry);
}

fn testZeros(bytes: []const u8) !void {
    for (bytes) |byte| try std.testing.expectEqual(@as(u8, 0), byte);
}

test "CF key editor validates full ASCII range and save boundary" {
    var editor: Editor = .{};
    defer editor.deinit();
    try std.testing.expectError(error.InvalidKey, editor.borrowForSave());
    for (0..256) |value| {
        const byte = [_]u8{@intCast(value)};
        try std.testing.expectEqual(value >= 33 and value <= 126, printable(&byte));
    }
}

test "CF key editor save boundary uses bounded testing renderer" {
    if (dvui.Backend.kind != .testing) return error.SkipZigTest;
    var editor: Editor = .{};
    defer editor.deinit();
    var fixture = try dvui.testing.init(.{});
    defer fixture.deinit();
    var entry: dvui.TextEntryWidget = undefined;
    editor.initEntry(&entry, .{});
    defer editor.finishEntry(&entry);
    const full: [max_bytes]u8 = @splat('K');
    editor.insert(&entry, full[0 .. max_bytes - 1], false);
    try std.testing.expectEqual(max_bytes - 1, entry.len);
    try std.testing.expect(editor.readyForSave());
    try std.testing.expectEqualStrings(full[0 .. max_bytes - 1], try editor.borrowForSave());
    editor.insert(&entry, "K", false);
    try std.testing.expectEqual(max_bytes, entry.len);
    try std.testing.expect(editor.readyForSave());
    try std.testing.expectEqualStrings(&full, try editor.borrowForSave());
    try testZeros(editor.bytes[max_bytes..]);
    editor.insert(&entry, "X", false);
    try std.testing.expectEqual(Status.too_long, editor.status);
    try std.testing.expect(!editor.readyForSave());
    try std.testing.expectError(error.InvalidKey, editor.borrowForSave());
    try std.testing.expectEqualStrings(&full, editor.bytes[0..editor.len]);
    entry.textLayout.selection.* = .{ .start = 0, .cursor = max_bytes, .end = max_bytes };
    const oversized: [max_bytes + 1]u8 = @splat('Z');
    editor.insert(&entry, &oversized, false);
    try std.testing.expectEqual(Status.too_long, editor.status);
    try std.testing.expect(!editor.readyForSave());
    try std.testing.expectError(error.InvalidKey, editor.borrowForSave());
    try std.testing.expectEqualStrings(&full, editor.bytes[0..editor.len]);
    try std.testing.expectEqual(@as(usize, 0), entry.textLayout.selection.start);
    editor.insert(&entry, "ValidReplacement", false);
    try std.testing.expectEqualStrings("ValidReplacement", try editor.borrowForSave());
    try testZeros(editor.bytes[editor.len..]);
    entry.draw();
}

test "CF key editor rejects invalid replacements and wipes consumed events" {
    if (dvui.Backend.kind != .testing) return error.SkipZigTest;
    var fixture = try dvui.testing.init(.{});
    defer fixture.deinit();
    var editor: Editor = .{};
    defer editor.deinit();
    var entry: dvui.TextEntryWidget = undefined;
    editor.initEntry(&entry, .{});
    defer editor.finishEntry(&entry);
    editor.insert(&entry, "OwnedCanary!", false);
    const invalid = [_][]const u8{ "bad key", "bad\rkey", "bad\nkey", "bad\tkey", "bad\x00key", "bad\xc3\xa9" };
    for (invalid) |input| {
        entry.textLayout.selection.* = .{ .start = 0, .end = entry.len, .cursor = entry.len };
        var buffer: [40]u8 = @splat(0);
        @memcpy(buffer[0..input.len], input);
        var event: dvui.Event = .{ .target_widgetId = entry.data().id, .evt = .{ .text = .{
            .action = .{ .value = .{ .txt = buffer[0..input.len], .selected = false } },
        } } };
        try testDispatch(&editor, &entry, &event);
        try std.testing.expect(event.handled);
        try testZeros(buffer[0..input.len]);
        try std.testing.expectEqual(Status.invalid_input, editor.status);
        try std.testing.expect(!editor.readyForSave());
        try std.testing.expectError(error.InvalidKey, editor.borrowForSave());
        try std.testing.expectEqualStrings("OwnedCanary!", editor.bytes[0..editor.len]);
    }
    var accepted = "FreshCanary!".*;
    var event: dvui.Event = .{ .target_widgetId = entry.data().id, .evt = .{ .text = .{
        .action = .{ .value = .{ .txt = &accepted, .selected = true } },
    } } };
    try testDispatch(&editor, &entry, &event);
    try testZeros(&accepted);
    try std.testing.expectEqualStrings("FreshCanary!", try editor.borrowForSave());
    try std.testing.expectEqual(editor.len, entry.textLayout.selection.end);
    entry.draw();
}


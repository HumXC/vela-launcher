const std = @import("std");
const i18n = @import("i18n.zig");

/// Shared user-facing localized messages for common launcher errors.
/// Views check their domain-specific errors first, then fall back here.
pub fn common(err: anyerror) ?[]const u8 {
    const e = i18n.t().errors;
    return switch (err) {
        error.Cancelled, error.Canceled => e.cancelled,
        error.OutOfMemory => e.out_of_memory,
        error.Busy => e.busy,
        error.FilePickerUnavailable => e.file_picker_unavailable,
        error.ProviderDisabled => e.provider_disabled,
        error.TimedOut, error.Timeout, error.DeadlineExceeded, error.RequestTimeout => e.timed_out,
        error.NetworkConnectionFailed,
        error.ConnectionFailed,
        error.ConnectionReset,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.ConnectionRefused,
        error.HttpRequestFailed,
        => e.network_interrupted,
        error.NameResolutionFailed => e.name_resolution_failed,
        error.HttpStatus => e.http_status,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => e.access_denied,
        error.NoSpaceLeft, error.DiskQuota => e.no_space_left,
        error.SizeMismatch => e.size_mismatch,
        error.HashMismatch, error.ManualFileMismatch, error.ChecksumMismatch, error.Sha1Mismatch, error.Sha256Mismatch, error.Sha512Mismatch => e.hash_mismatch,
        error.InvalidInstanceName => e.invalid_instance_name,
        error.InstanceAlreadyExists, error.DuplicateInstanceName, error.DuplicateName => e.instance_already_exists,
        error.RecoveryRequired => e.recovery_required,
        error.ProtectedPath => e.protected_path,
        else => null,
    };
}

pub fn formatFallback(arena: std.mem.Allocator, err: anyerror) []const u8 {
    return i18n.fmtAlloc(arena, i18n.t().errors.operation_failed, .{ .err = @errorName(err) });
}

test "common error text covers shared errors and returns null for unknown errors" {
    try std.testing.expectEqualStrings("操作已取消。", common(error.Canceled).?);
    try std.testing.expectEqualStrings("操作已取消。", common(error.Cancelled).?);
    try std.testing.expect(common(error.TimedOut) != null);
    try std.testing.expect(common(error.UnknownCustomError) == null);
}

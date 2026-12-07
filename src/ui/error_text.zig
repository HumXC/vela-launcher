const std = @import("std");

/// Shared user-facing Chinese messages for common launcher errors.
/// Views check their domain-specific errors first, then fall back here.
pub fn common(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.Cancelled, error.Canceled => "操作已取消。",
        error.OutOfMemory => "内存不足，操作未完成。",
        error.Busy => "当前正在处理其他操作，请稍后重试。",
        error.ConfigPublicationUncertain => "配置保存状态不确定，请先恢复配置后再试。",
        error.FilePickerUnavailable => "文件选择器暂不可用。",
        error.ProviderDisabled => "CurseForge 尚未配置，请在设置中配置后使用。",
        error.TimedOut, error.Timeout, error.DeadlineExceeded, error.RequestTimeout => "连接或传输等待超时，请检查网络后重试。",
        error.NetworkConnectionFailed,
        error.ConnectionFailed,
        error.ConnectionReset,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.ConnectionRefused,
        error.HttpRequestFailed,
        => "网络连接中断，请检查网络后重试。",
        error.NameResolutionFailed => "无法解析服务器地址，请检查网络设置。",
        error.HttpStatus => "服务器返回错误，请稍后重试。",
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "没有写入权限，请检查目录权限后重试。",
        error.NoSpaceLeft, error.DiskQuota => "无法保存更改，磁盘可用空间或配额不足。",
        error.SizeMismatch => "下载文件大小与预期不符，文件可能不完整。",
        error.HashMismatch, error.ManualFileMismatch, error.ChecksumMismatch, error.Sha1Mismatch, error.Sha256Mismatch, error.Sha512Mismatch => "文件校验不通过，请重新获取或选择。",
        error.InvalidInstanceName => "实例名称无效，请勿使用路径分隔符或保留名称。",
        error.InstanceAlreadyExists, error.DuplicateInstanceName, error.DuplicateName => "实例名称已存在，请换一个名称。",
        error.RecoveryRequired => "上次文件操作尚未恢复，请先恢复后再试。",
        error.ProtectedPath => "包含受保护路径，无法写入。",
        else => null,
    };
}

pub fn formatFallback(arena: std.mem.Allocator, err: anyerror) []const u8 {
    return std.fmt.allocPrint(arena, "操作失败：{s}", .{@errorName(err)}) catch @errorName(err);
}

test "common error text covers shared errors and returns null for unknown errors" {
    try std.testing.expectEqualStrings("操作已取消。", common(error.Canceled).?);
    try std.testing.expectEqualStrings("操作已取消。", common(error.Cancelled).?);
    try std.testing.expect(common(error.TimedOut) != null);
    try std.testing.expect(common(error.UnknownCustomError) == null);
}

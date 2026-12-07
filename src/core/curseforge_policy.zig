const credentials = @import("credentials.zig");

/// Reference-only configuration shared by content, pack discovery and installation.
pub const CurseForgePolicy = struct {
    enabled: bool = false,
    terms_approved: bool = false,
    credential_ref: ?credentials.Reference = null,
};

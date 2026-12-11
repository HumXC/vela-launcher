//! Mod/content dependency graph resolver and conflict planner.
const std = @import("std");
const testing = std.testing;
const cp = @import("../content_providers.zig");

const Owned = cp.Owned;
const Provider = cp.Provider;
const Compatibility = cp.Compatibility;
const Version = cp.Version;
const Dependency = cp.Dependency;
const compatible = cp.compatible;
const max_items = cp.max_items;
const token = cp.token;
const uniqueVersions = cp.uniqueVersions;
const test_filter: Compatibility = .{ .minecraft_version = "1.20.1", .loader = .fabric };

pub const VersionKey = struct { provider: Provider, id: []const u8 };
pub const DependencyChoice = struct {
    from: VersionKey,
    dependency_index: usize,
    include: bool,
    version_id: ?[]const u8 = null,
};
pub const IssueKind = enum { optional_choice, ambiguous_version, required_unknown, incompatible, embedded_external };
pub const DependencyIssue = struct { from_index: usize, dependency_index: usize, kind: IssueKind };
pub const DependencyPlan = struct {
    /// Indices into the input catalog, in dependency-first order. No borrowed pointers.
    indices: []const usize,
    issues: []const DependencyIssue,
    ready: bool,
};

pub fn planDependencies(a: std.mem.Allocator, versions: []const Version, roots: []const VersionKey, filter: Compatibility, choices: []const DependencyChoice) !Owned(DependencyPlan) {
    if (versions.len > max_items or roots.len > max_items or choices.len > max_items) return error.TooManyItems;
    try uniqueVersions(versions);
    for (versions) |v| {
        _ = try token(v.id);
        _ = try token(v.project_id);
        if (v.dependencies.len > max_items) return error.TooManyItems;
    }
    for (choices, 0..) |choice, i| {
        const vi = findVersion(versions, choice.from) orelse return error.InvalidChoice;
        if (choice.dependency_index >= versions[vi].dependencies.len) return error.InvalidChoice;
        const dep = versions[vi].dependencies[choice.dependency_index];
        if (dep.kind == .incompatible or dep.kind == .embedded or (!choice.include and dep.kind == .required)) return error.InvalidChoice;
        if (choice.version_id) |id| _ = try token(id);
        for (choices[0..i]) |other| if (choice.from.provider == other.from.provider and std.mem.eql(u8, choice.from.id, other.from.id) and choice.dependency_index == other.dependency_index) return error.DuplicateChoice;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const aa = arena.allocator();
    const colors = try aa.alloc(u8, versions.len);
    @memset(colors, 0);
    var resolver: Resolver = .{ .a = aa, .versions = versions, .filter = filter, .choices = choices, .colors = colors };
    for (roots) |root| try resolver.visit(findVersion(versions, root) orelse return error.UnknownRequiredVersion, 0);
    for (resolver.indices.items) |vi| for (versions[vi].dependencies, 0..) |dep, di| {
        if (dep.kind != .incompatible) continue;
        for (resolver.indices.items) |candidate| if (matches(versions[candidate], versions[vi].provider, dep)) {
            try resolver.issues.append(aa, .{ .from_index = vi, .dependency_index = di, .kind = .incompatible });
            break;
        };
    };
    const indices = try resolver.indices.toOwnedSlice(aa);
    const issues = try resolver.issues.toOwnedSlice(aa);
    const value: DependencyPlan = .{ .indices = indices, .issues = issues, .ready = issues.len == 0 };
    return .{ .arena = arena, .value = value };
}
fn findVersion(versions: []const Version, key: VersionKey) ?usize {
    for (versions, 0..) |v, i| if (v.provider == key.provider and std.mem.eql(u8, v.id, key.id)) return i;
    return null;
}
fn matches(v: Version, provider: Provider, dep: Dependency) bool {
    if (v.provider != provider) return false;
    if (dep.project_id) |id| if (!std.mem.eql(u8, v.project_id, id)) return false;
    if (dep.version_id) |id| if (!std.mem.eql(u8, v.id, id)) return false;
    return dep.project_id != null or dep.version_id != null;
}
const Resolver = struct {
    a: std.mem.Allocator,
    versions: []const Version,
    filter: Compatibility,
    choices: []const DependencyChoice,
    colors: []u8,
    indices: std.ArrayList(usize) = .empty,
    issues: std.ArrayList(DependencyIssue) = .empty,
    fn visit(self: *Resolver, vi: usize, depth: usize) anyerror!void {
        if (depth > 256) return error.DependencyDepth;
        if (self.colors[vi] == 1) return error.DependencyCycle;
        if (self.colors[vi] == 2) return;
        const version = self.versions[vi];
        if (!compatible(version, self.filter)) return error.IncompatibleVersion;
        self.colors[vi] = 1;
        for (version.dependencies, 0..) |dep, di| {
            if (dep.kind == .incompatible) continue;
            if (dep.kind == .embedded) {
                // Embedded dependencies ship inside the parent, not as another jar.
                if (dep.project_id == null and dep.version_id == null and dep.file_name == null) try self.issues.append(self.a, .{ .from_index = vi, .dependency_index = di, .kind = .embedded_external });
                continue;
            }
            var choice: ?DependencyChoice = null;
            for (self.choices) |c| if (c.from.provider == version.provider and std.mem.eql(u8, c.from.id, version.id) and c.dependency_index == di) {
                choice = c;
                break;
            };
            if (dep.kind == .optional and choice == null) {
                try self.issues.append(self.a, .{ .from_index = vi, .dependency_index = di, .kind = .optional_choice });
                continue;
            }
            if (choice) |c| if (!c.include) continue;
            var candidate: ?usize = null;
            var count: usize = 0;
            for (self.versions, 0..) |v, i| {
                if (!matches(v, version.provider, dep) or !compatible(v, self.filter)) continue;
                if (choice) |c| if (c.version_id) |id| if (!std.mem.eql(u8, id, v.id)) continue;
                candidate = i;
                count += 1;
            }
            if (count != 1) {
                try self.issues.append(self.a, .{ .from_index = vi, .dependency_index = di, .kind = if (count == 0) .required_unknown else .ambiguous_version });
                continue;
            }
            try self.visit(candidate.?, depth + 1);
        }
        // Two distinct versions of the same project cannot be silently co-installed.
        for (self.indices.items) |other| if (self.versions[other].provider == version.provider and std.mem.eql(u8, self.versions[other].project_id, version.project_id)) return error.ProjectVersionConflict;
        self.colors[vi] = 2;
        try self.indices.append(self.a, vi);
    }
};

fn fixtureVersion(id: []const u8, project_id: []const u8, deps: []const Dependency) Version {
    return .{ .provider = .modrinth, .id = id, .project_id = project_id, .name = id, .minecraft_versions = &.{"1.20.1"}, .loaders = &.{"fabric"}, .files = &.{}, .dependencies = deps };
}
fn exerciseDependencies(a: std.mem.Allocator) !void {
    const versions = [_]Version{ fixtureVersion("a", "A", &.{.{ .kind = .required, .project_id = "B" }}), fixtureVersion("b", "B", &.{}) };
    var plan = try planDependencies(a, &versions, &.{.{ .provider = .modrinth, .id = "a" }}, test_filter, &.{});
    defer plan.deinit();
    try testing.expect(plan.value.ready);
}
test "dependency cycles unknown required ambiguity optional and incompatible" {
    const root: VersionKey = .{ .provider = .modrinth, .id = "a" };
    const cycles = [_]Version{ fixtureVersion("a", "A", &.{.{ .kind = .required, .project_id = "B" }}), fixtureVersion("b", "B", &.{.{ .kind = .required, .project_id = "A" }}) };
    try testing.expectError(error.DependencyCycle, planDependencies(testing.allocator, &cycles, &.{root}, test_filter, &.{}));
    const missing = [_]Version{fixtureVersion("a", "A", &.{.{ .kind = .required, .project_id = "missing" }})};
    var unresolved = try planDependencies(testing.allocator, &missing, &.{root}, test_filter, &.{});
    defer unresolved.deinit();
    try testing.expect(!unresolved.value.ready);
    try testing.expectEqual(IssueKind.required_unknown, unresolved.value.issues[0].kind);
    const optional = [_]Version{ fixtureVersion("a", "A", &.{.{ .kind = .optional, .project_id = "B" }}), fixtureVersion("b", "B", &.{}), fixtureVersion("c", "B", &.{}) };
    var undecided = try planDependencies(testing.allocator, &optional, &.{root}, test_filter, &.{});
    defer undecided.deinit();
    try testing.expectEqual(IssueKind.optional_choice, undecided.value.issues[0].kind);
    var ambiguous = try planDependencies(testing.allocator, &optional, &.{root}, test_filter, &.{.{ .from = root, .dependency_index = 0, .include = true }});
    defer ambiguous.deinit();
    try testing.expectEqual(IssueKind.ambiguous_version, ambiguous.value.issues[0].kind);
    var chosen = try planDependencies(testing.allocator, &optional, &.{root}, test_filter, &.{.{ .from = root, .dependency_index = 0, .include = true, .version_id = "b" }});
    defer chosen.deinit();
    try testing.expect(chosen.value.ready);
    try testing.expectEqualSlices(usize, &.{ 1, 0 }, chosen.value.indices);
    const incompatible = [_]Version{ fixtureVersion("a", "A", &.{.{ .kind = .incompatible, .project_id = "B" }}), fixtureVersion("b", "B", &.{}) };
    var blocked = try planDependencies(testing.allocator, &incompatible, &.{ root, .{ .provider = .modrinth, .id = "b" } }, test_filter, &.{});
    defer blocked.deinit();
    try testing.expectEqual(IssueKind.incompatible, blocked.value.issues[0].kind);
    const pinned_mismatch = [_]Version{
        fixtureVersion("a", "A", &.{.{ .kind = .required, .project_id = "B", .version_id = "b-required" }}),
        fixtureVersion("b-other", "B", &.{}),
    };
    var mismatch_plan = try planDependencies(testing.allocator, &pinned_mismatch, &.{root}, test_filter, &.{});
    defer mismatch_plan.deinit();
    try testing.expect(!mismatch_plan.value.ready);
    try testing.expectEqual(IssueKind.required_unknown, mismatch_plan.value.issues[0].kind);
    const quilt_compatible = [_]Version{
        fixtureVersion("a", "A", &.{.{ .kind = .required, .project_id = "B", .version_id = "b-1" }}),
        fixtureVersion("b-1", "B", &.{}),
    };
    var quilt_plan = try planDependencies(testing.allocator, &quilt_compatible, &.{root}, .{ .minecraft_version = "1.20.1", .loader = .quilt }, &.{});
    defer quilt_plan.deinit();
    try testing.expect(quilt_plan.value.ready);
    try @import("test_allocations").checkAllAllocationFailures(testing.allocator, exerciseDependencies, .{});
}

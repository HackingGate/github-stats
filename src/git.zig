const std = @import("std");
const contribution_languages = @import("contribution_languages.zig");

pub const LanguageContribution = contribution_languages.LanguageContribution;

pub const ContributionStats = struct {
    lines_changed: u32,
    languages: []LanguageContribution,

    pub fn deinit(self: ContributionStats, allocator: std.mem.Allocator) void {
        for (self.languages) |language| language.deinit(allocator);
        allocator.free(self.languages);
    }
};

var is_installed: ?bool = null;

pub fn isInstalled(gpa: std.mem.Allocator, io: std.Io) bool {
    if (is_installed) |v| {
        return v;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = std.process.run(arena.allocator(), io, .{
        .argv = &.{ "git", "--version" },
    }) catch {
        is_installed = false;
        return is_installed.?;
    };
    is_installed = switch (run.term) {
        .exited => |v| v == 0,
        else => false,
    };
    return is_installed.?;
}

pub fn currentCommit(gpa: std.mem.Allocator, io: std.Io) ![]const u8 {
    if (!isInstalled(gpa, io)) return error.GitNotInstalled;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = try std.process.run(arena.allocator(), io, .{
        .argv = &.{ "git", "rev-parse", "HEAD" },
    });
    return try gpa.dupe(u8, run.stdout[0..8]);
}

pub fn getLinesChanged(
    gpa: std.mem.Allocator,
    io: std.Io,
    login: []const u8,
    token: []const u8,
    repo: []const u8,
    emails: []const []const u8,
) !u32 {
    const stats = try getContributionStats(gpa, io, login, token, repo, emails);
    defer stats.deinit(gpa);
    return stats.lines_changed;
}

pub fn getContributionLanguages(
    gpa: std.mem.Allocator,
    io: std.Io,
    login: []const u8,
    token: []const u8,
    repo: []const u8,
    emails: []const []const u8,
) ![]LanguageContribution {
    const stats = try getContributionStats(gpa, io, login, token, repo, emails);
    return stats.languages;
}

pub fn getContributionStats(
    gpa: std.mem.Allocator,
    io: std.Io,
    login: []const u8,
    token: []const u8,
    repo: []const u8,
    emails: []const []const u8,
) !ContributionStats {
    if (!isInstalled(gpa, io)) return error.GitNotInstalled;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    const repo_path = try std.mem.replaceOwned(u8, allocator, repo, "/", "_");
    // GitHub ignores the username for token auth, but App installation tokens
    // are documented with x-access-token, and it works for user tokens too
    const repo_url = try std.fmt.allocPrint(
        allocator,
        "https://x-access-token:{s}@github.com/{s}.git",
        .{ token, repo },
    );
    const clone = try std.process.run(allocator, io, .{
        .argv = &.{
            "git",
            "clone",
            "--bare",
            "--filter=blob:limit=1m",
            "--no-tags",
            "--single-branch",
            repo_url,
            repo_path,
        },
    });
    switch (clone.term) {
        .exited => |v| if (v != 0) return error.CloneFailed,
        else => return error.CloneFailed,
    }
    defer std.Io.Dir.cwd().deleteTree(io, repo_path) catch {};

    return try contributionStatsFromRepoPath(gpa, io, repo_path, login, emails);
}

fn contributionStatsFromRepoPath(
    gpa: std.mem.Allocator,
    io: std.Io,
    repo_path: []const u8,
    login: []const u8,
    emails: []const []const u8,
) !ContributionStats {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();

    const author_patterns = try buildAuthorPatterns(allocator, login, emails);
    const author_args = try allocator.alloc([]const u8, author_patterns.len * 2);
    for (author_patterns, 0..) |author, i| {
        author_args[i * 2] = "--author";
        author_args[i * 2 + 1] = author;
    }
    const log_args = try std.mem.concat(allocator, []const u8, &.{
        &.{
            "git",
            "-C",
            repo_path,
            "log",
            "--all",
            "-z",
            "--numstat",
            "--pretty=tformat:",
        },
        author_args,
    });
    const log = try std.process.run(allocator, io, .{ .argv = log_args });
    switch (log.term) {
        .exited => |v| if (v != 0) return error.LogFailed,
        else => return error.LogFailed,
    }

    const lines_changed = countChangedLines(log.stdout);
    const excluded = try excludedPaths(allocator, io, repo_path, log.stdout);
    const languages = try contribution_languages.parseNumstat(gpa, log.stdout, excluded);
    errdefer {
        for (languages) |language| language.deinit(gpa);
        gpa.free(languages);
    }
    return .{
        .lines_changed = lines_changed,
        .languages = languages,
    };
}

// Files with any of these attributes are left out of GitHub's language totals
// https://github.com/github-linguist/linguist/blob/main/docs/overrides.md
const excluding_attributes = [_][]const u8{
    "linguist-generated",
    "linguist-vendored",
    "linguist-documentation",
};

/// Finds the paths in the log that the repository's current `.gitattributes`
/// files leave out of its language totals. The result is allocated in `arena`
/// and may point into `numstat`.
fn excludedPaths(
    arena: std.mem.Allocator,
    io: std.Io,
    repo_path: []const u8,
    numstat: []const u8,
) !contribution_languages.PathSet {
    var paths: contribution_languages.PathSet = .empty;
    var entries = contribution_languages.NumstatIterator.init(numstat);
    while (entries.next()) |entry| {
        if (contribution_languages.classifyPath(entry.path) == null) continue;
        try paths.put(arena, entry.path, {});
    }

    const command: []const []const u8 = &.{
        "git", "-C", repo_path, "check-attr", "--source=HEAD", "-z",
    };
    const prefix = try std.mem.concat(arena, []const u8, &.{
        command, &excluding_attributes, &.{"--"},
    });

    var excluded: contribution_languages.PathSet = .empty;
    var iterator = paths.keyIterator();
    var argv: std.ArrayList([]const u8) = .empty;
    while (true) {
        // Stay below the shortest command line limit, which is 32 KiB
        const max_path_bytes = 16 * 1024;
        argv.clearRetainingCapacity();
        try argv.appendSlice(arena, prefix);
        var path_bytes: usize = 0;
        while (path_bytes < max_path_bytes) {
            const path = iterator.next() orelse break;
            try argv.append(arena, path.*);
            path_bytes += path.len + 1;
        }
        if (argv.items.len == prefix.len) break;

        const check = try std.process.run(arena, io, .{ .argv = argv.items });
        const succeeded = switch (check.term) {
            .exited => |v| v == 0,
            else => false,
        };
        if (!succeeded) {
            // Git before 2.40 cannot read attributes from a commit
            std.log.warn(
                "Counting generated files because git check-attr failed: {s}",
                .{std.mem.trim(u8, check.stderr, "\n")},
            );
            return .empty;
        }
        var fields = std.mem.splitScalar(u8, check.stdout, 0);
        while (fields.next()) |path| {
            _ = fields.next() orelse break;
            const value = fields.next() orelse break;
            if (std.mem.eql(u8, value, "set") or std.mem.eql(u8, value, "true")) {
                try excluded.put(arena, path, {});
            }
        }
    }
    return excluded;
}

fn countChangedLines(numstat: []const u8) u32 {
    var lines_changed: u32 = 0;
    var entries = contribution_languages.NumstatIterator.init(numstat);
    while (entries.next()) |entry| lines_changed += entry.lines_changed;
    return lines_changed;
}

fn buildAuthorPatterns(
    allocator: std.mem.Allocator,
    login: []const u8,
    emails: []const []const u8,
) ![][]const u8 {
    var patterns = try std.ArrayList([]const u8).initCapacity(
        allocator,
        emails.len + 5,
    );
    for (emails) |email| {
        try appendUnique(allocator, &patterns, email);
    }

    try appendLoginPatterns(allocator, &patterns, login);
    const lower_login = try std.ascii.allocLowerString(allocator, login);
    if (!std.mem.eql(u8, lower_login, login)) {
        try appendLoginPatterns(allocator, &patterns, lower_login);
    }

    return try patterns.toOwnedSlice(allocator);
}

fn appendLoginPatterns(
    allocator: std.mem.Allocator,
    patterns: *std.ArrayList([]const u8),
    login: []const u8,
) !void {
    try appendUnique(allocator, patterns, login);
    try appendUnique(
        allocator,
        patterns,
        try std.fmt.allocPrint(
            allocator,
            "{s}@users\\.noreply\\.github\\.com",
            .{login},
        ),
    );
    try appendUnique(
        allocator,
        patterns,
        try std.fmt.allocPrint(
            allocator,
            "[0-9][0-9]*+{s}@users\\.noreply\\.github\\.com",
            .{login},
        ),
    );
}

fn appendUnique(
    allocator: std.mem.Allocator,
    patterns: *std.ArrayList([]const u8),
    pattern: []const u8,
) !void {
    for (patterns.items) |existing| {
        if (std.mem.eql(u8, existing, pattern)) return;
    }
    try patterns.append(allocator, pattern);
}

test "git integration attributes changed file languages to selected author emails" {
    if (!isInstalled(std.testing.allocator, std.testing.io)) {
        return error.SkipZigTest;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo");
    const repo_path = try std.fmt.allocPrint(
        std.testing.allocator,
        ".zig-cache/tmp/{s}/repo",
        .{tmp.sub_path},
    );
    defer std.testing.allocator.free(repo_path);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try runGit(allocator, &.{ "git", "init", repo_path });
    try runGit(allocator, &.{ "git", "-C", repo_path, "config", "user.name", "Committer" });
    try runGit(allocator, &.{ "git", "-C", repo_path, "config", "user.email", "committer@example.com" });

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/owned.zig",
        .data = "pub fn owned() void {}\nconst x = 1;\n",
    });
    try runGit(allocator, &.{ "git", "-C", repo_path, "add", "owned.zig" });
    try runGit(allocator, &.{
        "git",
        "-C",
        repo_path,
        "commit",
        "--author",
        "Selected <selected@example.com>",
        "-m",
        "selected zig",
    });

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/README.md",
        .data = "# Notes\n",
    });
    try runGit(allocator, &.{ "git", "-C", repo_path, "add", "README.md" });
    try runGit(allocator, &.{
        "git",
        "-C",
        repo_path,
        "commit",
        "--author",
        "Selected <selected@example.com>",
        "-m",
        "selected docs",
    });

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/other.c",
        .data = "int other(void) { return 1; }\n",
    });
    try runGit(allocator, &.{ "git", "-C", repo_path, "add", "other.c" });
    try runGit(allocator, &.{
        "git",
        "-C",
        repo_path,
        "commit",
        "--author",
        "Other <other@example.com>",
        "-m",
        "other c",
    });

    const stats = try contributionStatsFromRepoPath(
        std.testing.allocator,
        std.testing.io,
        repo_path,
        "selected",
        &.{"selected@example.com"},
    );
    defer stats.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 3), stats.lines_changed);
    try std.testing.expectEqual(@as(usize, 1), stats.languages.len);
    try std.testing.expectEqualStrings("Zig", stats.languages[0].name);
    try std.testing.expectEqual(@as(u32, 2), stats.languages[0].lines_changed);
}

test "git integration leaves out files that .gitattributes excludes" {
    if (!isInstalled(std.testing.allocator, std.testing.io)) {
        return error.SkipZigTest;
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "repo/catalog");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const repo_path = try std.fmt.allocPrint(
        allocator,
        ".zig-cache/tmp/{s}/repo",
        .{tmp.sub_path},
    );

    try runGit(allocator, &.{ "git", "init", repo_path });
    try runGit(allocator, &.{ "git", "-C", repo_path, "config", "user.name", "Selected" });
    try runGit(allocator, &.{ "git", "-C", repo_path, "config", "user.email", "selected@example.com" });

    const files = [_][2][]const u8{
        .{ "repo/catalog.js", "const a = 1;\nconst b = 2;\nconst c = 3;\n" },
        .{ "repo/app.js", "run();\n" },
        .{ "repo/lib.py", "a = 1\nb = 2\n" },
        .{ "repo/catalog/hand.js", "one();\ntwo();\n" },
    };
    for (files) |file| {
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    try runGit(allocator, &.{ "git", "-C", repo_path, "add", "." });
    try runGit(allocator, &.{ "git", "-C", repo_path, "commit", "-m", "add files" });

    // The attributes arrive later than the files, and one file moves under them
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "repo/.gitattributes",
        .data =
        \\catalog/** linguist-generated
        \\catalog/hand.js -linguist-generated
        \\*.py linguist-vendored=true
        \\
        ,
    });
    try runGit(allocator, &.{ "git", "-C", repo_path, "mv", "catalog.js", "catalog/archive.js" });
    try runGit(allocator, &.{ "git", "-C", repo_path, "add", "." });
    try runGit(allocator, &.{ "git", "-C", repo_path, "commit", "-m", "mark generated" });

    const stats = try contributionStatsFromRepoPath(
        std.testing.allocator,
        std.testing.io,
        repo_path,
        "selected",
        &.{"selected@example.com"},
    );
    defer stats.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 11), stats.lines_changed);
    try std.testing.expectEqual(@as(usize, 1), stats.languages.len);
    try std.testing.expectEqualStrings("JavaScript", stats.languages[0].name);
    try std.testing.expectEqual(@as(u32, 3), stats.languages[0].lines_changed);
}

test "numstat line totals include unclassified text files" {
    try std.testing.expectEqual(
        @as(u32, 15),
        countChangedLines(
            "10\t2\tsrc/main.zig\x003\t0\tREADME.md\x00-\t-\tassets/logo.png\x00",
        ),
    );
}

test "author patterns include login and GitHub noreply variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const patterns = try buildAuthorPatterns(
        arena.allocator(),
        "SampleUser",
        &.{"real@example.com"},
    );

    try expectPattern(patterns, "real@example.com");
    try expectPattern(patterns, "SampleUser");
    try expectPattern(patterns, "SampleUser@users\\.noreply\\.github\\.com");
    try expectPattern(patterns, "[0-9][0-9]*+SampleUser@users\\.noreply\\.github\\.com");
    try expectPattern(patterns, "sampleuser");
    try expectPattern(patterns, "sampleuser@users\\.noreply\\.github\\.com");
    try expectPattern(patterns, "[0-9][0-9]*+sampleuser@users\\.noreply\\.github\\.com");
}

fn expectPattern(patterns: []const []const u8, expected: []const u8) !void {
    for (patterns) |pattern| {
        if (std.mem.eql(u8, pattern, expected)) return;
    }
    return error.ExpectedPatternMissing;
}

fn runGit(allocator: std.mem.Allocator, argv: []const []const u8) !void {
    const run = try std.process.run(allocator, std.testing.io, .{ .argv = argv });
    switch (run.term) {
        .exited => |code| if (code != 0) return error.GitCommandFailed,
        else => return error.GitCommandFailed,
    }
}

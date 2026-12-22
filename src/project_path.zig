//! Which folders belong to one project. Tabs share a sidebar group only inside one project:
//! `Shop/frontend` and `Shop/backend` do, two projects of `~/Projects` do not.

const std = @import("std");
const builtin = @import("builtin");
const git_info = @import("git_info.zig");

/// Names of folders that hold many projects, so two folders inside one are two projects.
/// They count only at the start of a path: `Shop/src` is a part of `Shop`.
const collections = [_][]const u8{
    "desktop",   "escritorio",   "documents",    "documentos", "downloads", "descargas",
    "projects",  "proyectos",    "code",         "codigo",     "dev",       "develop",
    "developer", "development",  "desarrollo",   "src",        "source",    "sources",
    "repos",     "repositories", "repositorios", "git",        "github",    "gitlab",
    "bitbucket", "workspace",    "workspaces",   "work",       "trabajo",   "sites",
    "clients",   "clientes",     "go",           "github.com", "tmp",       "private",
    "opt",       "srv",          "usr",          "var",        "mnt",       "www",
};

fn isCollection(name: []const u8) bool {
    for (collections) |c| {
        if (std.ascii.eqlIgnoreCase(name, c)) return true;
    }
    return false;
}

fn isSep(c: u8) bool {
    return c == '/' or (builtin.os.tag == .windows and c == '\\');
}

/// The end of the folder name that follows `from`, or null at the end of the path.
fn nextEnd(path: []const u8, from: usize) ?usize {
    var i = from;
    while (i < path.len and isSep(path[i])) i += 1;
    if (i == path.len) return null;
    while (i < path.len and !isSep(path[i])) i += 1;
    return i;
}

/// The length of the start of `path` that is never a project: the home folder, a drive, or the
/// home of another user.
fn rootLen(path: []const u8, home: []const u8) usize {
    var h = home;
    while (h.len > 1 and isSep(h[h.len - 1])) h = h[0 .. h.len - 1];
    if (h.len > 1 and git_info.isSameOrSubPath(path, h)) return h.len;
    if (builtin.os.tag == .windows) return if (path.len >= 2 and path[1] == ':') 2 else 0;

    const mounts = [_]struct { dir: []const u8, below: usize }{
        .{ .dir = "/Volumes", .below = 1 },
        .{ .dir = "/Users", .below = 1 },
        .{ .dir = "/home", .below = 1 },
        .{ .dir = "/mnt", .below = 1 },
        .{ .dir = "/media", .below = 2 },
    };
    for (mounts) |m| {
        if (!git_info.isSameOrSubPath(path, m.dir)) continue;
        var end = m.dir.len;
        for (0..m.below) |_| end = nextEnd(path, end) orelse return end;
        return end;
    }
    return 0;
}

/// The folder of the project that `path` is in, or null when `path` only holds projects.
fn projectFolder(path: []const u8, home: []const u8) ?[]const u8 {
    var end = rootLen(path, home);
    while (nextEnd(path, end)) |next| {
        var start = end;
        while (isSep(path[start])) start += 1;
        if (!isCollection(path[start..next])) return path[0..next];
        end = next;
    }
    return null;
}

/// The deepest folder that holds both `a` and `b`, or null when they are not one project.
/// The result is a part of `a`.
pub fn commonProject(a: []const u8, b: []const u8, home: []const u8) ?[]const u8 {
    if (git_info.pathsEqual(a, b)) return a;
    const project = projectFolder(a, home) orelse return null;
    if (!git_info.isSameOrSubPath(b, project)) return null;
    var end = project.len;
    while (nextEnd(a, end)) |next| {
        if (!git_info.isSameOrSubPath(b, a[0..next])) break;
        end = next;
    }
    return a[0..end];
}

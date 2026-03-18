//! SQLite-backed persistence for cron job run history.
//!
//! Stores run records in `~/.nullclaw/cron_runs.db` so that both the daemon
//! (which writes runs) and the REST API (which reads them) share the same data.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const platform = @import("platform.zig");
const cron = @import("cron.zig");
const CronRun = cron.CronRun;

const log = std.log.scoped(.cron_runs_db);

const sqlite = if (build_options.enable_sqlite)
    @import("memory/engines/sqlite.zig")
else
    struct {
        pub const c = struct {};
        pub const SQLITE_STATIC: ?*anyopaque = null;
    };

const c = sqlite.c;

const CREATE_TABLE_SQL =
    \\CREATE TABLE IF NOT EXISTS cron_runs (
    \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
    \\  job_id TEXT NOT NULL,
    \\  started_at INTEGER NOT NULL,
    \\  finished_at INTEGER NOT NULL,
    \\  status TEXT NOT NULL,
    \\  output TEXT,
    \\  duration_ms INTEGER
    \\);
;

const CREATE_INDEX_SQL =
    \\CREATE INDEX IF NOT EXISTS idx_cron_runs_job_id
    \\  ON cron_runs (job_id, id DESC);
;

const INSERT_SQL =
    \\INSERT INTO cron_runs (job_id, started_at, finished_at, status, output, duration_ms)
    \\VALUES (?1, ?2, ?3, ?4, ?5, ?6);
;

const SELECT_RUNS_SQL =
    \\SELECT id, job_id, started_at, finished_at, status, output, duration_ms
    \\FROM cron_runs
    \\WHERE job_id = ?1
    \\ORDER BY id DESC
    \\LIMIT ?2;
;

const PRUNE_SQL =
    \\DELETE FROM cron_runs
    \\WHERE job_id = ?1
    \\  AND id NOT IN (
    \\    SELECT id FROM cron_runs WHERE job_id = ?1 ORDER BY id DESC LIMIT ?2
    \\  );
;

/// Get the default cron_runs.db path: ~/.nullclaw/cron_runs.db
pub fn dbPath(allocator: std.mem.Allocator) ![]const u8 {
    const home = try platform.getHomeDir(allocator);
    defer allocator.free(home);
    return std.fs.path.join(allocator, &.{ home, ".nullclaw", "cron_runs.db" });
}

/// Open (or create) the cron_runs database and ensure the schema exists.
/// Returns an opaque handle that must be closed with `closeDb`.
pub fn openDb(allocator: std.mem.Allocator) !*c.sqlite3 {
    if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;

    const path = try dbPath(allocator);
    defer allocator.free(path);
    return openDbAtPath(path);
}

/// Open a database at a specific path (useful for testing with temp files).
pub fn openDbAtPath(path: []const u8) !*c.sqlite3 {
    if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;

    // sqlite3_open requires a null-terminated string
    var path_buf: [4096]u8 = undefined;
    if (path.len >= path_buf.len) return error.PathTooLong;
    @memcpy(path_buf[0..path.len], path);
    path_buf[path.len] = 0;
    const path_z: [*:0]const u8 = path_buf[0..path.len :0];

    var db: ?*c.sqlite3 = null;
    var rc = c.sqlite3_open(path_z, &db);
    if (rc != c.SQLITE_OK) {
        if (db) |d| _ = c.sqlite3_close(d);
        return error.SqliteOpenFailed;
    }

    // Set busy timeout for concurrent access
    _ = c.sqlite3_busy_timeout(db.?, 5000);

    // Enable WAL mode for better concurrent read/write
    rc = execSimple(db.?, "PRAGMA journal_mode=WAL;");
    if (rc != c.SQLITE_OK) {
        log.warn("failed to enable WAL mode: {d}", .{rc});
    }

    // Create table and index
    rc = execSimple(db.?, CREATE_TABLE_SQL);
    if (rc != c.SQLITE_OK) {
        _ = c.sqlite3_close(db.?);
        return error.SqliteSchemaFailed;
    }

    rc = execSimple(db.?, CREATE_INDEX_SQL);
    if (rc != c.SQLITE_OK) {
        _ = c.sqlite3_close(db.?);
        return error.SqliteSchemaFailed;
    }

    return db.?;
}

/// Close the database handle.
pub fn closeDb(db: *c.sqlite3) void {
    if (comptime !build_options.enable_sqlite) return;
    _ = c.sqlite3_close(db);
}

/// Insert a run record into the database.
pub fn insertRun(
    db: *c.sqlite3,
    job_id: []const u8,
    started_at_s: i64,
    finished_at_s: i64,
    status: []const u8,
    output: ?[]const u8,
) !void {
    if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;

    var stmt: ?*c.sqlite3_stmt = null;
    var rc = c.sqlite3_prepare_v2(db, INSERT_SQL, INSERT_SQL.len, &stmt, null);
    if (rc != c.SQLITE_OK) return error.SqlitePrepareFailed;
    defer _ = c.sqlite3_finalize(stmt);

    // Bind parameters
    _ = c.sqlite3_bind_text(stmt, 1, job_id.ptr, @intCast(job_id.len), sqlite.SQLITE_STATIC);
    _ = c.sqlite3_bind_int64(stmt, 2, started_at_s);
    _ = c.sqlite3_bind_int64(stmt, 3, finished_at_s);
    _ = c.sqlite3_bind_text(stmt, 4, status.ptr, @intCast(status.len), sqlite.SQLITE_STATIC);
    if (output) |o| {
        _ = c.sqlite3_bind_text(stmt, 5, o.ptr, @intCast(o.len), sqlite.SQLITE_STATIC);
    } else {
        _ = c.sqlite3_bind_null(stmt, 5);
    }

    const duration_ms = (finished_at_s - started_at_s) * 1000;
    _ = c.sqlite3_bind_int64(stmt, 6, duration_ms);

    rc = c.sqlite3_step(stmt);
    if (rc != c.SQLITE_DONE) return error.SqliteInsertFailed;
}

/// List recent runs for a job, ordered newest-first, up to `limit`.
/// Caller owns the returned slice and all strings within — free with `freeRuns`.
pub fn listRuns(
    allocator: std.mem.Allocator,
    db: *c.sqlite3,
    job_id: []const u8,
    limit: usize,
) ![]CronRun {
    if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;

    var stmt: ?*c.sqlite3_stmt = null;
    const rc = c.sqlite3_prepare_v2(db, SELECT_RUNS_SQL, SELECT_RUNS_SQL.len, &stmt, null);
    if (rc != c.SQLITE_OK) return error.SqlitePrepareFailed;
    defer _ = c.sqlite3_finalize(stmt);

    _ = c.sqlite3_bind_text(stmt, 1, job_id.ptr, @intCast(job_id.len), sqlite.SQLITE_STATIC);
    _ = c.sqlite3_bind_int64(stmt, 2, @intCast(limit));

    var runs: std.ArrayListUnmanaged(CronRun) = .empty;
    errdefer {
        for (runs.items) |run| freeRun(allocator, run);
        runs.deinit(allocator);
    }

    while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
        const id: u64 = @intCast(c.sqlite3_column_int64(stmt, 0));
        const job_id_ptr = c.sqlite3_column_text(stmt, 1);
        const job_id_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
        const started_at = c.sqlite3_column_int64(stmt, 2);
        const finished_at = c.sqlite3_column_int64(stmt, 3);
        const status_ptr = c.sqlite3_column_text(stmt, 4);
        const status_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
        const output_ptr = c.sqlite3_column_text(stmt, 5);
        const output_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 5));
        const duration_ms_raw = c.sqlite3_column_int64(stmt, 6);
        const duration_ms_null = c.sqlite3_column_type(stmt, 6) == c.SQLITE_NULL;

        const run = CronRun{
            .id = id,
            .job_id = try allocator.dupe(u8, job_id_ptr[0..job_id_len]),
            .started_at_s = started_at,
            .finished_at_s = finished_at,
            .status = try allocator.dupe(u8, status_ptr[0..status_len]),
            .output = if (output_ptr != null and output_len > 0)
                try allocator.dupe(u8, output_ptr[0..output_len])
            else
                null,
            .duration_ms = if (duration_ms_null) null else duration_ms_raw,
        };
        try runs.append(allocator, run);
    }

    // Reverse so oldest is first (matching existing API contract)
    std.mem.reverse(CronRun, runs.items);

    return try runs.toOwnedSlice(allocator);
}

/// Free a slice of CronRuns returned by `listRuns`.
pub fn freeRuns(allocator: std.mem.Allocator, runs: []CronRun) void {
    for (runs) |run| freeRun(allocator, run);
    allocator.free(runs);
}

fn freeRun(allocator: std.mem.Allocator, run: CronRun) void {
    allocator.free(run.job_id);
    allocator.free(run.status);
    if (run.output) |o| allocator.free(o);
}

/// Prune old runs for a job, keeping only the most recent `keep` entries.
pub fn pruneRuns(db: *c.sqlite3, job_id: []const u8, keep: usize) !void {
    if (comptime !build_options.enable_sqlite) return error.SqliteDisabled;

    var stmt: ?*c.sqlite3_stmt = null;
    var rc = c.sqlite3_prepare_v2(db, PRUNE_SQL, PRUNE_SQL.len, &stmt, null);
    if (rc != c.SQLITE_OK) return error.SqlitePrepareFailed;
    defer _ = c.sqlite3_finalize(stmt);

    _ = c.sqlite3_bind_text(stmt, 1, job_id.ptr, @intCast(job_id.len), sqlite.SQLITE_STATIC);
    _ = c.sqlite3_bind_int64(stmt, 2, @intCast(keep));

    rc = c.sqlite3_step(stmt);
    if (rc != c.SQLITE_DONE) return error.SqlitePruneFailed;
}

/// Callback-compatible wrapper for `insertRun` that accepts an opaque DB pointer.
/// Suitable for use with `CronScheduler.setRecordRunCallback`.
pub fn recordRunCallback(ctx: *anyopaque, job_id: []const u8, started_at_s: i64, finished_at_s: i64, status: []const u8, output: ?[]const u8) void {
    if (comptime !build_options.enable_sqlite) return;
    const db: *c.sqlite3 = @ptrCast(@alignCast(ctx));
    insertRun(db, job_id, started_at_s, finished_at_s, status, output) catch |err| {
        log.warn("failed to persist cron run for job '{s}': {}", .{ job_id, err });
    };
}

/// Execute a simple SQL statement with no parameters/results.
fn execSimple(db: *c.sqlite3, sql: [*:0]const u8) c_int {
    return c.sqlite3_exec(db, sql, null, null, null);
}

// ── Tests ──────────────────────────────────────────────────────────

test "openDb and insertRun" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const db = try openDbAtPath(":memory:");
    defer closeDb(db);

    try insertRun(db, "job-1", 1000, 1005, "ok", "hello world");
    try insertRun(db, "job-1", 2000, 2003, "error", null);

    const runs = try listRuns(allocator, db, "job-1", 10);
    defer freeRuns(allocator, runs);

    try std.testing.expectEqual(@as(usize, 2), runs.len);
    // Oldest first after reversal
    try std.testing.expectEqualStrings("ok", runs[0].status);
    try std.testing.expectEqualStrings("error", runs[1].status);
    try std.testing.expectEqual(@as(i64, 1000), runs[0].started_at_s);
    try std.testing.expectEqual(@as(i64, 1005), runs[0].finished_at_s);
    try std.testing.expectEqual(@as(?i64, 5000), runs[0].duration_ms);
    try std.testing.expectEqualStrings("hello world", runs[0].output.?);
    try std.testing.expect(runs[1].output == null);
}

test "listRuns respects limit" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const db = try openDbAtPath(":memory:");
    defer closeDb(db);

    try insertRun(db, "job-1", 1000, 1001, "ok", null);
    try insertRun(db, "job-1", 2000, 2001, "ok", null);
    try insertRun(db, "job-1", 3000, 3001, "ok", null);

    const runs = try listRuns(allocator, db, "job-1", 2);
    defer freeRuns(allocator, runs);

    // Should return 2 most recent, oldest first
    try std.testing.expectEqual(@as(usize, 2), runs.len);
    try std.testing.expectEqual(@as(i64, 2000), runs[0].started_at_s);
    try std.testing.expectEqual(@as(i64, 3000), runs[1].started_at_s);
}

test "listRuns filters by job_id" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const db = try openDbAtPath(":memory:");
    defer closeDb(db);

    try insertRun(db, "job-a", 1000, 1001, "ok", null);
    try insertRun(db, "job-b", 2000, 2001, "ok", null);
    try insertRun(db, "job-a", 3000, 3001, "error", null);

    const runs_a = try listRuns(allocator, db, "job-a", 10);
    defer freeRuns(allocator, runs_a);
    try std.testing.expectEqual(@as(usize, 2), runs_a.len);

    const runs_b = try listRuns(allocator, db, "job-b", 10);
    defer freeRuns(allocator, runs_b);
    try std.testing.expectEqual(@as(usize, 1), runs_b.len);
}

test "pruneRuns keeps only N most recent" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const db = try openDbAtPath(":memory:");
    defer closeDb(db);

    try insertRun(db, "job-1", 1000, 1001, "ok", "run1");
    try insertRun(db, "job-1", 2000, 2001, "ok", "run2");
    try insertRun(db, "job-1", 3000, 3001, "ok", "run3");
    try insertRun(db, "job-1", 4000, 4001, "ok", "run4");
    try insertRun(db, "job-1", 5000, 5001, "ok", "run5");

    try pruneRuns(db, "job-1", 3);

    const runs = try listRuns(allocator, db, "job-1", 10);
    defer freeRuns(allocator, runs);

    try std.testing.expectEqual(@as(usize, 3), runs.len);
    // Only most recent 3 remain
    try std.testing.expectEqual(@as(i64, 3000), runs[0].started_at_s);
    try std.testing.expectEqual(@as(i64, 4000), runs[1].started_at_s);
    try std.testing.expectEqual(@as(i64, 5000), runs[2].started_at_s);
}

test "pruneRuns does not affect other jobs" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const db = try openDbAtPath(":memory:");
    defer closeDb(db);

    try insertRun(db, "job-a", 1000, 1001, "ok", null);
    try insertRun(db, "job-a", 2000, 2001, "ok", null);
    try insertRun(db, "job-a", 3000, 3001, "ok", null);
    try insertRun(db, "job-b", 4000, 4001, "ok", null);

    try pruneRuns(db, "job-a", 1);

    const runs_a = try listRuns(allocator, db, "job-a", 10);
    defer freeRuns(allocator, runs_a);
    try std.testing.expectEqual(@as(usize, 1), runs_a.len);
    try std.testing.expectEqual(@as(i64, 3000), runs_a[0].started_at_s);

    // job-b unaffected
    const runs_b = try listRuns(allocator, db, "job-b", 10);
    defer freeRuns(allocator, runs_b);
    try std.testing.expectEqual(@as(usize, 1), runs_b.len);
}

test "listRuns returns empty for unknown job" {
    if (comptime !build_options.enable_sqlite) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const db = try openDbAtPath(":memory:");
    defer closeDb(db);

    const runs = try listRuns(allocator, db, "nonexistent", 10);
    defer freeRuns(allocator, runs);

    try std.testing.expectEqual(@as(usize, 0), runs.len);
}

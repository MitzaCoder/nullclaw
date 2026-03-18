//! REST API handlers for nullclaw gateway.
//!
//! Provides /api/memory, /api/sessions, and /api/cron endpoints, mirroring
//! ZeroClaw's REST API surface. All handlers are pure functions that take
//! inputs and return status + body strings, making them testable without a
//! live HTTP server.

const std = @import("std");
const gateway = @import("gateway.zig");
const memory_mod = @import("memory/root.zig");
const Memory = memory_mod.Memory;
const MemoryCategory = memory_mod.MemoryCategory;
const MemoryEntry = memory_mod.MemoryEntry;
const SessionStore = memory_mod.SessionStore;
const SessionInfo = memory_mod.SessionInfo;
const DetailedMessageEntry = memory_mod.DetailedMessageEntry;
const build_options = @import("build_options");
const cron_mod = @import("cron.zig");
const CronScheduler = cron_mod.CronScheduler;
const CronJob = cron_mod.CronJob;
const cron_runs_db = @import("cron_runs_db.zig");

/// Result returned by API handlers.
pub const ApiResult = struct {
    status: []const u8,
    body: []const u8,
};

// ── Memory API ─────────────────────────────────────────────────────

/// GET /api/memory — list or search memory entries.
///
/// Query parameters:
///   - query: if present, triggers semantic search (recall). If absent, lists entries.
///   - category: filter by category (core, daily, conversation, or custom). List mode only.
///   - limit: max entries to return (default 50, max 100).
pub fn handleMemoryList(
    allocator: std.mem.Allocator,
    mem: ?Memory,
    query_string: ?[]const u8,
) ApiResult {
    const m = mem orelse return .{
        .status = "503 Service Unavailable",
        .body = "{\"error\":\"memory backend not configured\"}",
    };

    const params = QueryParams.parse(query_string);
    const limit_raw = params.getInt("limit") orelse 50;
    const limit: usize = if (limit_raw > 0 and limit_raw <= 100) @intCast(limit_raw) else 50;

    const category_opt: ?MemoryCategory = if (params.get("category")) |cat|
        if (cat.len > 0) MemoryCategory.fromString(cat) else null
    else
        null;

    if (params.get("query")) |q| {
        if (q.len > 0) {
            return handleMemorySearch(allocator, m, q, limit, category_opt);
        }
    }

    const entries = m.list(allocator, category_opt, null) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to list memories\"}" };
    };
    defer memory_mod.freeEntries(allocator, entries);

    return formatMemoryEntriesJson(allocator, entries, limit);
}

fn handleMemorySearch(allocator: std.mem.Allocator, mem: Memory, query: []const u8, limit: usize, category_filter: ?MemoryCategory) ApiResult {
    // Fetch extra results when filtering by category, since recall
    // doesn't support category natively and we filter after the fact.
    const fetch_limit: usize = if (category_filter != null) limit * 3 else limit;
    const entries = mem.recall(allocator, query, fetch_limit, null) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to search memories\"}" };
    };
    defer memory_mod.freeEntries(allocator, entries);

    if (category_filter) |cat| {
        var filtered: std.ArrayListUnmanaged(MemoryEntry) = .empty;
        defer filtered.deinit(allocator);
        for (entries) |entry| {
            if (entry.category.eql(cat)) {
                filtered.append(allocator, entry) catch return oomResult();
            }
        }
        return formatMemoryEntriesJson(allocator, filtered.items, limit);
    }

    return formatMemoryEntriesJson(allocator, entries, limit);
}

fn formatMemoryEntriesJson(allocator: std.mem.Allocator, entries: []const MemoryEntry, limit: usize) ApiResult {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    const w = buf.writer(allocator);

    w.writeAll("{\"entries\":[") catch return oomResult();

    var written: usize = 0;
    for (entries) |entry| {
        if (memory_mod.isInternalMemoryEntryKeyOrContent(entry.key, entry.content)) continue;
        if (written >= limit) break;
        if (written > 0) w.writeAll(",") catch return oomResult();
        w.writeAll("{\"key\":") catch return oomResult();
        writeJsonString(w, entry.key) catch return oomResult();
        w.writeAll(",\"content\":") catch return oomResult();
        writeJsonString(w, entry.content) catch return oomResult();
        w.writeAll(",\"category\":") catch return oomResult();
        writeJsonString(w, entry.category.toString()) catch return oomResult();
        w.writeAll(",\"timestamp\":") catch return oomResult();
        writeJsonString(w, entry.timestamp) catch return oomResult();
        w.writeAll("}") catch return oomResult();
        written += 1;
    }

    w.print("],\"count\":{d}}}", .{written}) catch return oomResult();

    return .{ .status = "200 OK", .body = buf.toOwnedSlice(allocator) catch return oomResult() };
}

/// POST /api/memory — store a new memory entry.
///
/// Request body (JSON):
///   - key: string (required)
///   - content: string (required)
///   - category: string (optional, default "core")
pub fn handleMemoryStore(
    allocator: std.mem.Allocator,
    mem: ?Memory,
    body: ?[]const u8,
) ApiResult {
    _ = allocator; // kept for API consistency; needed if error formatting is added later
    const m = mem orelse return .{
        .status = "503 Service Unavailable",
        .body = "{\"error\":\"memory backend not configured\"}",
    };

    const b = body orelse return .{
        .status = "400 Bad Request",
        .body = "{\"error\":\"empty body\"}",
    };

    const key = gateway.jsonStringField(b, "key") orelse return .{
        .status = "400 Bad Request",
        .body = "{\"error\":\"missing 'key' field\"}",
    };
    const content = gateway.jsonStringField(b, "content") orelse return .{
        .status = "400 Bad Request",
        .body = "{\"error\":\"missing 'content' field\"}",
    };

    const category_str = gateway.jsonStringField(b, "category") orelse "core";
    const category = MemoryCategory.fromString(category_str);

    m.store(key, content, category, null) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to store memory\"}" };
    };

    return .{ .status = "200 OK", .body = "{\"ok\":true}" };
}

/// DELETE /api/memory/:key — delete a memory entry by key.
pub fn handleMemoryDelete(
    allocator: std.mem.Allocator,
    mem: ?Memory,
    key: []const u8,
) ApiResult {
    _ = allocator; // kept for API consistency; needed if error formatting is added later
    const m = mem orelse return .{
        .status = "503 Service Unavailable",
        .body = "{\"error\":\"memory backend not configured\"}",
    };

    const deleted = m.forget(key) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to delete memory\"}" };
    };

    if (deleted) {
        return .{ .status = "200 OK", .body = "{\"deleted\":true}" };
    } else {
        return .{ .status = "200 OK", .body = "{\"deleted\":false}" };
    }
}

// ── Sessions API ───────────────────────────────────────────────────

/// GET /api/sessions — list sessions with pagination.
///
/// Query parameters:
///   - limit: max sessions to return (default 20, max 100)
///   - offset: pagination offset (default 0)
pub fn handleSessionsList(
    allocator: std.mem.Allocator,
    session_store: ?SessionStore,
    query_string: ?[]const u8,
) ApiResult {
    const store = session_store orelse return .{
        .status = "503 Service Unavailable",
        .body = "{\"error\":\"session store not available\"}",
    };

    const params = QueryParams.parse(query_string);
    const limit_raw = params.getInt("limit") orelse 20;
    const limit: usize = if (limit_raw > 0 and limit_raw <= 100) @intCast(limit_raw) else 20;
    const offset_raw = params.getInt("offset") orelse 0;
    const offset: usize = if (offset_raw >= 0) @intCast(offset_raw) else 0;

    const total = store.countSessions() catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to count sessions\"}" };
    };

    const sessions = store.listSessions(allocator, limit, offset) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to list sessions\"}" };
    };
    defer memory_mod.freeSessionInfos(allocator, sessions);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    const w = buf.writer(allocator);

    w.print("{{\"sessions\":[", .{}) catch return oomResult();

    for (sessions, 0..) |session, i| {
        if (i > 0) w.writeAll(",") catch return oomResult();
        w.writeAll("{\"session_id\":") catch return oomResult();
        writeJsonString(w, session.session_id) catch return oomResult();
        w.print(",\"message_count\":{d},\"first_message_at\":", .{session.message_count}) catch return oomResult();
        writeJsonString(w, session.first_message_at) catch return oomResult();
        w.writeAll(",\"last_message_at\":") catch return oomResult();
        writeJsonString(w, session.last_message_at) catch return oomResult();
        w.writeAll("}") catch return oomResult();
    }

    w.print("],\"total\":{d},\"limit\":{d},\"offset\":{d}}}", .{ total, limit, offset }) catch return oomResult();

    return .{ .status = "200 OK", .body = buf.toOwnedSlice(allocator) catch return oomResult() };
}

/// GET /api/sessions/:id/messages — list messages for a session.
///
/// Query parameters:
///   - limit: max messages to return (default 50, max 200)
///   - offset: pagination offset (default 0)
pub fn handleSessionMessages(
    allocator: std.mem.Allocator,
    session_store: ?SessionStore,
    session_id: []const u8,
    query_string: ?[]const u8,
) ApiResult {
    const store = session_store orelse return .{
        .status = "503 Service Unavailable",
        .body = "{\"error\":\"session store not available\"}",
    };

    const params = QueryParams.parse(query_string);
    const limit_raw = params.getInt("limit") orelse 50;
    const limit: usize = if (limit_raw > 0 and limit_raw <= 200) @intCast(limit_raw) else 50;
    const offset_raw = params.getInt("offset") orelse 0;
    const offset: usize = if (offset_raw >= 0) @intCast(offset_raw) else 0;

    const total = store.countDetailedMessages(session_id) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to count messages\"}" };
    };

    const messages = store.loadMessagesDetailed(allocator, session_id, limit, offset) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to load messages\"}" };
    };
    defer memory_mod.freeDetailedMessages(allocator, messages);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    const w = buf.writer(allocator);

    w.print("{{\"messages\":[", .{}) catch return oomResult();

    for (messages, 0..) |msg, i| {
        if (i > 0) w.writeAll(",") catch return oomResult();
        w.writeAll("{\"role\":") catch return oomResult();
        writeJsonString(w, msg.role) catch return oomResult();
        w.writeAll(",\"content\":") catch return oomResult();
        writeJsonString(w, msg.content) catch return oomResult();
        w.writeAll(",\"created_at\":") catch return oomResult();
        writeJsonString(w, msg.created_at) catch return oomResult();
        w.writeAll("}") catch return oomResult();
    }

    w.print("],\"total\":{d},\"limit\":{d},\"offset\":{d}}}", .{ total, limit, offset }) catch return oomResult();

    return .{ .status = "200 OK", .body = buf.toOwnedSlice(allocator) catch return oomResult() };
}

// ── Cron API ───────────────────────────────────────────────────────

/// GET /api/cron — list all scheduled cron jobs.
///
/// Query parameters:
///   - limit: max jobs to return (default 50, max 100)
///   - status: filter by status ("enabled", "paused") — optional
pub fn handleCronList(
    allocator: std.mem.Allocator,
    query_string: ?[]const u8,
) ApiResult {
    var scheduler = loadSchedulerForApi(allocator) orelse return .{
        .status = "200 OK",
        .body = "{\"jobs\":[],\"count\":0}",
    };
    defer scheduler.deinit();

    const params = QueryParams.parse(query_string);
    const limit_raw = params.getInt("limit") orelse 50;
    const limit: usize = if (limit_raw > 0 and limit_raw <= 100) @intCast(limit_raw) else 50;
    const status_filter = params.get("status");

    const jobs = scheduler.listJobs();

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    const w = buf.writer(allocator);

    w.writeAll("{\"jobs\":[") catch return oomResult();

    var written: usize = 0;
    for (jobs) |job| {
        if (written >= limit) break;

        // Apply status filter
        if (status_filter) |sf| {
            const is_paused = job.paused or !job.enabled;
            if (std.mem.eql(u8, sf, "enabled") and is_paused) continue;
            if (std.mem.eql(u8, sf, "paused") and !is_paused) continue;
        }

        if (written > 0) w.writeAll(",") catch return oomResult();
        formatCronJobJson(w, job) catch return oomResult();
        written += 1;
    }

    w.print("],\"count\":{d}}}", .{written}) catch return oomResult();

    return .{ .status = "200 OK", .body = buf.toOwnedSlice(allocator) catch return oomResult() };
}

/// GET /api/cron/:id — get a single cron job by ID.
pub fn handleCronGet(
    allocator: std.mem.Allocator,
    id: []const u8,
) ApiResult {
    var scheduler = loadSchedulerForApi(allocator) orelse return .{
        .status = "404 Not Found",
        .body = "{\"error\":\"job not found\"}",
    };
    defer scheduler.deinit();

    const job = scheduler.getJob(id) orelse return .{
        .status = "404 Not Found",
        .body = "{\"error\":\"job not found\"}",
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    const w = buf.writer(allocator);

    formatCronJobJson(w, job.*) catch return oomResult();

    return .{ .status = "200 OK", .body = buf.toOwnedSlice(allocator) catch return oomResult() };
}

/// GET /api/cron/:id/runs — list recent runs for a cron job.
///
/// Query parameters:
///   - limit: max runs to return (default 20, max 100)
pub fn handleCronRuns(
    allocator: std.mem.Allocator,
    id: []const u8,
    query_string: ?[]const u8,
) ApiResult {
    // Verify the job exists by loading the scheduler (jobs only).
    var scheduler = loadSchedulerForApi(allocator) orelse return .{
        .status = "404 Not Found",
        .body = "{\"error\":\"job not found\"}",
    };
    defer scheduler.deinit();

    _ = scheduler.getJob(id) orelse return .{
        .status = "404 Not Found",
        .body = "{\"error\":\"job not found\"}",
    };

    const params = QueryParams.parse(query_string);
    const limit_raw = params.getInt("limit") orelse 20;
    const limit: usize = if (limit_raw > 0 and limit_raw <= 100) @intCast(limit_raw) else 20;

    // Read runs from SQLite database (shared with the daemon).
    if (comptime !build_options.enable_sqlite) {
        return .{ .status = "200 OK", .body = "{\"runs\":[],\"count\":0}" };
    }

    const db = cron_runs_db.openDb(allocator) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to open runs database\"}" };
    };
    defer cron_runs_db.closeDb(db);

    const runs = cron_runs_db.listRuns(allocator, db, id, limit) catch {
        return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"failed to list runs\"}" };
    };
    defer cron_runs_db.freeRuns(allocator, runs);

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(allocator);
    const w = buf.writer(allocator);

    w.writeAll("{\"runs\":[") catch return oomResult();

    for (runs, 0..) |run, i| {
        if (i > 0) w.writeAll(",") catch return oomResult();
        w.print("{{\"id\":{d},\"job_id\":", .{run.id}) catch return oomResult();
        writeJsonString(w, run.job_id) catch return oomResult();
        w.print(",\"started_at\":{d},\"finished_at\":{d},\"status\":", .{ run.started_at_s, run.finished_at_s }) catch return oomResult();
        writeJsonString(w, run.status) catch return oomResult();
        if (run.output) |output| {
            w.writeAll(",\"output\":") catch return oomResult();
            writeJsonString(w, output) catch return oomResult();
        } else {
            w.writeAll(",\"output\":null") catch return oomResult();
        }
        if (run.duration_ms) |dur| {
            w.print(",\"duration_ms\":{d}}}", .{dur}) catch return oomResult();
        } else {
            w.writeAll(",\"duration_ms\":null}") catch return oomResult();
        }
    }

    w.print("],\"count\":{d}}}", .{runs.len}) catch return oomResult();

    return .{ .status = "200 OK", .body = buf.toOwnedSlice(allocator) catch return oomResult() };
}

fn formatCronJobJson(w: anytype, job: CronJob) !void {
    try w.writeAll("{\"id\":");
    try writeJsonString(w, job.id);
    try w.writeAll(",\"expression\":");
    try writeJsonString(w, job.expression);
    try w.writeAll(",\"command\":");
    try writeJsonString(w, job.command);
    try w.print(",\"next_run\":{d}", .{job.next_run_secs});
    if (job.last_run_secs) |lr| {
        try w.print(",\"last_run\":{d}", .{lr});
    } else {
        try w.writeAll(",\"last_run\":null");
    }
    if (job.last_status) |ls| {
        try w.writeAll(",\"last_status\":");
        try writeJsonString(w, ls);
    } else {
        try w.writeAll(",\"last_status\":null");
    }
    try w.print(",\"enabled\":{s}", .{if (job.enabled and !job.paused) "true" else "false"});
    try w.print(",\"one_shot\":{s}", .{if (job.one_shot) "true" else "false"});
    try w.writeAll(",\"type\":");
    try writeJsonString(w, job.job_type.asStr());
    try w.writeAll(",\"session_target\":");
    try writeJsonString(w, job.session_target.asStr());
    if (job.name) |name| {
        try w.writeAll(",\"name\":");
        try writeJsonString(w, name);
    } else {
        try w.writeAll(",\"name\":null");
    }
    if (job.prompt) |prompt| {
        try w.writeAll(",\"prompt\":");
        try writeJsonString(w, prompt);
    } else {
        try w.writeAll(",\"prompt\":null");
    }
    if (job.model) |model| {
        try w.writeAll(",\"model\":");
        try writeJsonString(w, model);
    } else {
        try w.writeAll(",\"model\":null");
    }
    try w.print(",\"created_at\":{d}", .{job.created_at_s});
    if (job.last_output) |lo| {
        try w.writeAll(",\"last_output\":");
        try writeJsonString(w, lo);
    } else {
        try w.writeAll(",\"last_output\":null");
    }
    try w.writeByte('}');
}

/// Load the CronScheduler from persisted state, returning null on failure.
fn loadSchedulerForApi(allocator: std.mem.Allocator) ?CronScheduler {
    var scheduler = CronScheduler.init(allocator, 1024, true);
    cron_mod.loadJobs(&scheduler) catch return null;
    return scheduler;
}

// ── Helpers ────────────────────────────────────────────────────────

fn oomResult() ApiResult {
    return .{ .status = "500 Internal Server Error", .body = "{\"error\":\"out of memory\"}" };
}

/// Write a JSON-escaped string (with quotes) to a writer.
fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => {
                if (c < 0x20) {
                    try writer.print("\\u{x:0>4}", .{c});
                } else {
                    try writer.writeByte(c);
                }
            },
        }
    }
    try writer.writeByte('"');
}

/// Minimal query string parser.
pub const QueryParams = struct {
    raw: ?[]const u8,

    pub fn parse(query_string: ?[]const u8) QueryParams {
        return .{ .raw = query_string };
    }

    pub fn get(self: QueryParams, key: []const u8) ?[]const u8 {
        const qs = self.raw orelse return null;
        var iter = std.mem.splitScalar(u8, qs, '&');
        while (iter.next()) |pair| {
            if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                if (std.mem.eql(u8, pair[0..eq], key)) {
                    return pair[eq + 1 ..];
                }
            }
        }
        return null;
    }

    pub fn getInt(self: QueryParams, key: []const u8) ?i64 {
        const val = self.get(key) orelse return null;
        return std.fmt.parseInt(i64, val, 10) catch null;
    }
};

// ── Tests ──────────────────────────────────────────────────────────

test "QueryParams parses single param" {
    const params = QueryParams.parse("category=core");
    try std.testing.expectEqualStrings("core", params.get("category").?);
}

test "QueryParams parses multiple params" {
    const params = QueryParams.parse("query=hello&limit=10");
    try std.testing.expectEqualStrings("hello", params.get("query").?);
    try std.testing.expectEqual(@as(i64, 10), params.getInt("limit").?);
}

test "QueryParams returns null for missing key" {
    const params = QueryParams.parse("query=hello");
    try std.testing.expect(params.get("missing") == null);
}

test "QueryParams handles null query string" {
    const params = QueryParams.parse(null);
    try std.testing.expect(params.get("anything") == null);
}

test "handleMemoryList returns 503 when memory not configured" {
    const result = handleMemoryList(std.testing.allocator, null, null);
    try std.testing.expectEqualStrings("503 Service Unavailable", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "not configured") != null);
}

test "handleMemoryList returns entries from memory backend" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("user_lang", "English", .core, null);
    try mem.store("fav_color", "blue", .daily, null);

    const result = handleMemoryList(std.testing.allocator, mem, null);
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "user_lang") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "fav_color") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"count\":2") != null);
}

test "handleMemoryList filters internal entries" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("user_lang", "English", .core, null);
    try mem.store("autosave_user_1", "internal", .conversation, null);
    try mem.store("__bootstrap.prompt.SOUL.md", "soul", .core, null);

    const result = handleMemoryList(std.testing.allocator, mem, null);
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "user_lang") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "autosave_user_1") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "__bootstrap") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"count\":1") != null);
}

test "handleMemoryList filters by category" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("user_lang", "English", .core, null);
    try mem.store("fav_color", "blue", .daily, null);

    const result = handleMemoryList(std.testing.allocator, mem, "category=core");
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "user_lang") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "fav_color") == null);
}

test "handleMemoryList with query triggers search" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("user_lang", "English is my language", .core, null);
    try mem.store("fav_color", "blue", .daily, null);

    const result = handleMemoryList(std.testing.allocator, mem, "query=English");
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "user_lang") != null);
}

test "handleMemoryList with query and category filters both" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("user_lang", "English is my language", .core, null);
    try mem.store("daily_lang", "Practiced English today", .daily, null);

    const result = handleMemoryList(std.testing.allocator, mem, "query=English&category=core");
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "user_lang") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "daily_lang") == null);
}

test "handleMemoryStore returns 503 when memory not configured" {
    const result = handleMemoryStore(std.testing.allocator, null, null);
    try std.testing.expectEqualStrings("503 Service Unavailable", result.status);
}

test "handleMemoryStore returns 400 for missing body" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    const result = handleMemoryStore(std.testing.allocator, mem, null);
    try std.testing.expectEqualStrings("400 Bad Request", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "empty body") != null);
}

test "handleMemoryStore returns 400 for missing key" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    const result = handleMemoryStore(std.testing.allocator, mem, "{\"content\":\"hello\"}");
    try std.testing.expectEqualStrings("400 Bad Request", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "key") != null);
}

test "handleMemoryStore stores entry successfully" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    const result = handleMemoryStore(std.testing.allocator, mem, "{\"key\":\"test_key\",\"content\":\"test_val\"}");
    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "true") != null);

    // Verify it was actually stored
    const entry = (try mem.get(std.testing.allocator, "test_key")).?;
    defer entry.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("test_val", entry.content);
}

test "handleMemoryStore with custom category" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    const result = handleMemoryStore(std.testing.allocator, mem, "{\"key\":\"k1\",\"content\":\"v1\",\"category\":\"daily\"}");
    try std.testing.expectEqualStrings("200 OK", result.status);

    const entry = (try mem.get(std.testing.allocator, "k1")).?;
    defer entry.deinit(std.testing.allocator);
    try std.testing.expect(entry.category.eql(.daily));
}

test "handleMemoryDelete returns 503 when memory not configured" {
    const result = handleMemoryDelete(std.testing.allocator, null, "any");
    try std.testing.expectEqualStrings("503 Service Unavailable", result.status);
}

test "handleMemoryDelete removes existing entry" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("to_delete", "data", .core, null);
    const result = handleMemoryDelete(std.testing.allocator, mem, "to_delete");
    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"deleted\":true") != null);

    // Verify it's gone
    const entry = try mem.get(std.testing.allocator, "to_delete");
    try std.testing.expect(entry == null);
}

test "handleMemoryDelete returns false for non-existent key" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    const result = handleMemoryDelete(std.testing.allocator, mem, "nonexistent");
    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"deleted\":false") != null);
}

test "handleSessionsList returns 503 when session store not available" {
    const result = handleSessionsList(std.testing.allocator, null, null);
    try std.testing.expectEqualStrings("503 Service Unavailable", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "not available") != null);
}

test "handleSessionsList returns sessions from store" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const store = sqlite_mem.sessionStore();

    // Store messages to create sessions
    try store.saveMessage("session_1", "user", "hello");
    try store.saveMessage("session_1", "assistant", "hi there");
    try store.saveMessage("session_2", "user", "goodbye");

    const result = handleSessionsList(std.testing.allocator, store, null);
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "session_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "session_2") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"total\":2") != null);
}

test "handleSessionMessages returns 503 when session store not available" {
    const result = handleSessionMessages(std.testing.allocator, null, "any_session", null);
    try std.testing.expectEqualStrings("503 Service Unavailable", result.status);
}

test "handleSessionMessages returns messages for a session" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const store = sqlite_mem.sessionStore();

    try store.saveMessage("sess_1", "user", "hello");
    try store.saveMessage("sess_1", "assistant", "hi there");

    const result = handleSessionMessages(std.testing.allocator, store, "sess_1", null);
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"role\":\"user\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"role\":\"assistant\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "hello") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "hi there") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"total\":2") != null);
}

test "handleSessionMessages with pagination" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const store = sqlite_mem.sessionStore();

    try store.saveMessage("sess_pg", "user", "msg1");
    try store.saveMessage("sess_pg", "assistant", "msg2");
    try store.saveMessage("sess_pg", "user", "msg3");

    const result = handleSessionMessages(std.testing.allocator, store, "sess_pg", "limit=1&offset=0");
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"total\":3") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"limit\":1") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"offset\":0") != null);
}

test "handleMemoryList respects limit parameter" {
    var sqlite_mem = try memory_mod.SqliteMemory.init(std.testing.allocator, ":memory:");
    defer sqlite_mem.deinit();
    const mem = sqlite_mem.memory();

    try mem.store("k1", "v1", .core, null);
    try mem.store("k2", "v2", .core, null);
    try mem.store("k3", "v3", .core, null);

    const result = handleMemoryList(std.testing.allocator, mem, "limit=2");
    defer std.testing.allocator.free(result.body);

    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"count\":2") != null);
}

test "writeJsonString escapes special characters" {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const w = buf.writer(std.testing.allocator);

    try writeJsonString(w, "hello \"world\"\nnewline");
    try std.testing.expectEqualStrings("\"hello \\\"world\\\"\\nnewline\"", buf.items);
}

// ── Cron API Tests ─────────────────────────────────────────────────

test "handleCronList returns empty list when no cron.json exists" {
    const result = handleCronList(std.testing.allocator, null);
    // Should return 200 with empty jobs array (loadScheduler returns null or empty)
    try std.testing.expectEqualStrings("200 OK", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "\"jobs\":[") != null);
}

test "handleCronGet returns 404 for nonexistent job" {
    const result = handleCronGet(std.testing.allocator, "nonexistent");
    try std.testing.expectEqualStrings("404 Not Found", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "not found") != null);
}

test "handleCronRuns returns 404 for nonexistent job" {
    const result = handleCronRuns(std.testing.allocator, "nonexistent", null);
    try std.testing.expectEqualStrings("404 Not Found", result.status);
    try std.testing.expect(std.mem.indexOf(u8, result.body, "not found") != null);
}

test "formatCronJobJson produces valid JSON fields" {
    const job = CronJob{
        .id = "test-id",
        .expression = "*/5 * * * *",
        .command = "echo hello",
        .next_run_secs = 1700000000,
        .enabled = true,
        .paused = false,
        .job_type = .shell,
        .session_target = .isolated,
        .created_at_s = 1699999000,
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const w = buf.writer(std.testing.allocator);
    try formatCronJobJson(w, job);

    const output = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, output, "\"id\":\"test-id\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"expression\":\"*/5 * * * *\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"command\":\"echo hello\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"enabled\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"type\":\"shell\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"last_run\":null") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"last_status\":null") != null);
}

test "formatCronJobJson includes optional fields when set" {
    const job = CronJob{
        .id = "agent-job",
        .expression = "0 9 * * *",
        .command = "summarize news",
        .next_run_secs = 1700000000,
        .last_run_secs = 1699990000,
        .last_status = "ok",
        .enabled = true,
        .paused = false,
        .job_type = .agent,
        .session_target = .main,
        .name = "Daily Summary",
        .prompt = "Summarize today's news",
        .model = "gpt-4",
        .created_at_s = 1699900000,
        .last_output = "All good",
    };

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    const w = buf.writer(std.testing.allocator);
    try formatCronJobJson(w, job);

    const output = buf.items;
    try std.testing.expect(std.mem.indexOf(u8, output, "\"type\":\"agent\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"session_target\":\"main\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"name\":\"Daily Summary\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"prompt\":\"Summarize today") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"model\":\"gpt-4\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"last_output\":\"All good\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"last_run\":1699990000") != null);
    try std.testing.expect(std.mem.indexOf(u8, output, "\"last_status\":\"ok\"") != null);
}

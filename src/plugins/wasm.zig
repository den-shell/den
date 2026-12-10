//! Minimal WebAssembly plugin host.
//!
//! Den can load `.wasm` plugin modules and call their exported functions. This
//! is a from-scratch, dependency-free interpreter covering the core integer
//! instruction set, structured control flow (block/loop/if/br/br_if/return),
//! function calls, and linear-memory load/store — enough to run real compute
//! and string-processing plugins.
//!
//! Supported value types: i32, i64. Float types are parsed but not executed.
//! The interpreter is a tree-walking stack machine; control flow uses a signal
//! returned up the recursion so `br`/`return` stay correct without a manual
//! label stack.

const std = @import("std");

pub const Error = error{
    BadMagic,
    UnsupportedVersion,
    Truncated,
    Malformed,
    Unsupported,
    Trap,
    StackUnderflow,
    OutOfMemory,
    ExportNotFound,
    TypeMismatch,
    ResourceLimit,
};

pub const MAX_MEM_PAGES: u32 = 256; // 16 MiB
pub const MAX_TYPES: u32 = 4096;
pub const MAX_FUNCS: u32 = 4096;
pub const MAX_LOCALS: u32 = 4096;
pub const MAX_EXPORTS: u32 = 4096;
pub const MAX_GLOBALS: u32 = 1024;
pub const MAX_DATA_SEGMENTS: u32 = 1024;
pub const MAX_CALL_DEPTH: u32 = 128;
pub const MAX_BLOCK_DEPTH: u32 = 256;
pub const MAX_STACK_DEPTH: usize = 4096;
pub const DEFAULT_FUEL: u64 = 10_000_000;

pub const Global = struct {
    val_type: ValType,
    mutable: bool,
    init_value: i64,
};

pub const DataSegment = struct {
    offset: u32,
    bytes: []const u8,
};

pub const ValType = enum(u8) { i32 = 0x7f, i64 = 0x7e, f32 = 0x7d, f64 = 0x7c, other = 0 };

pub const FuncType = struct {
    params: []ValType,
    results: []ValType,
};

pub const Func = struct {
    type_index: u32,
    locals: []ValType, // expanded local declarations (not counting params)
    code: []const u8, // instruction bytes (without the size prefix)
};

pub const ExportKind = enum(u8) { func = 0, table = 1, mem = 2, global = 3, other = 0xff };

pub const Export = struct {
    name: []const u8,
    kind: ExportKind,
    index: u32,
};

// ---------------------------------------------------------------------------
// LEB128 reader over a byte slice.
// ---------------------------------------------------------------------------

const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn byte(self: *Reader) !u8 {
        if (self.pos >= self.bytes.len) return Error.Truncated;
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    fn bytesN(self: *Reader, n: usize) ![]const u8 {
        if (n > self.bytes.len - self.pos) return Error.Truncated;
        const s = self.bytes[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn uleb(self: *Reader) !u64 {
        var result: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            const b = try self.byte();
            if (shift >= 64) return Error.Malformed;
            if (shift == 63 and (b & 0x7e) != 0) return Error.Malformed;
            result |= @as(u64, b & 0x7f) << @intCast(shift);
            if (b & 0x80 == 0) break;
            shift += 7;
        }
        return result;
    }

    fn uleb32(self: *Reader) !u32 {
        const v = try self.uleb();
        if (v > std.math.maxInt(u32)) return Error.Malformed;
        return @intCast(v);
    }

    fn sleb(self: *Reader, comptime T: type) !T {
        const bits = @typeInfo(T).int.bits;
        var result: i64 = 0;
        var shift: u7 = 0;
        var b: u8 = 0;
        while (true) {
            b = try self.byte();
            if (shift >= 64) return Error.Malformed;
            const masked: u64 = @as(u64, b & 0x7f) << @intCast(shift);
            result |= @bitCast(masked);
            shift += 7;
            if (b & 0x80 == 0) break;
            if (shift > bits + 6) return Error.Malformed;
        }
        if (shift < 64 and (b & 0x40) != 0) {
            result |= @as(i64, -1) << @intCast(shift);
        }
        return @truncate(result);
    }
};

// ---------------------------------------------------------------------------
// Module
// ---------------------------------------------------------------------------

pub const Module = struct {
    allocator: std.mem.Allocator,
    types: []FuncType = &.{},
    funcs: []Func = &.{},
    exports: []Export = &.{},
    globals: []Global = &.{},
    data_segments: []DataSegment = &.{},
    mem_min_pages: u32 = 0,
    num_imported_funcs: u32 = 0,

    pub fn deinit(self: *Module) void {
        const a = self.allocator;
        for (self.types) |t| {
            a.free(t.params);
            a.free(t.results);
        }
        a.free(self.types);
        for (self.funcs) |f| a.free(f.locals);
        a.free(self.funcs);
        for (self.exports) |e| a.free(e.name);
        a.free(self.exports);
        a.free(self.globals);
        for (self.data_segments) |seg| a.free(seg.bytes);
        a.free(self.data_segments);
    }

    /// Parse a WebAssembly binary module.
    pub fn parse(allocator: std.mem.Allocator, wasm: []const u8) !Module {
        var r = Reader{ .bytes = wasm };
        const magic = try r.bytesN(4);
        if (!std.mem.eql(u8, magic, "\x00asm")) return Error.BadMagic;
        const version = try r.bytesN(4);
        if (!std.mem.eql(u8, version, "\x01\x00\x00\x00")) return Error.UnsupportedVersion;

        var module = Module{ .allocator = allocator };
        errdefer module.deinit();

        var seen_sections: u16 = 0;
        var has_code_section = false;

        while (r.pos < wasm.len) {
            const section_id = try r.byte();
            const section_len = try r.uleb32();
            const section_bytes = try r.bytesN(section_len);

            if (section_id != 0 and section_id < 16) {
                const bit: u16 = @as(u16, 1) << @intCast(section_id);
                if (seen_sections & bit != 0) return Error.Malformed;
                seen_sections |= bit;
            }

            switch (section_id) {
                1 => try module.parseTypes(section_bytes),
                2 => try module.parseImports(section_bytes),
                3 => try module.parseFunctions(section_bytes),
                5 => try module.parseMemory(section_bytes),
                6 => try module.parseGlobals(section_bytes),
                7 => try module.parseExports(section_bytes),
                10 => {
                    try module.parseCode(section_bytes);
                    has_code_section = true;
                },
                11 => try module.parseData(section_bytes),
                else => {}, // skip custom/table/element/start sections
            }
        }

        if (module.funcs.len > 0 and !has_code_section) return Error.Malformed;
        for (module.funcs) |f| {
            if (f.type_index >= module.types.len) return Error.Malformed;
        }
        return module;
    }

    fn parseTypes(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count > MAX_TYPES) return Error.ResourceLimit;
        var list = try self.allocator.alloc(FuncType, count);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |t| {
                self.allocator.free(t.params);
                self.allocator.free(t.results);
            }
            self.allocator.free(list);
        }
        for (0..count) |i| {
            const form = try r.byte();
            if (form != 0x60) return Error.Malformed; // func type
            const np = try r.uleb32();
            if (np > MAX_LOCALS) return Error.ResourceLimit;
            var params = try self.allocator.alloc(ValType, np);
            errdefer self.allocator.free(params);
            for (0..np) |k| params[k] = valType(try r.byte());
            const nr = try r.uleb32();
            if (nr > MAX_LOCALS) return Error.ResourceLimit;
            var results = try self.allocator.alloc(ValType, nr);
            errdefer self.allocator.free(results);
            for (0..nr) |k| results[k] = valType(try r.byte());
            list[i] = .{ .params = params, .results = results };
            filled += 1;
        }
        self.types = list;
    }

    fn parseImports(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count > MAX_FUNCS) return Error.ResourceLimit;
        var imported_funcs: u32 = 0;
        for (0..count) |_| {
            const mod_len = try r.uleb32();
            _ = try r.bytesN(mod_len);
            const name_len = try r.uleb32();
            _ = try r.bytesN(name_len);
            const kind = try r.byte();
            switch (kind) {
                0 => {
                    _ = try r.uleb32(); // type index
                    imported_funcs += 1;
                },
                1 => { // table: elemtype + limits
                    _ = try r.byte();
                    try skipLimits(&r);
                },
                2 => try skipLimits(&r), // memory
                3 => {
                    _ = try r.byte(); // valtype
                    _ = try r.byte(); // mutability
                },
                else => return Error.Malformed,
            }
        }
        self.num_imported_funcs = imported_funcs;
    }

    fn parseFunctions(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count > MAX_FUNCS) return Error.ResourceLimit;
        var list = try self.allocator.alloc(Func, count);
        errdefer self.allocator.free(list);
        for (0..count) |i| {
            const type_idx = try r.uleb32();
            if (type_idx >= self.types.len) return Error.Malformed;
            list[i] = .{ .type_index = type_idx, .locals = &.{}, .code = &.{} };
        }
        self.funcs = list;
    }

    fn parseMemory(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count == 0) return;
        const flags = try r.byte();
        const min_pages = try r.uleb32();
        if (min_pages > MAX_MEM_PAGES) return Error.ResourceLimit;
        self.mem_min_pages = min_pages;
        if (flags & 1 != 0) _ = try r.uleb32(); // max
    }

    fn parseGlobals(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count > MAX_GLOBALS) return Error.ResourceLimit;
        var list = try self.allocator.alloc(Global, count);
        errdefer self.allocator.free(list);
        for (0..count) |i| {
            const vt = valType(try r.byte());
            const mut_byte = try r.byte();
            if (mut_byte != 0 and mut_byte != 1) return Error.Malformed;
            const init_val = try evalConstExpr(&r);
            list[i] = .{
                .val_type = vt,
                .mutable = mut_byte == 1,
                .init_value = init_val,
            };
        }
        self.globals = list;
    }

    fn parseExports(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count > MAX_EXPORTS) return Error.ResourceLimit;
        var list = try self.allocator.alloc(Export, count);
        var filled: usize = 0;
        errdefer {
            for (list[0..filled]) |e| self.allocator.free(e.name);
            self.allocator.free(list);
        }
        for (0..count) |i| {
            const name_len = try r.uleb32();
            const name = try self.allocator.dupe(u8, try r.bytesN(name_len));
            errdefer self.allocator.free(name);
            const kind: ExportKind = switch (try r.byte()) {
                0 => .func,
                1 => .table,
                2 => .mem,
                3 => .global,
                else => .other,
            };
            const index = try r.uleb32();
            list[i] = .{ .name = name, .kind = kind, .index = index };
            filled += 1;
        }
        self.exports = list;
    }

    fn parseCode(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count != self.funcs.len) return Error.Malformed;
        for (0..count) |i| {
            const body_len = try r.uleb32();
            const body = try r.bytesN(body_len);
            var br = Reader{ .bytes = body };
            const local_decls = try br.uleb32();
            var locals: std.ArrayList(ValType) = .empty;
            errdefer locals.deinit(self.allocator);
            for (0..local_decls) |_| {
                const n = try br.uleb32();
                const t = valType(try br.byte());
                if (locals.items.len + @as(usize, n) > MAX_LOCALS) return Error.ResourceLimit;
                for (0..n) |_| try locals.append(self.allocator, t);
            }
            self.funcs[i].locals = try locals.toOwnedSlice(self.allocator);
            self.funcs[i].code = body[br.pos..];
        }
    }

    fn parseData(self: *Module, bytes: []const u8) !void {
        var r = Reader{ .bytes = bytes };
        const count = try r.uleb32();
        if (count > MAX_DATA_SEGMENTS) return Error.ResourceLimit;
        var list = std.ArrayList(DataSegment).empty;
        errdefer {
            for (list.items) |seg| self.allocator.free(seg.bytes);
            list.deinit(self.allocator);
        }
        for (0..count) |_| {
            const flags = try r.uleb32();
            if (flags == 0) {
                // Active data segment for memory 0
                const offset_i64 = try evalConstExpr(&r);
                const offset: u32 = @truncate(@as(u64, @bitCast(offset_i64)));
                const seg_len = try r.uleb32();
                const raw = try r.bytesN(seg_len);
                const duped = try self.allocator.dupe(u8, raw);
                errdefer self.allocator.free(duped);
                try list.append(self.allocator, .{ .offset = offset, .bytes = duped });
            } else if (flags == 1) {
                // Passive segment: skip bytes
                const seg_len = try r.uleb32();
                _ = try r.bytesN(seg_len);
            } else if (flags == 2) {
                // Active segment with explicit memidx
                const mem_idx = try r.uleb32();
                const offset_i64 = try evalConstExpr(&r);
                const seg_len = try r.uleb32();
                const raw = try r.bytesN(seg_len);
                if (mem_idx == 0) {
                    const offset: u32 = @truncate(@as(u64, @bitCast(offset_i64)));
                    const duped = try self.allocator.dupe(u8, raw);
                    errdefer self.allocator.free(duped);
                    try list.append(self.allocator, .{ .offset = offset, .bytes = duped });
                }
            } else {
                return Error.Malformed;
            }
        }
        self.data_segments = try list.toOwnedSlice(self.allocator);
    }

    pub fn findExport(self: *const Module, name: []const u8, kind: ExportKind) ?Export {
        for (self.exports) |e| {
            if (e.kind == kind and std.mem.eql(u8, e.name, name)) return e;
        }
        return null;
    }
};

fn evalConstExpr(r: *Reader) !i64 {
    const op = try r.byte();
    const val: i64 = switch (op) {
        0x41 => try r.sleb(i32),
        0x42 => try r.sleb(i64),
        else => return Error.Unsupported,
    };
    const end_op = try r.byte();
    if (end_op != 0x0b) return Error.Malformed;
    return val;
}

fn valType(b: u8) ValType {
    return switch (b) {
        0x7f => .i32,
        0x7e => .i64,
        0x7d => .f32,
        0x7c => .f64,
        else => .other,
    };
}

fn skipLimits(r: *Reader) !void {
    const flags = try r.byte();
    _ = try r.uleb32();
    if (flags & 1 != 0) _ = try r.uleb32();
}

// ---------------------------------------------------------------------------
// Interpreter
// ---------------------------------------------------------------------------

const Signal = union(enum) {
    normal,
    branch: u32, // break out `n` enclosing blocks
    ret,
};

pub const Instance = struct {
    module: *const Module,
    allocator: std.mem.Allocator,
    memory: []u8,
    globals: []i64,
    stack: std.ArrayList(i64),
    fuel: u64 = DEFAULT_FUEL,
    call_depth: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, module: *const Module) !Instance {
        if (module.mem_min_pages > MAX_MEM_PAGES) return Error.ResourceLimit;
        const mem_size = std.math.mul(usize, @as(usize, module.mem_min_pages), 64 * 1024) catch return Error.ResourceLimit;
        const mem = try allocator.alloc(u8, mem_size);
        errdefer allocator.free(mem);
        @memset(mem, 0);

        for (module.data_segments) |seg| {
            const end = std.math.add(usize, @as(usize, seg.offset), seg.bytes.len) catch return Error.Trap;
            if (end > mem.len) return Error.Trap;
            @memcpy(mem[seg.offset..end], seg.bytes);
        }

        const globals = try allocator.alloc(i64, module.globals.len);
        errdefer allocator.free(globals);
        for (module.globals, 0..) |g, i| {
            globals[i] = g.init_value;
        }

        return .{
            .module = module,
            .allocator = allocator,
            .memory = mem,
            .globals = globals,
            .stack = .empty,
        };
    }

    pub fn deinit(self: *Instance) void {
        self.allocator.free(self.memory);
        self.allocator.free(self.globals);
        self.stack.deinit(self.allocator);
    }

    fn push(self: *Instance, v: i64) !void {
        if (self.stack.items.len >= MAX_STACK_DEPTH) return Error.ResourceLimit;
        try self.stack.append(self.allocator, v);
    }
    fn pop(self: *Instance) !i64 {
        return self.stack.pop() orelse return Error.StackUnderflow;
    }

    /// Call an exported function by name with i64-typed arguments.
    pub fn callExport(self: *Instance, name: []const u8, args: []const i64) !?i64 {
        const exp = self.module.findExport(name, .func) orelse return Error.ExportNotFound;
        return self.callFunc(exp.index, args);
    }

    fn callFunc(self: *Instance, func_index: u32, args: []const i64) !?i64 {
        if (self.call_depth >= MAX_CALL_DEPTH) return Error.ResourceLimit;
        if (func_index < self.module.num_imported_funcs) return Error.Unsupported;
        const local_idx = func_index - self.module.num_imported_funcs;
        if (local_idx >= self.module.funcs.len) return Error.Malformed;
        const func = self.module.funcs[local_idx];
        if (func.type_index >= self.module.types.len) return Error.Malformed;
        const ftype = self.module.types[func.type_index];

        // Set up locals: params followed by declared locals (zeroed).
        const total_locals = ftype.params.len + func.locals.len;
        if (total_locals > MAX_LOCALS) return Error.ResourceLimit;
        const locals = try self.allocator.alloc(i64, total_locals);
        defer self.allocator.free(locals);
        @memset(locals, 0);
        if (args.len != ftype.params.len) return Error.TypeMismatch;
        for (args, 0..) |a, i| locals[i] = a;

        self.call_depth += 1;
        defer self.call_depth -= 1;

        const base = self.stack.items.len;
        const sig = try self.execBlock(func.code, locals, 0);
        _ = sig;

        // Return value: top of stack if the function has a result.
        if (ftype.results.len > 0) {
            const v = try self.pop();
            self.stack.shrinkRetainingCapacity(base);
            return v;
        }
        self.stack.shrinkRetainingCapacity(base);
        return null;
    }

    fn effectiveAddr(self: *Instance, offset: u32, width: usize) !usize {
        const raw = try self.pop();
        const base_u32: u32 = @truncate(@as(u64, @bitCast(raw)));
        const addr_u64 = std.math.add(u64, @as(u64, base_u32), @as(u64, offset)) catch return Error.Trap;
        const end_u64 = std.math.add(u64, addr_u64, @as(u64, width)) catch return Error.Trap;
        if (end_u64 > self.memory.len) return Error.Trap;
        return @intCast(addr_u64);
    }

    /// Execute an instruction sequence. `depth` is the current block nesting.
    fn execBlock(self: *Instance, code: []const u8, locals: []i64, depth: u32) Error!Signal {
        if (depth >= MAX_BLOCK_DEPTH) return Error.ResourceLimit;
        var r = Reader{ .bytes = code };
        while (r.pos < code.len) {
            if (self.fuel == 0) return Error.ResourceLimit;
            self.fuel -= 1;

            const op = try r.byte();
            switch (op) {
                0x00 => return Error.Trap, // unreachable
                0x01 => {}, // nop
                0x0b => return .normal, // end of this (function-level) block
                0x02, 0x03 => { // block / loop
                    _ = try readBlockType(&r);
                    const is_loop = (op == 0x03);
                    const body = try sliceToEnd(&r);
                    while (true) {
                        const sig = try self.execBlock(body, locals, depth + 1);
                        switch (sig) {
                            .normal => break,
                            .ret => return .ret,
                            .branch => |n| {
                                if (n == 0) {
                                    if (is_loop) continue; // restart loop
                                    break; // exit block
                                } else return .{ .branch = n - 1 };
                            },
                        }
                    }
                },
                0x04 => { // if
                    _ = try readBlockType(&r);
                    const cond: i32 = @truncate(try self.pop());
                    const then_body, const else_body = try sliceIfElse(&r);
                    const chosen = if (cond != 0) then_body else else_body;
                    const sig = try self.execBlock(chosen, locals, depth + 1);
                    switch (sig) {
                        .normal => {},
                        .ret => return .ret,
                        .branch => |n| {
                            if (n == 0) {} else return .{ .branch = n - 1 };
                        },
                    }
                },
                0x0c => return .{ .branch = try r.uleb32() }, // br
                0x0d => { // br_if
                    const n = try r.uleb32();
                    const c: i32 = @truncate(try self.pop());
                    if (c != 0) return .{ .branch = n };
                },
                0x0f => return .ret, // return
                0x10 => { // call
                    const callee = try r.uleb32();
                    if (callee < self.module.num_imported_funcs) return Error.Unsupported;
                    const cf_local = callee - self.module.num_imported_funcs;
                    if (cf_local >= self.module.funcs.len) return Error.Malformed;
                    const callee_type_idx = self.module.funcs[cf_local].type_index;
                    if (callee_type_idx >= self.module.types.len) return Error.Malformed;
                    const callee_type = self.module.types[callee_type_idx];
                    const nargs = callee_type.params.len;
                    var call_args = try self.allocator.alloc(i64, nargs);
                    defer self.allocator.free(call_args);
                    var k = nargs;
                    while (k > 0) {
                        k -= 1;
                        call_args[k] = try self.pop();
                    }
                    const ret = try self.callFunc(callee, call_args);
                    if (ret) |v| try self.push(v);
                },
                0x1a => _ = try self.pop(), // drop
                0x1b => { // select
                    const c: i32 = @truncate(try self.pop());
                    const b = try self.pop();
                    const a = try self.pop();
                    try self.push(if (c != 0) a else b);
                },
                0x20 => { // local.get
                    const idx = try r.uleb32();
                    if (idx >= locals.len) return Error.Malformed;
                    try self.push(locals[idx]);
                },
                0x21 => { // local.set
                    const idx = try r.uleb32();
                    if (idx >= locals.len) return Error.Malformed;
                    locals[idx] = try self.pop();
                },
                0x22 => { // local.tee
                    const idx = try r.uleb32();
                    if (idx >= locals.len) return Error.Malformed;
                    const v = try self.pop();
                    locals[idx] = v;
                    try self.push(v);
                },
                0x23 => { // global.get
                    const idx = try r.uleb32();
                    if (idx >= self.globals.len) return Error.Malformed;
                    try self.push(self.globals[idx]);
                },
                0x24 => { // global.set
                    const idx = try r.uleb32();
                    if (idx >= self.globals.len) return Error.Malformed;
                    if (!self.module.globals[idx].mutable) return Error.Malformed;
                    self.globals[idx] = try self.pop();
                },
                0x41 => try self.push(try r.sleb(i32)), // i32.const
                0x42 => try self.push(try r.sleb(i64)), // i64.const
                0x28 => { // i32.load
                    _ = try r.uleb32(); // align
                    const offset = try r.uleb32();
                    const addr = try self.effectiveAddr(offset, 4);
                    try self.push(try self.load32(addr));
                },
                0x2d => { // i32.load8_u
                    _ = try r.uleb32();
                    const offset = try r.uleb32();
                    const addr = try self.effectiveAddr(offset, 1);
                    try self.push(self.memory[addr]);
                },
                0x36 => { // i32.store
                    _ = try r.uleb32();
                    const offset = try r.uleb32();
                    const val = try self.pop();
                    const addr = try self.effectiveAddr(offset, 4);
                    try self.store32(addr, @truncate(@as(u64, @bitCast(val))));
                },
                0x3a => { // i32.store8
                    _ = try r.uleb32();
                    const offset = try r.uleb32();
                    const val = try self.pop();
                    const addr = try self.effectiveAddr(offset, 1);
                    self.memory[addr] = @truncate(@as(u64, @bitCast(val)));
                },
                0x45 => try self.push(if (@as(i32, @truncate(try self.pop())) == 0) 1 else 0), // i32.eqz
                0x50 => try self.push(if (try self.pop() == 0) 1 else 0), // i64.eqz
                else => try self.execNumeric(op),
            }
        }
        return .normal;
    }

    fn execNumeric(self: *Instance, op: u8) !void {
        switch (op) {
            // i32 comparisons
            0x46 => try self.cmp32(.eq),
            0x47 => try self.cmp32(.ne),
            0x48 => try self.cmp32(.lt_s),
            0x49 => try self.cmp32(.lt_u),
            0x4a => try self.cmp32(.gt_s),
            0x4b => try self.cmp32(.gt_u),
            0x4c => try self.cmp32(.le_s),
            0x4d => try self.cmp32(.le_u),
            0x4e => try self.cmp32(.ge_s),
            0x4f => try self.cmp32(.ge_u),
            // i64 comparisons
            0x51 => try self.cmp64(.eq),
            0x52 => try self.cmp64(.ne),
            0x53 => try self.cmp64(.lt_s),
            0x54 => try self.cmp64(.lt_u),
            0x55 => try self.cmp64(.gt_s),
            0x56 => try self.cmp64(.gt_u),
            0x57 => try self.cmp64(.le_s),
            0x58 => try self.cmp64(.le_u),
            0x59 => try self.cmp64(.ge_s),
            0x5a => try self.cmp64(.ge_u),
            // i32 arithmetic & bitwise (strict 32-bit semantics)
            0x6a => try self.bin32(.add),
            0x6b => try self.bin32(.sub),
            0x6c => try self.bin32(.mul),
            0x6d => try self.bin32(.div_s),
            0x6e => try self.bin32(.div_u),
            0x6f => try self.bin32(.rem_s),
            0x70 => try self.bin32(.rem_u),
            0x71 => try self.bin32(.@"and"),
            0x72 => try self.bin32(.@"or"),
            0x73 => try self.bin32(.xor),
            0x74 => try self.bin32(.shl),
            0x75 => try self.bin32(.shr_s),
            0x76 => try self.bin32(.shr_u),
            // i64 arithmetic & bitwise
            0x7c => try self.bin64(.add),
            0x7d => try self.bin64(.sub),
            0x7e => try self.bin64(.mul),
            0x7f => try self.bin64(.div_s),
            0x80 => try self.bin64(.div_u),
            0x81 => try self.bin64(.rem_s),
            0x82 => try self.bin64(.rem_u),
            0x83 => try self.bin64(.@"and"),
            0x84 => try self.bin64(.@"or"),
            0x85 => try self.bin64(.xor),
            0x86 => try self.bin64(.shl),
            0x87 => try self.bin64(.shr_s),
            0x88 => try self.bin64(.shr_u),
            else => return Error.Unsupported,
        }
    }

    const Cmp = enum { eq, ne, lt_s, lt_u, gt_s, gt_u, le_s, le_u, ge_s, ge_u };
    fn cmp32(self: *Instance, c: Cmp) !void {
        const b: i32 = @truncate(try self.pop());
        const a: i32 = @truncate(try self.pop());
        const ua: u32 = @bitCast(a);
        const ub: u32 = @bitCast(b);
        const res: bool = switch (c) {
            .eq => a == b,
            .ne => a != b,
            .lt_s => a < b,
            .lt_u => ua < ub,
            .gt_s => a > b,
            .gt_u => ua > ub,
            .le_s => a <= b,
            .le_u => ua <= ub,
            .ge_s => a >= b,
            .ge_u => ua >= ub,
        };
        try self.push(if (res) 1 else 0);
    }

    fn cmp64(self: *Instance, c: Cmp) !void {
        const b = try self.pop();
        const a = try self.pop();
        const ua: u64 = @bitCast(a);
        const ub: u64 = @bitCast(b);
        const res: bool = switch (c) {
            .eq => a == b,
            .ne => a != b,
            .lt_s => a < b,
            .lt_u => ua < ub,
            .gt_s => a > b,
            .gt_u => ua > ub,
            .le_s => a <= b,
            .le_u => ua <= ub,
            .ge_s => a >= b,
            .ge_u => ua >= ub,
        };
        try self.push(if (res) 1 else 0);
    }

    const Bin = enum { add, sub, mul, div_s, div_u, rem_s, rem_u, @"and", @"or", xor, shl, shr_s, shr_u };
    fn bin32(self: *Instance, op: Bin) !void {
        const b: i32 = @truncate(try self.pop());
        const a: i32 = @truncate(try self.pop());
        const ua: u32 = @bitCast(a);
        const ub: u32 = @bitCast(b);
        const shift: u5 = @truncate(ub);
        const res: i32 = switch (op) {
            .add => a +% b,
            .sub => a -% b,
            .mul => a *% b,
            .div_s => blk: {
                if (b == 0 or (a == std.math.minInt(i32) and b == -1)) return Error.Trap;
                break :blk @divTrunc(a, b);
            },
            .div_u => if (ub == 0) return Error.Trap else @bitCast(ua / ub),
            .rem_s => blk: {
                if (b == 0) return Error.Trap;
                if (a == std.math.minInt(i32) and b == -1) break :blk 0;
                break :blk @rem(a, b);
            },
            .rem_u => if (ub == 0) return Error.Trap else @bitCast(ua % ub),
            .@"and" => a & b,
            .@"or" => a | b,
            .xor => a ^ b,
            .shl => @bitCast(ua << shift),
            .shr_s => a >> shift,
            .shr_u => @bitCast(ua >> shift),
        };
        try self.push(res);
    }

    fn bin64(self: *Instance, op: Bin) !void {
        const b = try self.pop();
        const a = try self.pop();
        const ua: u64 = @bitCast(a);
        const ub: u64 = @bitCast(b);
        const shift: u6 = @truncate(ub);
        const res: i64 = switch (op) {
            .add => a +% b,
            .sub => a -% b,
            .mul => a *% b,
            .div_s => blk: {
                if (b == 0 or (a == std.math.minInt(i64) and b == -1)) return Error.Trap;
                break :blk @divTrunc(a, b);
            },
            .div_u => if (ub == 0) return Error.Trap else @bitCast(ua / ub),
            .rem_s => blk: {
                if (b == 0) return Error.Trap;
                if (a == std.math.minInt(i64) and b == -1) break :blk 0;
                break :blk @rem(a, b);
            },
            .rem_u => if (ub == 0) return Error.Trap else @bitCast(ua % ub),
            .@"and" => a & b,
            .@"or" => a | b,
            .xor => a ^ b,
            .shl => @bitCast(ua << shift),
            .shr_s => a >> shift,
            .shr_u => @bitCast(ua >> shift),
        };
        try self.push(res);
    }

    fn load32(self: *Instance, addr: usize) !i64 {
        const end = std.math.add(usize, addr, 4) catch return Error.Trap;
        if (end > self.memory.len) return Error.Trap;
        const v = std.mem.readInt(u32, self.memory[addr..][0..4], .little);
        return @as(i32, @bitCast(v));
    }
    fn store32(self: *Instance, addr: usize, val: u32) !void {
        const end = std.math.add(usize, addr, 4) catch return Error.Trap;
        if (end > self.memory.len) return Error.Trap;
        std.mem.writeInt(u32, self.memory[addr..][0..4], val, .little);
    }
};

/// Read (and discard) a blocktype: 0x40 (empty) or a single value type, or a
/// signed type index (we only need to skip it).
fn readBlockType(r: *Reader) !void {
    const b = try r.byte();
    if (b == 0x40 or b == 0x7f or b == 0x7e or b == 0x7d or b == 0x7c) return;
    // Otherwise it's an s33 type index; first byte already consumed, but it may
    // be multi-byte LEB. Back up and read as sleb.
    r.pos -= 1;
    _ = try r.sleb(i64);
}

/// Slice from the reader's current position up to (and consuming) the matching
/// `end` (0x0b), handling nested blocks. Returns the body excluding `end`.
fn sliceToEnd(r: *Reader) ![]const u8 {
    const start = r.pos;
    var nest: usize = 0;
    while (r.pos < r.bytes.len) {
        const op = try r.byte();
        if (op == 0x02 or op == 0x03 or op == 0x04) {
            nest += 1;
            try readBlockType(r);
        } else if (op == 0x0b) {
            if (nest == 0) return r.bytes[start .. r.pos - 1];
            nest -= 1;
        } else {
            try skipImmediates(r, op);
        }
    }
    return Error.Truncated;
}

/// Like sliceToEnd but splits an `if` body at the optional `else` (0x05).
fn sliceIfElse(r: *Reader) !struct { []const u8, []const u8 } {
    const start = r.pos;
    var nest: usize = 0;
    var else_pos: ?usize = null;
    while (r.pos < r.bytes.len) {
        const op_pos = r.pos;
        const op = try r.byte();
        if (op == 0x02 or op == 0x03 or op == 0x04) {
            nest += 1;
            try readBlockType(r);
        } else if (op == 0x05 and nest == 0) {
            else_pos = op_pos;
        } else if (op == 0x0b) {
            if (nest == 0) {
                const end_pos = r.pos - 1;
                if (else_pos) |ep| {
                    return .{ r.bytes[start..ep], r.bytes[ep + 1 .. end_pos] };
                }
                return .{ r.bytes[start..end_pos], r.bytes[end_pos..end_pos] };
            }
            nest -= 1;
        } else {
            try skipImmediates(r, op);
        }
    }
    return Error.Truncated;
}

/// Advance the reader past the immediate operands of instruction `op`.
fn skipImmediates(r: *Reader, op: u8) !void {
    switch (op) {
        // uleb immediate
        0x0c, 0x0d, 0x10, 0x20, 0x21, 0x22, 0x23, 0x24 => _ = try r.uleb32(),
        0x41 => _ = try r.sleb(i32), // i32.const
        0x42 => _ = try r.sleb(i64), // i64.const
        0x43 => _ = try r.bytesN(4), // f32.const
        0x44 => _ = try r.bytesN(8), // f64.const
        // memarg: align + offset
        0x28...0x3e => {
            _ = try r.uleb32();
            _ = try r.uleb32();
        },
        0x3f, 0x40 => _ = try r.byte(), // memory.size/grow reserved byte
        0x0e => { // br_table
            const n = try r.uleb32();
            for (0..n + 1) |_| _ = try r.uleb32();
        },
        else => {}, // no immediates
    }
}

// ---------------------------------------------------------------------------
// Tests — modules are hand-assembled to keep the test dependency-free.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Helper: build a single-function module exporting `name`.
/// type = (params i32...) -> i32, body = `code` (without trailing end here;
/// caller includes end). Builds the full binary.
fn buildModule(allocator: std.mem.Allocator, nparams: u8, body: []const u8, name: []const u8) ![]u8 {
    var b: std.ArrayList(u8) = .empty;
    errdefer b.deinit(allocator);
    try b.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");

    // Type section (id 1): 1 type, func (nparams i32) -> (i32)
    var ts: std.ArrayList(u8) = .empty;
    defer ts.deinit(allocator);
    try ts.append(allocator, 1); // count
    try ts.append(allocator, 0x60);
    try ts.append(allocator, nparams);
    for (0..nparams) |_| try ts.append(allocator, 0x7f);
    try ts.append(allocator, 1); // 1 result
    try ts.append(allocator, 0x7f);
    try appendSection(allocator, &b, 1, ts.items);

    // Function section (id 3): 1 func of type 0
    try appendSection(allocator, &b, 3, &[_]u8{ 1, 0 });

    // Export section (id 7): export name -> func 0
    var es: std.ArrayList(u8) = .empty;
    defer es.deinit(allocator);
    try es.append(allocator, 1); // count
    try es.append(allocator, @intCast(name.len));
    try es.appendSlice(allocator, name);
    try es.append(allocator, 0); // func kind
    try es.append(allocator, 0); // index
    try appendSection(allocator, &b, 7, es.items);

    // Code section (id 10): 1 body: 0 local decls + code
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(allocator);
    try cs.append(allocator, 1); // count
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(allocator);
    try body_buf.append(allocator, 0); // local decl count
    try body_buf.appendSlice(allocator, body);
    try cs.append(allocator, @intCast(body_buf.items.len));
    try cs.appendSlice(allocator, body_buf.items);
    try appendSection(allocator, &b, 10, cs.items);

    return b.toOwnedSlice(allocator);
}

fn appendSection(allocator: std.mem.Allocator, b: *std.ArrayList(u8), id: u8, contents: []const u8) !void {
    try b.append(allocator, id);
    try b.append(allocator, @intCast(contents.len));
    try b.appendSlice(allocator, contents);
}

test "wasm add function" {
    // body: local.get 0; local.get 1; i32.add; end
    const body = [_]u8{ 0x20, 0, 0x20, 1, 0x6a, 0x0b };
    const wasm = try buildModule(testing.allocator, 2, &body, "add");
    defer testing.allocator.free(wasm);

    var module = try Module.parse(testing.allocator, wasm);
    defer module.deinit();
    var inst = try Instance.init(testing.allocator, &module);
    defer inst.deinit();

    const r = try inst.callExport("add", &[_]i64{ 17, 25 });
    try testing.expectEqual(@as(i64, 42), r.?);
}

test "wasm loop sum 1..n" {
    // Computes sum(1..=n) using a loop with one local accumulator.
    // locals: param0 = n, local1 = acc, local2 = i
    // We hand-assemble with explicit locals, so build manually.
    const allocator = testing.allocator;
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(allocator);
    try b.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");
    // type: (i32)->i32
    try appendSection(allocator, &b, 1, &[_]u8{ 1, 0x60, 1, 0x7f, 1, 0x7f });
    try appendSection(allocator, &b, 3, &[_]u8{ 1, 0 });
    var es: std.ArrayList(u8) = .empty;
    defer es.deinit(allocator);
    try es.appendSlice(allocator, &[_]u8{ 1, 3 });
    try es.appendSlice(allocator, "sum");
    try es.appendSlice(allocator, &[_]u8{ 0, 0 });
    try appendSection(allocator, &b, 7, es.items);

    // body with 1 local decl group: 2 i32 locals (acc=local1, i=local2)
    // acc=0 (init by zeroing). i starts at 1.
    // i32.const 1; local.set 2
    // loop:
    //   ; if i > n break
    //   local.get 2; local.get 0; i32.gt_s; br_if 1 (exit block)
    //   local.get 1; local.get 2; i32.add; local.set 1   (acc += i)
    //   local.get 2; i32.const 1; i32.add; local.set 2     (i += 1)
    //   br 0  (continue loop)
    // local.get 1 (return acc)
    const body = [_]u8{
        0x41, 1, 0x21, 2, // i = 1
        0x02, 0x40, // block
        0x03, 0x40, // loop
        0x20, 2, 0x20, 0, 0x4a, 0x0d, 1, // if i > n: br 1 (out of block)
        0x20, 1, 0x20, 2, 0x6a, 0x21, 1, // acc += i
        0x20, 2, 0x41, 1, 0x6a, 0x21, 2, // i += 1
        0x0c, 0, // br 0 (loop)
        0x0b, // end loop
        0x0b, // end block
        0x20, 1, // return acc
        0x0b, // end function
    };
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(allocator);
    try cs.append(allocator, 1);
    var body_buf: std.ArrayList(u8) = .empty;
    defer body_buf.deinit(allocator);
    try body_buf.appendSlice(allocator, &[_]u8{ 1, 2, 0x7f }); // 1 decl group: 2 i32
    try body_buf.appendSlice(allocator, &body);
    try cs.append(allocator, @intCast(body_buf.items.len));
    try cs.appendSlice(allocator, body_buf.items);
    try appendSection(allocator, &b, 10, cs.items);

    var module = try Module.parse(allocator, b.items);
    defer module.deinit();
    var inst = try Instance.init(allocator, &module);
    defer inst.deinit();

    const r = try inst.callExport("sum", &[_]i64{10});
    try testing.expectEqual(@as(i64, 55), r.?); // 1+2+...+10
}

test "wasm rejects bad magic" {
    try testing.expectError(Error.BadMagic, Module.parse(testing.allocator, "nope"));
}

test "wasm i32.shr_u uses 32-bit unsigned semantics" {
    // local.get 0; local.get 1; i32.shr_u; end
    const body = [_]u8{ 0x20, 0, 0x20, 1, 0x76, 0x0b };
    const wasm = try buildModule(testing.allocator, 2, &body, "shru");
    defer testing.allocator.free(wasm);

    var module = try Module.parse(testing.allocator, wasm);
    defer module.deinit();
    var inst = try Instance.init(testing.allocator, &module);
    defer inst.deinit();

    const r = try inst.callExport("shru", &[_]i64{ -1, 1 });
    try testing.expectEqual(@as(i64, 0x7fffffff), r.?);
}

test "wasm i32.div_s traps on minInt / -1" {
    // local.get 0; local.get 1; i32.div_s; end
    const body = [_]u8{ 0x20, 0, 0x20, 1, 0x6d, 0x0b };
    const wasm = try buildModule(testing.allocator, 2, &body, "divs");
    defer testing.allocator.free(wasm);

    var module = try Module.parse(testing.allocator, wasm);
    defer module.deinit();
    var inst = try Instance.init(testing.allocator, &module);
    defer inst.deinit();

    try testing.expectError(Error.Trap, inst.callExport("divs", &[_]i64{ std.math.minInt(i32), -1 }));
}

test "wasm traps on negative memory address and rejects OOB local index" {
    // i32.const -1; i32.load align=2 offset=0; end
    const load_body = [_]u8{ 0x41, 0x7f, 0x28, 2, 0, 0x0b };
    const wasm1 = try buildModule(testing.allocator, 0, &load_body, "badload");
    defer testing.allocator.free(wasm1);
    var m1 = try Module.parse(testing.allocator, wasm1);
    defer m1.deinit();
    var inst1 = try Instance.init(testing.allocator, &m1);
    defer inst1.deinit();
    try testing.expectError(Error.Trap, inst1.callExport("badload", &.{}));

    // local.get 99; end
    const oob_body = [_]u8{ 0x20, 99, 0x0b };
    const wasm2 = try buildModule(testing.allocator, 0, &oob_body, "oob");
    defer testing.allocator.free(wasm2);
    var m2 = try Module.parse(testing.allocator, wasm2);
    defer m2.deinit();
    var inst2 = try Instance.init(testing.allocator, &m2);
    defer inst2.deinit();
    try testing.expectError(Error.Malformed, inst2.callExport("oob", &.{}));
}

test "wasm infinite loop stops cleanly on fuel limit" {
    // loop; br 0; end; i32.const 0; end
    const body = [_]u8{ 0x03, 0x40, 0x0c, 0, 0x0b, 0x41, 0, 0x0b };
    const wasm = try buildModule(testing.allocator, 0, &body, "spin");
    defer testing.allocator.free(wasm);

    var module = try Module.parse(testing.allocator, wasm);
    defer module.deinit();
    var inst = try Instance.init(testing.allocator, &module);
    defer inst.deinit();
    inst.fuel = 1000;

    try testing.expectError(Error.ResourceLimit, inst.callExport("spin", &.{}));
}

test "wasm loads data segments and supports globals" {
    const allocator = testing.allocator;
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(allocator);
    try b.appendSlice(allocator, "\x00asm\x01\x00\x00\x00");
    // Type: () -> i32
    try appendSection(allocator, &b, 1, &[_]u8{ 1, 0x60, 0, 1, 0x7f });
    // Func: 1 func of type 0
    try appendSection(allocator, &b, 3, &[_]u8{ 1, 0 });
    // Memory: 1 page
    try appendSection(allocator, &b, 5, &[_]u8{ 1, 0, 1 });
    // Global: 1 mutable i32 = 10
    try appendSection(allocator, &b, 6, &[_]u8{ 1, 0x7f, 1, 0x41, 10, 0x0b });
    // Export: "run" -> func 0
    var es: std.ArrayList(u8) = .empty;
    defer es.deinit(allocator);
    try es.appendSlice(allocator, &[_]u8{ 1, 3 });
    try es.appendSlice(allocator, "run");
    try es.appendSlice(allocator, &[_]u8{ 0, 0 });
    try appendSection(allocator, &b, 7, es.items);
    // Code: global.get 0; i32.const 0; i32.load8_u (align=0,off=0); i32.add; global.set 0; global.get 0; end
    const body = [_]u8{ 0x23, 0, 0x41, 0, 0x2d, 0, 0, 0x6a, 0x24, 0, 0x23, 0, 0x0b };
    var cs: std.ArrayList(u8) = .empty;
    defer cs.deinit(allocator);
    try cs.append(allocator, 1);
    try cs.append(allocator, @intCast(1 + body.len));
    try cs.append(allocator, 0);
    try cs.appendSlice(allocator, &body);
    try appendSection(allocator, &b, 10, cs.items);
    // Data: active mem 0, offset i32.const 0, 1 byte = 32
    try appendSection(allocator, &b, 11, &[_]u8{ 1, 0, 0x41, 0, 0x0b, 1, 32 });

    var module = try Module.parse(allocator, b.items);
    defer module.deinit();
    var inst = try Instance.init(allocator, &module);
    defer inst.deinit();

    try testing.expectEqual(@as(i64, 42), (try inst.callExport("run", &.{})).?);
    try testing.expectEqual(@as(i64, 74), (try inst.callExport("run", &.{})).?);
}

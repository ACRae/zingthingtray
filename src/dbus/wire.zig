//! D-Bus wire format: message header/body encoding and decoding.
//!
//! Supports the little-endian subset used by the session bus and the types
//! the tray needs: y b n q i u x t d s o g, arrays, structs, variants and
//! dict entries. Strings and object paths are validated for NUL termination;
//! decode results borrow slices from the input buffer (arrays, variants and
//! dict entries are allocated from the provided arena).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    Truncated,
    UnsupportedEndian,
    UnsupportedVersion,
    InvalidMessageType,
    InvalidSerial,
    InvalidHeaderField,
    InvalidHeaderLength,
    InvalidBody,
    InvalidBoolean,
    MissingNul,
    InvalidSignature,
    UnsupportedType,
    InvalidMessage,
    OutOfMemory,
};

pub const MessageType = enum(u8) {
    method_call = 1,
    method_return = 2,
    @"error" = 3,
    signal = 4,
};

pub const Flags = packed struct(u8) {
    no_reply_expected: bool = false,
    no_auto_start: bool = false,
    allow_interactive_authorization: bool = false,
    _padding: u5 = 0,
};

/// Header field codes from the D-Bus specification.
pub const HeaderFieldCode = enum(u8) {
    path = 1,
    interface = 2,
    member = 3,
    error_name = 4,
    reply_serial = 5,
    destination = 6,
    sender = 7,
    signature = 8,
    unix_fds = 9,
};

pub const Array = struct {
    /// Signature of one array element, e.g. "{sv}" for a{sv} or "(iiay)"
    /// for an array of pixmaps. Kept explicitly so empty arrays still encode.
    element_signature: []const u8,
    items: []const Value,
};

pub const Struct = struct {
    fields: []const Value,
};

pub const DictEntry = struct {
    key: Value,
    value: Value,
};

/// A dynamically typed D-Bus value.
pub const Value = union(enum) {
    byte: u8,
    boolean: bool,
    int16: i16,
    uint16: u16,
    int32: i32,
    uint32: u32,
    int64: i64,
    uint64: u64,
    double: f64,
    string: []const u8,
    object_path: []const u8,
    signature: []const u8,
    array: Array,
    /// Raw bytes encoded as `ay` (array of bytes). Encoding-only convenience
    /// for large byte arrays such as icon pixmaps; decoding produces `.array`.
    bytes: []const u8,
    struct_value: Struct,
    variant: *const Value,
    dict_entry: *const DictEntry,
};

/// A D-Bus message. Used both for encoding (serial must be nonzero) and as
/// the result of `decode`.
pub const Message = struct {
    msg_type: MessageType,
    flags: Flags = .{},
    serial: u32 = 0,
    path: ?[]const u8 = null,
    interface: ?[]const u8 = null,
    member: ?[]const u8 = null,
    error_name: ?[]const u8 = null,
    reply_serial: ?u32 = null,
    destination: ?[]const u8 = null,
    sender: ?[]const u8 = null,
    body: []const Value = &.{},

    pub fn isError(self: Message) bool {
        return self.msg_type == .@"error";
    }
};

/// Allocate a variant value in `gpa` (use an arena for message building).
pub fn makeVariant(gpa: Allocator, inner: Value) !Value {
    const p = try gpa.create(Value);
    p.* = inner;
    return .{ .variant = p };
}

/// Allocate a dict-entry value in `gpa` (use an arena for message building).
pub fn makeDictEntry(gpa: Allocator, key: Value, value: Value) !Value {
    const p = try gpa.create(DictEntry);
    p.* = .{ .key = key, .value = value };
    return .{ .dict_entry = p };
}

// ---------------------------------------------------------------------------
// Signatures

fn isBasicType(c: u8) bool {
    return switch (c) {
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g' => true,
        else => false,
    };
}

/// Index just past one complete type starting at `start`.
fn completeTypeEnd(sig: []const u8, start: usize) Error!usize {
    if (start >= sig.len) return error.InvalidSignature;
    switch (sig[start]) {
        'y', 'b', 'n', 'q', 'i', 'u', 'x', 't', 'd', 's', 'o', 'g', 'v' => return start + 1,
        'a' => return completeTypeEnd(sig, start + 1),
        '(' => {
            var i = start + 1;
            if (i >= sig.len or sig[i] == ')') return error.InvalidSignature;
            while (true) {
                if (i >= sig.len) return error.InvalidSignature;
                if (sig[i] == ')') return i + 1;
                i = try completeTypeEnd(sig, i);
            }
        },
        '{' => {
            var i = start + 1;
            if (i >= sig.len or !isBasicType(sig[i])) return error.InvalidSignature;
            i += 1;
            if (i >= sig.len) return error.InvalidSignature;
            i = try completeTypeEnd(sig, i);
            if (i >= sig.len or sig[i] != '}') return error.InvalidSignature;
            return i + 1;
        },
        else => return error.InvalidSignature,
    }
}

/// Validates a signature containing zero or more complete types.
pub fn validateSignature(sig: []const u8) Error!void {
    var i: usize = 0;
    while (i < sig.len) i = try completeTypeEnd(sig, i);
}

fn alignmentOfSignature(sig: []const u8) Error!usize {
    if (sig.len == 0) return error.InvalidSignature;
    return switch (sig[0]) {
        'y', 'g', 'v' => 1,
        'n', 'q' => 2,
        'b', 'i', 'u', 'h', 's', 'o', 'a' => 4,
        'x', 't', 'd', '(', '{' => 8,
        else => error.InvalidSignature,
    };
}

fn appendSignature(out: *std.ArrayList(u8), gpa: Allocator, v: Value) Allocator.Error!void {
    switch (v) {
        .byte => try out.append(gpa, 'y'),
        .boolean => try out.append(gpa, 'b'),
        .int16 => try out.append(gpa, 'n'),
        .uint16 => try out.append(gpa, 'q'),
        .int32 => try out.append(gpa, 'i'),
        .uint32 => try out.append(gpa, 'u'),
        .int64 => try out.append(gpa, 'x'),
        .uint64 => try out.append(gpa, 't'),
        .double => try out.append(gpa, 'd'),
        .string => try out.append(gpa, 's'),
        .object_path => try out.append(gpa, 'o'),
        .signature => try out.append(gpa, 'g'),
        .array => |a| {
            try out.append(gpa, 'a');
            try out.appendSlice(gpa, a.element_signature);
        },
        .bytes => try out.appendSlice(gpa, "ay"),
        .struct_value => |s| {
            try out.append(gpa, '(');
            for (s.fields) |f| try appendSignature(out, gpa, f);
            try out.append(gpa, ')');
        },
        .variant => try out.append(gpa, 'v'),
        .dict_entry => |d| {
            try out.append(gpa, '{');
            try appendSignature(out, gpa, d.key);
            try appendSignature(out, gpa, d.value);
            try out.append(gpa, '}');
        },
    }
}

/// Derives the D-Bus signature string of a value; caller owns the result.
pub fn signatureOf(gpa: Allocator, v: Value) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try appendSignature(&out, gpa, v);
    return out.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Encoding

const Encoder = struct {
    gpa: Allocator,
    buf: *std.ArrayList(u8),

    fn pad(self: *Encoder, a: usize) Allocator.Error!void {
        const rem = self.buf.items.len % a;
        if (rem != 0) try self.buf.appendNTimes(self.gpa, 0, a - rem);
    }

    fn writeU8(self: *Encoder, v: u8) Allocator.Error!void {
        try self.buf.append(self.gpa, v);
    }

    fn writeU16(self: *Encoder, v: u16) Allocator.Error!void {
        try self.pad(2);
        var tmp: [2]u8 = undefined;
        std.mem.writeInt(u16, &tmp, v, .little);
        try self.buf.appendSlice(self.gpa, &tmp);
    }

    fn writeU32(self: *Encoder, v: u32) Allocator.Error!void {
        try self.pad(4);
        var tmp: [4]u8 = undefined;
        std.mem.writeInt(u32, &tmp, v, .little);
        try self.buf.appendSlice(self.gpa, &tmp);
    }

    fn writeU64(self: *Encoder, v: u64) Allocator.Error!void {
        try self.pad(8);
        var tmp: [8]u8 = undefined;
        std.mem.writeInt(u64, &tmp, v, .little);
        try self.buf.appendSlice(self.gpa, &tmp);
    }

    fn writeString(self: *Encoder, s: []const u8) Allocator.Error!void {
        try self.writeU32(@intCast(s.len));
        try self.buf.appendSlice(self.gpa, s);
        try self.writeU8(0);
    }

    fn writeSignature(self: *Encoder, sig: []const u8) (Allocator.Error || Error)!void {
        if (sig.len > 255) return error.InvalidSignature;
        try self.writeU8(@intCast(sig.len));
        try self.buf.appendSlice(self.gpa, sig);
        try self.writeU8(0);
    }

    fn writeValue(self: *Encoder, v: Value) (Allocator.Error || Error)!void {
        switch (v) {
            .byte => |b| try self.writeU8(b),
            .boolean => |b| try self.writeU32(if (b) 1 else 0),
            .int16 => |n| try self.writeU16(@bitCast(n)),
            .uint16 => |q| try self.writeU16(q),
            .int32 => |i| try self.writeU32(@bitCast(i)),
            .uint32 => |u| try self.writeU32(u),
            .int64 => |x| try self.writeU64(@bitCast(x)),
            .uint64 => |t| try self.writeU64(t),
            .double => |d| try self.writeU64(@bitCast(d)),
            .string => |s| try self.writeString(s),
            .object_path => |s| try self.writeString(s),
            .signature => |s| try self.writeSignature(s),
            .array => |a| {
                const elem_align = try alignmentOfSignature(a.element_signature);
                try self.pad(4);
                const len_pos = self.buf.items.len;
                try self.writeU32(0);
                try self.pad(elem_align);
                const data_start = self.buf.items.len;
                for (a.items) |item| try self.writeValue(item);
                const data_len = self.buf.items.len - data_start;
                if (data_len > std.math.maxInt(u32)) return error.InvalidMessage;
                std.mem.writeInt(u32, self.buf.items[len_pos..][0..4], @intCast(data_len), .little);
            },
            .bytes => |b| {
                if (b.len > std.math.maxInt(u32)) return error.InvalidMessage;
                try self.writeU32(@intCast(b.len));
                try self.buf.appendSlice(self.gpa, b);
            },
            .struct_value => |s| {
                try self.pad(8);
                for (s.fields) |f| try self.writeValue(f);
            },
            .variant => |inner| {
                var sig: std.ArrayList(u8) = .empty;
                defer sig.deinit(self.gpa);
                try appendSignature(&sig, self.gpa, inner.*);
                try validateSignature(sig.items);
                try self.writeSignature(sig.items);
                try self.writeValue(inner.*);
            },
            .dict_entry => |d| {
                try self.pad(8);
                try self.writeValue(d.key);
                try self.writeValue(d.value);
            },
        }
    }

    fn writeHeaderFieldVariant(self: *Encoder, code: HeaderFieldCode, v: Value) (Allocator.Error || Error)!void {
        try self.pad(8);
        try self.writeU8(@backingInt(code));
        var sig: std.ArrayList(u8) = .empty;
        defer sig.deinit(self.gpa);
        try appendSignature(&sig, self.gpa, v);
        try self.writeSignature(sig.items);
        try self.writeValue(v);
    }
};

fn validateMessage(msg: Message) Error!void {
    switch (msg.msg_type) {
        .method_call => {
            if (msg.path == null or msg.member == null) return error.InvalidMessage;
        },
        .method_return => {
            if (msg.reply_serial == null) return error.InvalidMessage;
        },
        .@"error" => {
            if (msg.error_name == null or msg.reply_serial == null) return error.InvalidMessage;
        },
        .signal => {
            if (msg.path == null or msg.interface == null or msg.member == null) return error.InvalidMessage;
        },
    }
}

/// Encodes a message. `msg.serial` must be nonzero. Caller owns the result.
pub fn encode(gpa: Allocator, msg: Message) (Allocator.Error || Error)![]u8 {
    if (msg.serial == 0) return error.InvalidMessage;
    try validateMessage(msg);

    var body_sig: std.ArrayList(u8) = .empty;
    defer body_sig.deinit(gpa);
    for (msg.body) |v| try appendSignature(&body_sig, gpa, v);
    try validateSignature(body_sig.items);

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    try buf.appendNTimes(gpa, 0, 12); // fixed header, patched below

    // Header fields: a(yv). The array length is 4 bytes at offset 12; its
    // data starts at offset 16, which is already 8-byte aligned.
    var enc: Encoder = .{ .gpa = gpa, .buf = &buf };
    const array_len_pos = buf.items.len;
    try enc.writeU32(0);
    const array_data_start = buf.items.len;
    if (msg.path) |p| try enc.writeHeaderFieldVariant(.path, .{ .object_path = p });
    if (msg.interface) |s| try enc.writeHeaderFieldVariant(.interface, .{ .string = s });
    if (msg.member) |s| try enc.writeHeaderFieldVariant(.member, .{ .string = s });
    if (msg.error_name) |s| try enc.writeHeaderFieldVariant(.error_name, .{ .string = s });
    if (msg.reply_serial) |r| try enc.writeHeaderFieldVariant(.reply_serial, .{ .uint32 = r });
    if (msg.destination) |s| try enc.writeHeaderFieldVariant(.destination, .{ .string = s });
    if (msg.sender) |s| try enc.writeHeaderFieldVariant(.sender, .{ .string = s });
    if (body_sig.items.len > 0) try enc.writeHeaderFieldVariant(.signature, .{ .signature = body_sig.items });
    const array_len = buf.items.len - array_data_start;
    if (array_len > std.math.maxInt(u32)) return error.InvalidMessage;
    std.mem.writeInt(u32, buf.items[array_len_pos..][0..4], @intCast(array_len), .little);

    try enc.pad(8);
    const body_start = buf.items.len;
    for (msg.body) |v| try enc.writeValue(v);
    const body_len = buf.items.len - body_start;
    if (body_len > std.math.maxInt(u32)) return error.InvalidMessage;

    buf.items[0] = 'l';
    buf.items[1] = @backingInt(msg.msg_type);
    buf.items[2] = @backingInt(msg.flags);
    buf.items[3] = 1;
    std.mem.writeInt(u32, buf.items[4..][0..4], @intCast(body_len), .little);
    std.mem.writeInt(u32, buf.items[8..][0..4], msg.serial, .little);

    return buf.toOwnedSlice(gpa);
}

// ---------------------------------------------------------------------------
// Decoding

const Decoder = struct {
    gpa: Allocator,
    bytes: []const u8,
    pos: usize,
    end: usize,

    fn pad(self: *Decoder, a: usize) Error!void {
        const rem = self.pos % a;
        if (rem != 0) {
            const padding = a - rem;
            if (self.pos + padding > self.end) return error.Truncated;
            self.pos += padding;
        }
    }

    fn need(self: *Decoder, n: usize) Error!void {
        if (n > self.end or self.pos > self.end - n) return error.Truncated;
    }

    fn readByte(self: *Decoder) Error!u8 {
        try self.need(1);
        const b = self.bytes[self.pos];
        self.pos += 1;
        return b;
    }

    fn readU16(self: *Decoder) Error!u16 {
        try self.pad(2);
        try self.need(2);
        const v = std.mem.readInt(u16, self.bytes[self.pos..][0..2], .little);
        self.pos += 2;
        return v;
    }

    fn readU32(self: *Decoder) Error!u32 {
        try self.pad(4);
        try self.need(4);
        const v = std.mem.readInt(u32, self.bytes[self.pos..][0..4], .little);
        self.pos += 4;
        return v;
    }

    fn readU64(self: *Decoder) Error!u64 {
        try self.pad(8);
        try self.need(8);
        const v = std.mem.readInt(u64, self.bytes[self.pos..][0..8], .little);
        self.pos += 8;
        return v;
    }

    fn readBytes(self: *Decoder, n: usize) Error![]const u8 {
        try self.need(n);
        const s = self.bytes[self.pos .. self.pos + n];
        self.pos += n;
        return s;
    }

    fn readString(self: *Decoder) Error![]const u8 {
        try self.pad(4);
        const len = try self.readU32();
        const s = try self.readBytes(len);
        if (try self.readByte() != 0) return error.MissingNul;
        return s;
    }

    fn readSignature(self: *Decoder) Error![]const u8 {
        try self.pad(1);
        const len = try self.readByte();
        const s = try self.readBytes(len);
        if (try self.readByte() != 0) return error.MissingNul;
        return s;
    }

    fn readValue(self: *Decoder, sig: []const u8) Error!Value {
        const end_i = try completeTypeEnd(sig, 0);
        if (end_i != sig.len) return error.InvalidSignature;
        return self.readValueUnchecked(sig);
    }

    fn readValueUnchecked(self: *Decoder, sig: []const u8) Error!Value {
        const c = sig[0];
        switch (c) {
            'y' => {
                try self.pad(1);
                return .{ .byte = try self.readByte() };
            },
            'b' => {
                try self.pad(4);
                const v = try self.readU32();
                if (v > 1) return error.InvalidBoolean;
                return .{ .boolean = v == 1 };
            },
            'n' => {
                try self.pad(2);
                return .{ .int16 = @bitCast(try self.readU16()) };
            },
            'q' => {
                try self.pad(2);
                return .{ .uint16 = try self.readU16() };
            },
            'i' => {
                try self.pad(4);
                return .{ .int32 = @bitCast(try self.readU32()) };
            },
            'u' => {
                try self.pad(4);
                return .{ .uint32 = try self.readU32() };
            },
            'x' => {
                try self.pad(8);
                return .{ .int64 = @bitCast(try self.readU64()) };
            },
            't' => {
                try self.pad(8);
                return .{ .uint64 = try self.readU64() };
            },
            'd' => {
                try self.pad(8);
                return .{ .double = @bitCast(try self.readU64()) };
            },
            's' => return .{ .string = try self.readString() },
            'o' => return .{ .object_path = try self.readString() },
            'g' => return .{ .signature = try self.readSignature() },
            'a' => {
                try self.pad(4);
                const byte_len: usize = try self.readU32();
                const elem_sig = sig[1..];
                const elem_end = try completeTypeEnd(sig, 1);
                if (elem_end != sig.len) return error.InvalidSignature;
                try self.pad(try alignmentOfSignature(elem_sig));
                if (byte_len > self.end - self.pos) return error.Truncated;
                const data_end = self.pos + byte_len;
                var items: std.ArrayList(Value) = .empty;
                while (self.pos < data_end) {
                    const outer_end = self.end;
                    self.end = data_end;
                    const item = self.readValueUnchecked(elem_sig) catch |err| {
                        self.end = outer_end;
                        return err;
                    };
                    self.end = outer_end;
                    try items.append(self.gpa, item);
                }
                if (self.pos != data_end) return error.InvalidBody;
                return .{ .array = .{
                    .element_signature = elem_sig,
                    .items = try items.toOwnedSlice(self.gpa),
                } };
            },
            '(' => {
                try self.pad(8);
                const inner = sig[1 .. sig.len - 1];
                var fields: std.ArrayList(Value) = .empty;
                var i: usize = 0;
                while (i < inner.len) {
                    const fe = try completeTypeEnd(inner, i);
                    try fields.append(self.gpa, try self.readValueUnchecked(inner[i..fe]));
                    i = fe;
                }
                return .{ .struct_value = .{ .fields = try fields.toOwnedSlice(self.gpa) } };
            },
            'v' => {
                const inner_sig = try self.readSignature();
                const inner_end = try completeTypeEnd(inner_sig, 0);
                if (inner_end != inner_sig.len) return error.InvalidSignature;
                const inner = try self.readValueUnchecked(inner_sig);
                const p = try self.gpa.create(Value);
                p.* = inner;
                return .{ .variant = p };
            },
            '{' => {
                try self.pad(8);
                const inner = sig[1 .. sig.len - 1];
                const key_end = try completeTypeEnd(inner, 0);
                if (key_end >= inner.len or !isBasicType(inner[0])) return error.InvalidSignature;
                const key_sig = inner[0..key_end];
                const val_sig = inner[key_end..];
                const val_end = try completeTypeEnd(val_sig, 0);
                if (val_end != val_sig.len) return error.InvalidSignature;
                const key = try self.readValueUnchecked(key_sig);
                const val = try self.readValueUnchecked(val_sig);
                const p = try self.gpa.create(DictEntry);
                p.* = .{ .key = key, .value = val };
                return .{ .dict_entry = p };
            },
            else => return error.UnsupportedType,
        }
    }
};

/// Decodes one complete message from `bytes`. The message must occupy exactly
/// `bytes.len` bytes (leading bytes of a stream buffer can be sliced by the
/// caller). Arrays, variants and dict entries are allocated from `arena`;
/// strings and signatures borrow from `bytes`.
pub fn decode(arena: Allocator, bytes: []const u8) (Error || Allocator.Error)!Message {
    if (bytes.len < 16) return error.Truncated;
    if (bytes[0] != 'l') return error.UnsupportedEndian;
    if (bytes[3] != 1) return error.UnsupportedVersion;

    const msg_type: MessageType = switch (bytes[1]) {
        1 => .method_call,
        2 => .method_return,
        3 => .@"error",
        4 => .signal,
        else => return error.InvalidMessageType,
    };
    const flags: Flags = @fromBackingInt(bytes[2]);
    const body_len: usize = std.mem.readInt(u32, bytes[4..][0..4], .little);
    const serial: u32 = std.mem.readInt(u32, bytes[8..][0..4], .little);
    if (serial == 0) return error.InvalidSerial;
    const fields_len: usize = std.mem.readInt(u32, bytes[12..][0..4], .little);

    const fields_start: usize = 16;
    const fields_end = fields_start + fields_len;
    if (fields_end > bytes.len or fields_end < fields_start) return error.Truncated;
    const body_start = std.mem.alignForward(usize, fields_end, 8);
    if (body_start > bytes.len or body_len > bytes.len - body_start) return error.Truncated;
    const body_end = body_start + body_len;
    if (body_end != bytes.len) return error.InvalidBody;

    var msg: Message = .{ .msg_type = msg_type, .flags = flags, .serial = serial };
    var body_sig: []const u8 = "";
    var dec: Decoder = .{ .gpa = arena, .bytes = bytes, .pos = fields_start, .end = fields_end };
    while (dec.pos < fields_end) {
        try dec.pad(8);
        if (dec.pos == fields_end) break;
        const code_byte = try dec.readByte();
        const field_sig = try dec.readSignature();
        const value = try dec.readValue(field_sig);
        switch (code_byte) {
            1 => msg.path = switch (value) {
                .object_path => |p| p,
                else => return error.InvalidHeaderField,
            },
            2 => msg.interface = switch (value) {
                .string => |s| s,
                else => return error.InvalidHeaderField,
            },
            3 => msg.member = switch (value) {
                .string => |s| s,
                else => return error.InvalidHeaderField,
            },
            4 => msg.error_name = switch (value) {
                .string => |s| s,
                else => return error.InvalidHeaderField,
            },
            5 => msg.reply_serial = switch (value) {
                .uint32 => |u| u,
                else => return error.InvalidHeaderField,
            },
            6 => msg.destination = switch (value) {
                .string => |s| s,
                else => return error.InvalidHeaderField,
            },
            7 => msg.sender = switch (value) {
                .string => |s| s,
                else => return error.InvalidHeaderField,
            },
            8 => body_sig = switch (value) {
                .signature => |s| s,
                else => return error.InvalidHeaderField,
            },
            9 => switch (value) {
                .uint32 => {},
                else => return error.InvalidHeaderField,
            },
            else => {}, // unknown header fields are ignored
        }
    }
    if (dec.pos != fields_end) return error.InvalidHeaderLength;
    try validateSignature(body_sig);

    if (body_sig.len == 0) {
        if (body_len != 0) return error.InvalidBody;
    } else {
        var bdec: Decoder = .{ .gpa = arena, .bytes = bytes, .pos = body_start, .end = body_end };
        var body: std.ArrayList(Value) = .empty;
        var i: usize = 0;
        while (i < body_sig.len) {
            const e = try completeTypeEnd(body_sig, i);
            try body.append(arena, try bdec.readValueUnchecked(body_sig[i..e]));
            i = e;
        }
        if (bdec.pos != body_end) return error.InvalidBody;
        msg.body = try body.toOwnedSlice(arena);
    }
    return msg;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn initTestArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(testing.allocator);
}

fn expectString(v: Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => error.NotAString,
    };
}

fn expectVariant(v: Value) !Value {
    return switch (v) {
        .variant => |inner| inner.*,
        else => error.NotAVariant,
    };
}

fn expectDictValue(dict: Value, key: []const u8) !Value {
    const arr = switch (dict) {
        .array => |a| a,
        else => return error.NotAnArray,
    };
    for (arr.items) |item| {
        const entry = switch (item) {
            .dict_entry => |d| d,
            else => return error.NotADictEntry,
        };
        const k = try expectString(entry.key);
        if (std.mem.eql(u8, k, key)) return entry.value;
    }
    return error.KeyNotFound;
}

test "method call with no body round trips" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const encoded = try encode(arena, .{
        .msg_type = .method_call,
        .serial = 1,
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "Hello",
        .destination = "org.freedesktop.DBus",
    });

    try testing.expectEqual(@as(u8, 'l'), encoded[0]);
    try testing.expectEqual(@as(u8, 1), encoded[1]);
    try testing.expectEqual(@as(u8, 0), encoded[2]);
    try testing.expectEqual(@as(u8, 1), encoded[3]);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, encoded[8..][0..4], .little));
    try testing.expectEqual(@as(usize, 0), std.mem.readInt(u32, encoded[4..][0..4], .little));

    const msg = try decode(arena, encoded);
    try testing.expectEqual(MessageType.method_call, msg.msg_type);
    try testing.expectEqual(@as(u32, 1), msg.serial);
    try testing.expectEqualStrings("/org/freedesktop/DBus", msg.path.?);
    try testing.expectEqualStrings("org.freedesktop.DBus", msg.interface.?);
    try testing.expectEqualStrings("Hello", msg.member.?);
    try testing.expectEqualStrings("org.freedesktop.DBus", msg.destination.?);
    try testing.expect(msg.reply_serial == null);
    try testing.expectEqual(@as(usize, 0), msg.body.len);
}

test "method return with string body" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msg_out: Message = .{
        .msg_type = .method_return,
        .serial = 2,
        .reply_serial = 1,
        .destination = ":1.42",
        .body = &.{.{ .string = ":1.42" }},
    };
    const encoded = try encode(arena, msg_out);
    const msg = try decode(arena, encoded);

    try testing.expectEqual(MessageType.method_return, msg.msg_type);
    try testing.expectEqual(@as(u32, 1), msg.reply_serial.?);
    try testing.expectEqualStrings(":1.42", msg.destination.?);
    try testing.expectEqual(@as(usize, 1), msg.body.len);
    try testing.expectEqualStrings(":1.42", try expectString(msg.body[0]));
}

test "signal with three strings (NameOwnerChanged)" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const encoded = try encode(arena, .{
        .msg_type = .signal,
        .serial = 7,
        .path = "/org/freedesktop/DBus",
        .interface = "org.freedesktop.DBus",
        .member = "NameOwnerChanged",
        .body = &.{
            .{ .string = "org.kde.StatusNotifierWatcher" },
            .{ .string = ":1.5" },
            .{ .string = "" },
        },
    });
    const msg = try decode(arena, encoded);
    try testing.expectEqual(MessageType.signal, msg.msg_type);
    try testing.expectEqualStrings("NameOwnerChanged", msg.member.?);
    try testing.expectEqual(@as(usize, 3), msg.body.len);
    try testing.expectEqualStrings("org.kde.StatusNotifierWatcher", try expectString(msg.body[0]));
    try testing.expectEqualStrings(":1.5", try expectString(msg.body[1]));
    try testing.expectEqualStrings("", try expectString(msg.body[2]));
}

test "primitives and alignment" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const body = [_]Value{
        .{ .byte = 0x7f },
        .{ .boolean = true },
        .{ .int16 = -1234 },
        .{ .uint16 = 65000 },
        .{ .int32 = -100000 },
        .{ .uint32 = 4_000_000_000 },
        .{ .int64 = -9_000_000_000 },
        .{ .uint64 = 18_000_000_000 },
        .{ .double = 3.5 },
        .{ .string = "héllo" },
        .{ .object_path = "/a/b" },
        .{ .signature = "a{sv}" },
        .{ .string = "" },
    };
    const encoded = try encode(arena, .{
        .msg_type = .method_return,
        .serial = 9,
        .reply_serial = 3,
        .body = &body,
    });
    const msg = try decode(arena, encoded);
    try testing.expectEqual(@as(usize, body.len), msg.body.len);
    try testing.expectEqual(@as(u8, 0x7f), msg.body[0].byte);
    try testing.expectEqual(true, msg.body[1].boolean);
    try testing.expectEqual(@as(i16, -1234), msg.body[2].int16);
    try testing.expectEqual(@as(u16, 65000), msg.body[3].uint16);
    try testing.expectEqual(@as(i32, -100000), msg.body[4].int32);
    try testing.expectEqual(@as(u32, 4_000_000_000), msg.body[5].uint32);
    try testing.expectEqual(@as(i64, -9_000_000_000), msg.body[6].int64);
    try testing.expectEqual(@as(u64, 18_000_000_000), msg.body[7].uint64);
    try testing.expectEqual(@as(f64, 3.5), msg.body[8].double);
    try testing.expectEqualStrings("héllo", try expectString(msg.body[9]));
    try testing.expectEqualStrings("/a/b", msg.body[10].object_path);
    try testing.expectEqualStrings("a{sv}", msg.body[11].signature);
    try testing.expectEqualStrings("", try expectString(msg.body[12]));
}

test "a{sv} dictionary with variant values, including empty arrays" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const entries = [_]Value{
        try makeDictEntry(arena, .{ .string = "Category" }, try makeVariant(arena, .{ .string = "SystemServices" })),
        try makeDictEntry(arena, .{ .string = "ItemIsMenu" }, try makeVariant(arena, .{ .boolean = false })),
        try makeDictEntry(arena, .{ .string = "WindowId" }, try makeVariant(arena, .{ .int32 = 0 })),
        try makeDictEntry(arena, .{ .string = "IconPixmap" }, try makeVariant(arena, .{
            .array = .{ .element_signature = "(iiay)", .items = &.{} },
        })),
    };
    const dict: Value = .{ .array = .{ .element_signature = "{sv}", .items = &entries } };
    const encoded = try encode(arena, .{
        .msg_type = .method_return,
        .serial = 11,
        .reply_serial = 10,
        .body = &.{dict},
    });
    try testing.expectEqualStrings("a{sv}", try signatureOf(arena, dict));

    const msg = try decode(arena, encoded);
    try testing.expectEqual(@as(usize, 1), msg.body.len);
    try testing.expectEqualStrings("SystemServices", try expectString(try expectVariant(try expectDictValue(msg.body[0], "Category"))));
    const menu = try expectVariant(try expectDictValue(msg.body[0], "ItemIsMenu"));
    try testing.expectEqual(false, menu.boolean);
    const win = try expectVariant(try expectDictValue(msg.body[0], "WindowId"));
    try testing.expectEqual(@as(i32, 0), win.int32);
    const pixmaps = try expectVariant(try expectDictValue(msg.body[0], "IconPixmap"));
    try testing.expectEqual(@as(usize, 0), pixmaps.array.items.len);
    try testing.expectEqualStrings("(iiay)", pixmaps.array.element_signature);
}

test "pixmap array a(iiay) and tooltip struct (sa(iiay)sv)" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const pixels = [_]Value{
        .{ .byte = 1 }, .{ .byte = 2 }, .{ .byte = 3 }, .{ .byte = 4 },
    };
    const pixmap = Value{ .struct_value = .{ .fields = &.{
        .{ .int32 = 2 },
        .{ .int32 = 2 },
        .{ .array = .{ .element_signature = "y", .items = &pixels } },
    } } };
    const pixmaps = [_]Value{pixmap};
    const tooltip = Value{ .struct_value = .{ .fields = &.{
        .{ .string = "Syncthing" },
        .{ .array = .{ .element_signature = "(iiay)", .items = &pixmaps } },
        .{ .string = "In sync" },
        try makeVariant(arena, .{ .string = "" }),
    } } };
    try testing.expectEqualStrings("(sa(iiay)sv)", try signatureOf(arena, tooltip));

    const encoded = try encode(arena, .{
        .msg_type = .method_return,
        .serial = 12,
        .reply_serial = 11,
        .body = &.{tooltip},
    });
    const msg = try decode(arena, encoded);
    const fields = msg.body[0].struct_value.fields;
    try testing.expectEqual(@as(usize, 4), fields.len);
    try testing.expectEqualStrings("Syncthing", try expectString(fields[0]));
    const arr = fields[1].array;
    try testing.expectEqual(@as(usize, 1), arr.items.len);
    const pfields = arr.items[0].struct_value.fields;
    try testing.expectEqual(@as(i32, 2), pfields[0].int32);
    try testing.expectEqual(@as(i32, 2), pfields[1].int32);
    try testing.expectEqual(@as(usize, 4), pfields[2].array.items.len);
    try testing.expectEqual(@as(u8, 3), pfields[2].array.items[2].byte);
    try testing.expectEqualStrings("In sync", try expectString(fields[2]));
    try testing.expectEqualStrings("", try expectString(try expectVariant(fields[3])));
}

test "arrays of integers and bytes" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const nums = [_]Value{
        .{ .uint32 = 1 }, .{ .uint32 = 2 }, .{ .uint32 = 3 },
    };
    const body = [_]Value{
        .{ .array = .{ .element_signature = "u", .items = &nums } },
        .{ .array = .{ .element_signature = "y", .items = &.{} } },
    };
    const encoded = try encode(arena, .{
        .msg_type = .method_return,
        .serial = 13,
        .reply_serial = 1,
        .body = &body,
    });
    const msg = try decode(arena, encoded);
    try testing.expectEqual(@as(usize, 3), msg.body[0].array.items.len);
    try testing.expectEqual(@as(u32, 2), msg.body[0].array.items[1].uint32);
    try testing.expectEqual(@as(usize, 0), msg.body[1].array.items.len);
    try testing.expectEqualStrings("y", msg.body[1].array.element_signature);
}

test "raw bytes encode as ay and decode as a byte array" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw = [_]u8{ 0, 1, 2, 255 };
    const fields = [_]Value{
        .{ .int32 = 2 },
        .{ .int32 = 2 },
        .{ .bytes = &raw },
    };
    const pixmap = Value{ .struct_value = .{ .fields = &fields } };
    try testing.expectEqualStrings("(iiay)", try signatureOf(arena, pixmap));

    const encoded = try encode(arena, .{
        .msg_type = .method_return,
        .serial = 14,
        .reply_serial = 1,
        .body = &.{pixmap},
    });
    const msg = try decode(arena, encoded);
    const decoded_fields = msg.body[0].struct_value.fields;
    try testing.expectEqual(@as(i32, 2), decoded_fields[0].int32);
    const arr = decoded_fields[2].array;
    try testing.expectEqualStrings("y", arr.element_signature);
    try testing.expectEqual(@as(usize, 4), arr.items.len);
    try testing.expectEqual(@as(u8, 0), arr.items[0].byte);
    try testing.expectEqual(@as(u8, 255), arr.items[3].byte);
}

test "error message fields" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const encoded = try encode(arena, .{
        .msg_type = .@"error",
        .serial = 20,
        .reply_serial = 19,
        .error_name = "org.freedesktop.DBus.Error.UnknownMethod",
        .destination = ":1.3",
        .body = &.{.{ .string = "no such method" }},
    });
    const msg = try decode(arena, encoded);
    try testing.expect(msg.isError());
    try testing.expectEqual(@as(u32, 19), msg.reply_serial.?);
    try testing.expectEqualStrings("org.freedesktop.DBus.Error.UnknownMethod", msg.error_name.?);
    try testing.expectEqualStrings("no such method", try expectString(msg.body[0]));
}

test "invalid messages are rejected" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const good = try encode(arena, .{
        .msg_type = .method_call,
        .serial = 1,
        .path = "/org/freedesktop/DBus",
        .member = "Hello",
    });

    try testing.expectError(error.Truncated, decode(arena, good[0..10]));
    try testing.expectError(error.Truncated, decode(arena, good[0 .. good.len - 1]));

    var bad_endian = try arena.dupe(u8, good);
    bad_endian[0] = 'B';
    try testing.expectError(error.UnsupportedEndian, decode(arena, bad_endian));

    var bad_version = try arena.dupe(u8, good);
    bad_version[3] = 2;
    try testing.expectError(error.UnsupportedVersion, decode(arena, bad_version));

    var bad_type = try arena.dupe(u8, good);
    bad_type[1] = 9;
    try testing.expectError(error.InvalidMessageType, decode(arena, bad_type));

    var zero_serial = try arena.dupe(u8, good);
    std.mem.writeInt(u32, zero_serial[8..][0..4], 0, .little);
    try testing.expectError(error.InvalidSerial, decode(arena, zero_serial));

    // Trailing bytes after the body are rejected.
    var with_extra = try arena.alloc(u8, good.len + 1);
    @memcpy(with_extra[0..good.len], good);
    with_extra[good.len] = 0;
    try testing.expectError(error.InvalidBody, decode(arena, with_extra));

    // A boolean body with value 2 is invalid.
    const enc = try encode(arena, .{
        .msg_type = .method_return,
        .serial = 5,
        .reply_serial = 1,
        .body = &.{.{ .boolean = true }},
    });
    const bad_bool = try arena.dupe(u8, enc);
    // Body is the last 4 bytes (aligned): change 1 to 2.
    std.mem.writeInt(u32, bad_bool[bad_bool.len - 4 ..][0..4], 2, .little);
    try testing.expectError(error.InvalidBoolean, decode(arena, bad_bool));
}

test "signature derivation" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("y", try signatureOf(arena, .{ .byte = 1 }));
    try testing.expectEqualStrings("b", try signatureOf(arena, .{ .boolean = true }));
    try testing.expectEqualStrings("n", try signatureOf(arena, .{ .int16 = 1 }));
    try testing.expectEqualStrings("q", try signatureOf(arena, .{ .uint16 = 1 }));
    try testing.expectEqualStrings("i", try signatureOf(arena, .{ .int32 = 1 }));
    try testing.expectEqualStrings("u", try signatureOf(arena, .{ .uint32 = 1 }));
    try testing.expectEqualStrings("x", try signatureOf(arena, .{ .int64 = 1 }));
    try testing.expectEqualStrings("t", try signatureOf(arena, .{ .uint64 = 1 }));
    try testing.expectEqualStrings("d", try signatureOf(arena, .{ .double = 1.0 }));
    try testing.expectEqualStrings("s", try signatureOf(arena, .{ .string = "x" }));
    try testing.expectEqualStrings("o", try signatureOf(arena, .{ .object_path = "/x" }));
    try testing.expectEqualStrings("g", try signatureOf(arena, .{ .signature = "s" }));
    try testing.expectEqualStrings("ai", try signatureOf(arena, .{ .array = .{ .element_signature = "i", .items = &.{} } }));
    try testing.expectEqualStrings("ay", try signatureOf(arena, .{ .bytes = "\x01\x02" }));
    try testing.expectEqualStrings("(is)", try signatureOf(arena, .{ .struct_value = .{ .fields = &.{ .{ .int32 = 1 }, .{ .string = "x" } } } }));
    try testing.expectEqualStrings("v", try signatureOf(arena, try makeVariant(arena, .{ .string = "x" })));
    try testing.expectEqualStrings("{sv}", try signatureOf(arena, try makeDictEntry(arena, .{ .string = "k" }, try makeVariant(arena, .{ .string = "v" }))));
}

test "encode rejects malformed messages" {
    var arena_state = initTestArena();
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.InvalidMessage, encode(arena, .{ .msg_type = .method_call, .serial = 0, .path = "/x", .member = "M" }));
    try testing.expectError(error.InvalidMessage, encode(arena, .{ .msg_type = .method_call, .serial = 1, .member = "M" }));
    try testing.expectError(error.InvalidMessage, encode(arena, .{ .msg_type = .method_call, .serial = 1, .path = "/x" }));
    try testing.expectError(error.InvalidMessage, encode(arena, .{ .msg_type = .method_return, .serial = 1 }));
    try testing.expectError(error.InvalidMessage, encode(arena, .{ .msg_type = .@"error", .serial = 1, .reply_serial = 2 }));
    try testing.expectError(error.InvalidMessage, encode(arena, .{ .msg_type = .signal, .serial = 1, .path = "/x", .interface = "a.b" }));
}

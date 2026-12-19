# Zig 0.17 patterns

Zig 0.16/0.17 moved I/O into a `std.Io` interface and reshaped several core APIs. Most Zig code
found online predates that, so memory and old examples are unreliable. This file records what
this project uses, verified against the compiler and standard library installed on the
development machine.

## Authority order

When sources disagree: the installed std source → a probe compiled with `zig test` → this file
and the references below → release notes → memory.

```
zig version                          # 0.17.1
zig env                              # .std_dir is the std source; read it before using an API
zig test tools/zig_probe.zig         # exercises the APIs listed below
```

Every std API used in new code is checked in `std_dir` or by a probe first. Do not write Zig
from memory for I/O, allocation, containers, formatting, threads, or `build.zig`.

## References

* [Zig 0.17.0 release notes](https://ziglang.org/download/0.17.0/release-notes.html)
* [Zig 0.17 for AI agents](https://gist.github.com/shreeve/57a74df35e17dacb30dcaa5d5164a27f) —
  the most detailed reference; every snippet compiled with 0.17.0/0.17.1, with silent traps,
  an error decoder and a migration playbook.
* [zigcc/skills: Zig 0.17.0 programming guide](https://github.com/zigcc/skills/blob/main/zig-0-17/SKILL.md)
* [0.17.1 std API docs mirror](https://izrino.github.io/zig-docs/en/0.17.1/std/)
* [Zero to Systems: porting guide 0.15 → 0.17](https://pragmaticarun.github.io/zig-zero-to-systems/appendix/porting.html)

## Old reflexes and their 0.17 replacements

| From memory (≤0.15/0.16) | Zig 0.17 |
|---|---|
| `pub fn main() !void`, `argsAlloc` | `pub fn main(init: std.process.Init) !void`; `try init.minimal.args.toSlice(init.arena.allocator())` |
| `init.environ_map` not used; `std.posix.getenv` | `init.environ_map.get("NAME")` (pass the map down) |
| `std.heap.GeneralPurposeAllocator` / `DebugAllocator` | `init.gpa` (a `SafeAllocator` in Debug), `init.arena.allocator()`, or `std.heap.SafeAllocator.init(page_allocator, .{})` |
| `std.io.getStdOut().writer()` | `var w = std.Io.File.stdout().writerStreaming(io, &buf); const out = &w.interface;` |
| `std.fs.cwd()`, `std.fs.File`, `file.close()` | `std.Io.Dir.cwd()`, `std.Io.File`, `file.close(io)`; nearly every call takes `io` |
| `std.net` | `std.Io.net` (`UnixAddress`, `IpAddress`, `Stream`) |
| `std.time.milliTimestamp()` / `std.Thread.sleep` | `std.Io.Clock.real.now(io).toMilliseconds()`, `try io.sleep(.fromMilliseconds(n), .awake)` |
| `std.Thread.Mutex` / `Condition` | `std.Io.Mutex`, `std.Io.Condition`; `m.lockUncancelable(io)`, `m.unlock(io)` |
| `std.process.Child.init` / `run` | `std.process.spawn(io, .{ .argv = … })`, `std.process.run(gpa, io, .{ .argv = … })` |
| `std.ArrayList(T).init(gpa)` | `var list: std.ArrayList(T) = .empty;` and pass `gpa` per call |
| `list.getLast()` / `getLastOrNull()` | `list.last().?` / `list.last()` |
| `std.fmt.allocPrint(gpa, …)` | `try gpa.print(…)` |
| `std.fmt.bufPrint(&buf, …)` | `try std.mem.print(&buf, …)` |
| `gpa.dupeZ(u8, s)` | `try gpa.dupeSentinel(u8, s, 0)` |
| `std.mem.trimLeft/trimRight`, `indexOf*` | `trimStart/trimEnd`, `find*` |
| `[_]u8{0} ** n` | `const a: [n]u8 = @splat(0);` |
| `@intFromEnum` / `@enumFromInt` | `@backingInt` / `@fromBackingInt` |
| `std.fmt.allocPrint`-style `errdefer |err|` | capture with `catch |err|` at the call site |
| `std.builtin`, `builtin.os`, `builtin.cpu` | `std.lang`, `builtin.target.os`, `builtin.target.cpu` |
| `.Debug`, `.ReleaseSafe`, `.ReleaseFast` | `.debug`, `.safe`, `.fast`, `.small` |
| `b.args` + `run.addArgs` | `run.addPassthruArgs()` |
| `@typeInfo(T).@"struct".fields` | `field_names`, `field_types`, `field_attrs` (struct-of-arrays) |

## Patterns this project uses (verified on 0.17.1)

### Entry point, stdout, args, env

```zig
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();               // one-shot CLI allocations
    const args = try init.minimal.args.toSlice(arena);
    const env = init.environ_map.get("DBUS_SESSION_BUS_ADDRESS");

    var buf: [4096]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    const out = &fw.interface;                          // take the address, never copy
    try out.print("{s}\n", .{args[0]});
    try out.flush();                                    // nothing is written until flush
}
```

* Use `writerStreaming` for stdout/stderr/pipes; `file.writer(io, &buf)` is positional.
* The process is long-running: use `init.gpa` (leak-checked in Debug/ReleaseSafe) and fix leaks.
  `init.arena` is threadsafe and process-lifetime.
* `std.debug.print` writes straight to stderr; use it for diagnostics only.

### Runtime log level via `std_options`

```zig
var level: std.log.Level = .info;

fn logFn(comptime lvl: std.log.Level, comptime scope: @EnumLiteral(), comptime fmt: []const u8, args: anytype) void {
    if (@intFromEnum(lvl) > @intFromEnum(level)) return;   // err=0 … debug=3
    std.log.defaultLog(lvl, scope, fmt, args);
}
pub const std_options: std.Options = .{ .logFn = logFn };
```

### Threads, mutexes, sleep, clocks

```zig
const t = try std.Thread.spawn(.{ .stack_size = 1 << 20 }, worker, .{io, arg});
t.detach();                                  // or t.join()

var m: std.Io.Mutex = .init;
m.lockUncancelable(io);                      // lock(io) returns Cancelable!void
defer m.unlock(io);

try io.sleep(.fromMilliseconds(250), .awake);
const t0 = std.Io.Clock.awake.now(io);       // monotonic
const elapsed_ns = t0.untilNow(io, .awake).toNanoseconds();
const wall_ms = std.Io.Clock.real.now(io).toMilliseconds();
```

`init.io` (an `Io.Threaded`) is thread-safe and can be passed to raw OS threads. Do not use
`std.Io.Threaded.global_single_threaded.io()` for network/process work (its allocator fails).

### Signals

```zig
fn onTerm(_: std.posix.SIG) callconv(.c) void { /* set an atomic flag */ }

const act: std.posix.Sigaction = .{
    .handler = .{ .handler = onTerm },
    .mask = std.posix.sigemptyset(),
    .flags = 0,
};
std.posix.sigaction(std.posix.SIG.TERM, &act, null);
```

The handler parameter type is `std.posix.SIG`, not `c_int`.

### Unix sockets and poll (D-Bus transport)

```zig
const ua = try std.Io.net.UnixAddress.init("/run/user/1000/bus");  // "unix:path=…" parsed by us
var stream = try ua.connect(io);
defer stream.close(io);

var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
const ready = try std.posix.poll(&fds, timeout_ms);

var rbuf: [4096]u8 = undefined;
var sr = stream.reader(io, &rbuf);
const bytes = try sr.interface.takeArray(n);        // buffered read; sr.interface is *Io.Reader

var wbuf: [4096]u8 = undefined;
var sw = stream.writer(io, &wbuf);
try sw.interface.writeAll(bytes);
try sw.interface.flush();
```

* `stream.read(io, &bufs)` takes `[][]u8` (a slice of mutable buffers), not `[]const []u8`.
* `poll` first; a read on a socket with no data blocks the thread.
* `Io.File.writeStreamingAll(io, bytes)` / `stream.writer` are the streaming write APIs.
* `std.os.linux.getuid()` / `getpid()` for the Linux session bus (this project targets Linux).

### HTTP client

```zig
var client: std.http.Client = .{ .allocator = gpa, .io = io };
defer client.deinit();

var body: std.Io.Writer.Allocating = .init(gpa);
defer body.deinit();
const res = try client.fetch(.{
    .location = .{ .url = "http://127.0.0.1:8384/rest/system/status" },
    .method = .GET,
    .extra_headers = &.{.{ .name = "X-API-Key", .value = key }},
    .response_writer = &body.writer,                // `writer` is a field, take its address
});
const status = @intFromEnum(res.status);
const text = body.written();                        // borrowed; valid until the next write
```

`fetch` returns `FetchResult{ .status }`; the body is whatever `response_writer` received. Map
`error.ConnectionRefused` etc. to "Syncthing offline".

### HTTPS with Syncthing's self-signed certificate

Verified against a live `openssl s_server` using Syncthing's `https-cert.pem`/`https-key.pem`:

```zig
var client: std.http.Client = .{ .allocator = gpa, .io = io };
defer client.deinit();
const now = std.Io.Timestamp.now(io, .real);
client.now = now;   // REQUIRED before the first TLS request: stops the client from replacing
                    // the CA bundle with a system rescan, which would wipe our custom cert
try client.ca_bundle.addCertsFromFilePath(gpa, io, now, std.Io.Dir.cwd(), cert_path);
// then fetch as above with an https URL
```

Two further constraints discovered by probe:

* **Hostname verification is enforced** against the certificate's SAN/CN. Syncthing generates
  the GUI certificate for the machine hostname (here `nixos`), while the GUI listens on
  `127.0.0.1`. Connecting to `https://127.0.0.1:8384` therefore fails with
  `TlsInitializationFailed`. Connect to the configured address but verify against the cert's
  hostname using `connectTcpOptions(.{ .host = .{ .bytes = "127.0.0.1" }, .port = p,
  .protocol = .tls, .proxied_host = .{ .bytes = cert_hostname } })` and pass the returned
  connection via `client.request(..., .{ .connection = conn })`; this was verified to return
  HTTP 200 with the Syncthing certificate. (Read the SAN/CN from `https-cert.pem`, or simply
  use the URL host when the user configured a hostname.)
* `std.crypto.tls.Client` needs a read buffer of at least `tls.max_ciphertext_record_len`
  (16389 bytes); the HTTP client allocates its own buffers, so this only matters for raw TLS.

`resp.reader(&transfer_buf)` returns an `Io.Reader` directly (no `.interface` field); call
`reader.streamRemaining(&body.writer)` / `take*` on it.

### JSON

```zig
const Folder = struct { id: []const u8, label: []const u8 = "", paused: bool = false };
const parsed = try std.json.parseFromSlice([]Folder, gpa, text, .{ .ignore_unknown_fields = true });
defer parsed.deinit();

const dyn = try std.json.parseFromSlice(std.json.Value, gpa, text, .{});
defer dyn.deinit();
const v = dyn.value.object.get("key") orelse return error.MissingField;
switch (v) { .integer => |i| …, .string => |s| …, .bool => |b| …, else => {} }
```

Dynamic `Value` union tags used by Syncthing: `.object`, `.array`, `.string`, `.integer`,
`.float`, `.bool`, `.null`. `ObjectMap.get` returns `?Value`; `Value.array.items` is a slice.

### Processes

```zig
var child = try std.process.spawn(io, .{ .argv = &.{ "xdg-open", url }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
const term = try child.wait(io);        // Term; term.success()
```

To launch without blocking the tray thread, hand the `Child` value to a short-lived thread that
calls `wait` (copy `Child` by value; `wait` takes `&child` on the thread's local copy), then
`t.detach()`.

### Strings, formatting, containers

```zig
var buf: [64]u8 = undefined;
const s = try std.mem.print(&buf, "{s}={d} {t} {x}", .{ "k", 7, State.syncing, @as(u8, 255) });
const owned = try gpa.print("{d}", .{42});          defer gpa.free(owned);
const z = try gpa.dupeSentinel(u8, "hi", 0);        defer gpa.free(z);

var list: std.ArrayList(u8) = .empty;               defer list.deinit(gpa);
try list.print(gpa, "{d}", .{5});                   try list.append(gpa, '!');
const last = list.last();                           // ?u8; lastPtr() -> ?*u8

var map: std.StringHashMapUnmanaged(u32) = .empty;  defer map.deinit(gpa);
try map.put(gpa, "k", 1);                           _ = map.get("k");

const st: State = @fromBackingInt(0);               const raw: u8 = @backingInt(st);
const zeros: [4]u8 = @splat(0);
const k, const v = std.mem.cutScalar(u8, "key=value", '=').?;
```

Formatters: `{s}` strings, `{d}` integers, `{t}` enum/error tag, `{x}` hex, `{f}` calls a
`format` method (`pub fn format(self: T, w: *std.Io.Writer) std.Io.Writer.Error!void`),
`{any}` default struct rendering, `{?}` optionals, `{B}`/`{Bi}` byte sizes.

## Traps and gotchas

* **TLS CA bundle swap** (§HTTPS above): set `client.now` before adding custom certs, or the
  first `https` request replaces the bundle with a system rescan and drops them.
* **Unbalanced parentheses** produce `error: expected ';' after statement` at the end of the
  line — look at the previous expression, not the reported column.
* `std.mem.containsAtLeastScalar` swapped its last two arguments in 0.17 (element before
  minimum). Avoid or check by hand.
* `@hasDecl` is true only for `pub` declarations.
* `@bitCast` no longer accepts `extern struct`/`extern union`; `@bitCast` is on logical bits.
* `zig fmt` rewrites `@intFromEnum`/`@enumFromInt`. `zig fmt` refuses files that still contain
  `**` array repetition or `errdefer |err|`.
* No `///` doc comment before a `test` block (use `//`).
* Copying an `Io.File.Writer`/`Reader` or taking `.interface` by value breaks the vtable — pass
  `&w.interface`.
* `zig build test` can replay cached results; a green summary with no test count means nothing
  ran. Check `--summary all` or use a fresh cache when it matters.
* `zig build` configure results are cached; `build()` only re-runs when `build.zig` or `-D`
  options change.
* In tests use `std.testing.io` and `std.testing.allocator`; `std.testing.allocator` outside a
  test is a compile error.
* `std.crypto.Certificate.parse` can panic (index out of bounds) on malformed DER; only feed it
  a certificate you trust (for us, Syncthing's local `https-cert.pem`), and check the PEM
  markers/base64 before calling it.
* `std.process.spawn` on a missing executable returns `error.FileNotFound` but leaves the
  forked child as a zombie (it is not reaped). Resolve the executable path before spawning
  (check it with `std.Io.Dir.cwd().access`) or otherwise avoid spawning candidates that may not
  exist.
* A systemd user service on NixOS runs with a minimal `PATH` (coreutils/findutils/grep/sed/
  systemd) that lacks `/run/current-system/sw/bin` and the user profile. `xdg-open` and the
  browser `Exec=` command it runs both depend on `PATH`, so clicks silently fail from such a
  service. The NixOS-preferred fix for "unexpected env" is the XDG desktop portal: the portal
  service runs with the full desktop environment and resolves the default browser itself
  (`org.freedesktop.portal.OpenURI.OpenURI`; NixOS's patched `xdg-open` does this when
  `NIXOS_XDG_OPEN_USE_PORTAL=1` / `xdg.portal.xdgOpenUsePortal = true`). `Tray.launchGui` calls the
  portal directly over our D-Bus connection and falls back to `xdg-open`. Alternatively a NixOS
  unit can declare its runtime tools with `systemd.user.services.<name>.path`.

## build.zig conventions

* `optimize` tags are lowercase: `.debug`, `.safe`, `.fast`, `.small`.
* `run_cmd.addPassthruArgs()` forwards `zig build run -- args`; do not read `b.args`.
* `b.addRunArtifact(exe)`; `b.addTest(.{ .root_module = exe.root_module })`.
* `b.pathList(&.{ "src" })` for `b.addFmt(.{ .paths = … })`.

## Probe

`tools/zig_probe.zig` is a hermetic `zig test` file covering the APIs above: entry-point
libraries, writers, allocators, containers, JSON, processes, threads, mutexes, clocks, signals,
an in-process unix socket round trip with `poll`, and the HTTP client construction. Run it
whenever a Zig upgrade is considered:

```sh
zig test tools/zig_probe.zig
```

The TLS and D-Bus checks are network-dependent and live in this document rather than the probe:
they were verified against a local `openssl s_server` with Syncthing's certificate and against
the real session bus during planning.

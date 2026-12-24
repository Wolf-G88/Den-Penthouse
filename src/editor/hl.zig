//! Colours for code and Markdown. One small scanner covers most languages;
//! each is only a table entry. A line is scanned with the state the line
//! before it ended in.
const std = @import("std");

pub const Class = enum(u8) { none, comment, string, number, keyword, name, heading, strong, code, link, mark };
pub const State = enum(u8) { normal, block, triple_single, triple_double, backtick, fence, front };

pub const Lang = struct {
    name: []const u8,
    ext: []const u8 = "", // separated by spaces
    files: []const u8 = "",
    line: []const []const u8 = &.{},
    open: []const u8 = "",
    close: []const u8 = "",
    quotes: []const u8 = "\"'",
    triple: bool = false,
    ticks: bool = false, // `text` over several lines
    words: []const u8 = "",
    kind: enum { code, markdown, plain, ini, tags } = .code,
    any_case: bool = false,
    spaces: bool = true, // Tab puts in spaces when the file has no habit yet
};

pub const plain: Lang = .{ .name = "Plain text", .kind = .plain, .spaces = false };
pub const markdown: Lang = .{ .name = "Markdown", .ext = "md markdown mkd mdown mdwn mdx", .kind = .markdown };
const c_words = "auto break case char const continue default do double else enum extern float for goto if inline int long register return short signed sizeof static struct switch typedef union unsigned void volatile while bool true false NULL nullptr class public private protected virtual override namespace using template typename new delete this try catch throw constexpr explicit friend mutable operator noexcept static_cast include define ifdef ifndef endif pragma";
const js_words = "async await break case catch class const continue debugger default delete do else export extends finally for from function if import in instanceof let new of return static super switch this throw try typeof var void while yield true false null undefined interface type enum implements private public protected readonly as abstract namespace declare number string boolean any";

pub const all = [_]Lang{
    markdown,
    .{ .name = "Zig", .ext = "zig zon", .line = &.{"//"}, .words = "addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub resume return struct suspend switch test threadlocal try union unreachable usingnamespace var volatile while true false null undefined void bool type usize isize u8 u16 u32 u64 i8 i16 i32 i64 f32 f64" },
    .{ .name = "C", .ext = "c h", .line = &.{"//"}, .open = "/*", .close = "*/", .words = c_words },
    .{ .name = "C++", .ext = "cpp cc cxx hpp hh hxx ino", .line = &.{"//"}, .open = "/*", .close = "*/", .words = c_words },
    .{ .name = "C#", .ext = "cs", .line = &.{"//"}, .open = "/*", .close = "*/", .words = c_words ++ " string var foreach in is as null async await get set base interface sealed abstract readonly partial internal event" },
    .{ .name = "Java", .ext = "java kt kts scala groovy gradle", .line = &.{"//"}, .open = "/*", .close = "*/", .words = c_words ++ " abstract boolean byte extends final finally implements import instanceof interface native null package super synchronized throws transient fun val var when object data in is" },
    .{ .name = "JavaScript", .ext = "js mjs cjs jsx", .line = &.{"//"}, .open = "/*", .close = "*/", .ticks = true, .words = js_words },
    .{ .name = "TypeScript", .ext = "ts tsx", .line = &.{"//"}, .open = "/*", .close = "*/", .ticks = true, .words = js_words },
    .{ .name = "Rust", .ext = "rs", .line = &.{"//"}, .open = "/*", .close = "*/", .quotes = "\"", .words = "as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while bool char str u8 u16 u32 u64 usize i8 i16 i32 i64 isize f32 f64 String Vec Option Some None Ok Err Result" },
    .{ .name = "Go", .ext = "go", .line = &.{"//"}, .open = "/*", .close = "*/", .ticks = true, .words = "break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var true false nil string int bool byte error" },
    .{ .name = "Python", .ext = "py pyw pyi", .line = &.{"#"}, .triple = true, .words = "and as assert async await break class continue def del elif else except False finally for from global if import in is lambda None nonlocal not or pass raise return True try while with yield match case self" },
    .{ .name = "Shell", .ext = "sh bash zsh fish profile", .files = ".bashrc .bash_profile .bash_aliases .profile .zshrc .bash_logout PKGBUILD", .line = &.{"#"}, .words = "if then else elif fi case esac for while until do done in function return exit local export set unset shift source alias echo cd exec trap read test eval" },
    .{ .name = "PowerShell", .ext = "ps1 psm1", .line = &.{"#"}, .open = "<#", .close = "#>", .any_case = true, .words = "if else elseif foreach for while do switch function param return try catch finally throw begin process end in" },
    .{ .name = "Batch", .ext = "bat cmd", .line = &.{ "::", "rem ", "REM " }, .quotes = "\"", .any_case = true, .words = "echo off on set if else for in do goto call exit not exist pause start cd" },
    .{ .name = "Lua", .ext = "lua", .line = &.{"--"}, .open = "--[[", .close = "]]", .words = "and break do else elseif end false for function goto if in local nil not or repeat return then true until while" },
    .{ .name = "Ruby", .ext = "rb gemspec", .files = "Gemfile Rakefile", .line = &.{"#"}, .words = "alias and begin break case class def do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield require" },
    .{ .name = "Perl", .ext = "pl pm", .line = &.{"#"}, .words = "my our local sub if elsif else unless while until for foreach return use package last next die and or not qw" },
    .{ .name = "PHP", .ext = "php", .line = &.{ "//", "#" }, .open = "/*", .close = "*/", .words = "abstract and array as break case catch class const continue default do echo else elseif extends final for foreach function global if implements include interface namespace new null or private protected public require return static switch throw try use var while true false" },
    .{ .name = "SQL", .ext = "sql", .line = &.{"--"}, .open = "/*", .close = "*/", .any_case = true, .words = "select from where and or not insert into values update set delete create table drop alter index view join left right inner outer on as group by order having limit offset union all distinct primary key foreign references null default unique begin commit rollback case when then else end in like between exists is" },
    .{ .name = "JSON", .ext = "json jsonc json5 geojson webmanifest ipynb asmdef gltf", .line = &.{"//"}, .open = "/*", .close = "*/", .quotes = "\"", .words = "true false null" },
    .{ .name = "YAML", .ext = "yml yaml unity prefab mat asset meta anim controller", .line = &.{"#"}, .words = "true false null yes no", .kind = .ini },
    .{ .name = "TOML", .ext = "toml", .files = "Cargo.lock", .line = &.{"#"}, .triple = true, .words = "true false", .kind = .ini },
    .{ .name = "Settings", .ext = "ini conf cfg reg inf desktop service timer socket mount properties env list sources rules", .files = ".gitconfig .editorconfig .env fstab", .line = &.{ "#", ";" }, .quotes = "\"", .words = "true false yes no on off", .kind = .ini, .spaces = false },
    .{ .name = "HTML", .ext = "html htm xhtml vue svelte", .open = "<!--", .close = "-->", .kind = .tags },
    .{ .name = "XML", .ext = "xml svg xsl xsd plist rss qrc ui xaml csproj vcxproj props targets config resx kml gpx dae uxml", .open = "<!--", .close = "-->", .kind = .tags },
    .{ .name = "CSS", .ext = "css scss sass less", .open = "/*", .close = "*/", .words = "important media import from to not and" },
    .{ .name = "Makefile", .ext = "mk", .files = "Makefile makefile GNUmakefile", .line = &.{"#"}, .words = "ifeq ifneq ifdef ifndef else endif include define endef export", .spaces = false },
    .{ .name = "CMake", .ext = "cmake", .files = "CMakeLists.txt", .line = &.{"#"}, .any_case = true, .words = "if else elseif endif foreach endforeach function endfunction macro endmacro set project add_executable add_library target_link_libraries include find_package" },
    .{ .name = "Dockerfile", .ext = "dockerfile", .files = "Dockerfile Containerfile", .line = &.{"#"}, .words = "FROM RUN CMD LABEL EXPOSE ENV ADD COPY ENTRYPOINT VOLUME USER WORKDIR ARG AS" },
    .{ .name = "Assembly", .ext = "s asm nasm", .line = &.{ ";", "#", "//" }, .open = "/*", .close = "*/", .quotes = "\"", .any_case = true, .words = "mov lea push pop call ret jmp je jne jz jnz jg jge jl jle ja jb add sub mul imul div idiv inc dec and or xor not neg shl shr sar cmp test nop int syscall leave section segment global extern db dw dd dq equ ldr str ldp stp bl b adr adrp svc", .spaces = false },
    .{ .name = "Shader", .ext = "glsl vert frag geom comp hlsl fx shader cginc wgsl", .line = &.{"//"}, .open = "/*", .close = "*/", .words = "void bool int uint float half fixed double vec2 vec3 vec4 mat2 mat3 mat4 float2 float3 float4 float2x2 float3x3 float4x4 half3 half4 fixed4 sampler2D samplerCube Texture2D SamplerState struct in out inout uniform varying attribute layout const return if else for while do break continue discard switch case default true false Shader Properties SubShader Pass Tags CGPROGRAM ENDCG HLSLPROGRAM ENDHLSL pragma include define ifdef ifndef endif fn let var" },
    .{ .name = "Diff", .ext = "diff patch", .kind = .plain },
};

fn inList(l: []const u8, w: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, l, ' ');
    while (it.next()) |x| if (std.ascii.eqlIgnoreCase(x, w)) return true;
    return false;
}
/// The language of a file by its name, or by its first line.
pub fn of(name: []const u8, head: []const u8) *const Lang {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.');
    const ext = if (dot) |d| name[d + 1 ..] else "";
    for (&all) |*l| if (name.len > 0 and inList(l.files, name)) return l;
    if (ext.len > 0) for (&all) |*l| if (inList(l.ext, ext)) return l;
    if (std.mem.startsWith(u8, head, "#!")) {
        const f = head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
        for ([_][2][]const u8{ .{ "python", "py" }, .{ "node", "js" }, .{ "perl", "pl" }, .{ "ruby", "rb" }, .{ "lua", "lua" }, .{ "sh", "sh" } }) |p|
            if (std.mem.indexOf(u8, f, p[0]) != null) return named(p[1]).?;
    }
    if (std.mem.startsWith(u8, head, "<?xml")) return named("xml").?;
    return &plain;
}
/// By file ending or by name, as written after ``` in Markdown.
pub fn named(w: []const u8) ?*const Lang {
    if (w.len == 0) return null;
    for (&all) |*l| if (inList(l.ext, w) or std.ascii.eqlIgnoreCase(l.name, w)) return l;
    return null;
}

fn paint(out: ?[]Class, a: usize, b: usize, c: Class) void {
    if (out) |o| @memset(o[a..@min(b, o.len)], c);
}
fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
}

/// Scans one line. Fills `out`, as long as the line, when given.
pub fn scan(l: *const Lang, s: []const u8, st: State, out: ?[]Class) State {
    if (out) |o| @memset(o, .none);
    return switch (l.kind) {
        .plain => blk: {
            if (l.name[0] == 'D' and s.len > 0) paint(out, 0, s.len, switch (s[0]) {
                '+' => .string,
                '-' => .keyword,
                '@' => .number,
                else => .none,
            });
            break :blk .normal;
        },
        .markdown => mark(s, st, out),
        .tags => tags(l, s, st, out),
        else => code(l, s, st, out),
    };
}

fn code(l: *const Lang, s: []const u8, st0: State, out: ?[]Class) State {
    var i: usize = 0;
    var st = st0;
    // Finish what the line before left open.
    const until: []const u8 = switch (st) {
        .block => l.close,
        .triple_single => "'''",
        .triple_double => "\"\"\"",
        .backtick => "`",
        else => "",
    };
    if (until.len > 0) {
        const e = std.mem.indexOf(u8, s, until);
        i = if (e) |n| n + until.len else s.len;
        paint(out, 0, i, if (st == .block) .comment else .string);
        if (e == null) return st;
        st = .normal;
    }
    if (l.kind == .ini and i == 0) {
        const t = std.mem.trimLeft(u8, s, " \t-");
        const from = s.len - t.len;
        if (t.len > 0 and t[0] == '[') {
            const e = if (std.mem.lastIndexOfScalar(u8, s, ']')) |n| n + 1 else s.len;
            paint(out, from, e, .keyword);
            i = e;
        } else if (t.len > 0 and t[0] != '"' and !startsAny(l.line, t)) {
            if (std.mem.indexOfScalar(u8, t, if (l.name[0] == 'Y') ':' else '=')) |n| {
                paint(out, from, from + n, .name);
                i = from + n + 1;
            }
        }
    }
    outer: while (i < s.len) {
        const r = s[i..];
        if (l.open.len > 0 and std.mem.startsWith(u8, r, l.open)) {
            const e = std.mem.indexOfPos(u8, s, i + l.open.len, l.close) orelse {
                paint(out, i, s.len, .comment);
                return .block;
            };
            paint(out, i, e + l.close.len, .comment);
            i = e + l.close.len;
            continue;
        }
        // In shells and settings, # only starts a comment after a space.
        for (l.line) |c| if (std.mem.startsWith(u8, r, c) and (c.len > 1 or i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t' or (c[0] == '#' and l.triple))) {
            paint(out, i, s.len, .comment);
            break :outer;
        };
        if (l.triple) for ([_][]const u8{ "'''", "\"\"\"" }, [_]State{ .triple_single, .triple_double }) |q, t| if (std.mem.startsWith(u8, r, q)) {
            const e = std.mem.indexOfPos(u8, s, i + 3, q) orelse {
                paint(out, i, s.len, .string);
                return t;
            };
            paint(out, i, e + 3, .string);
            i = e + 3;
            continue :outer;
        };
        if (l.ticks and r[0] == '`') {
            const e = std.mem.indexOfScalarPos(u8, s, i + 1, '`') orelse {
                paint(out, i, s.len, .string);
                return .backtick;
            };
            paint(out, i, e + 1, .string);
            i = e + 1;
            continue;
        }
        if (std.mem.indexOfScalar(u8, l.quotes, r[0]) != null) {
            var e = i + 1;
            while (e < s.len and s[e] != r[0]) e += if (s[e] == '\\') 2 else 1;
            if (e < s.len or r[0] == '"') {
                e = @min(e + 1, s.len);
                // A quoted name in front of a colon is a key.
                const after = std.mem.trimLeft(u8, s[e..], " ");
                const key = l.name[0] == 'J' and l.name[1] == 'S' and after.len > 0 and after[0] == ':';
                paint(out, i, e, if (key) .name else .string);
                i = e;
            } else i += 1; // an apostrophe
            continue;
        }
        if (isWord(r[0])) {
            var e = i;
            while (e < s.len and (isWord(s[e]) or (std.ascii.isDigit(r[0]) and s[e] == '.'))) e += 1;
            const w = s[i..e];
            if (std.ascii.isDigit(w[0])) paint(out, i, e, .number) else if (out != null) {
                if (isKey(l, w)) paint(out, i, e, .keyword) else if (e < s.len and s[e] == '(') paint(out, i, e, .name);
            }
            i = e;
            continue;
        }
        i += 1;
    }
    return st;
}
fn startsAny(l: []const []const u8, s: []const u8) bool {
    for (l) |c| if (std.mem.startsWith(u8, s, c)) return true;
    return false;
}
fn isKey(l: *const Lang, w: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, l.words, ' ');
    while (it.next()) |x| {
        if (x.len == w.len and (std.mem.eql(u8, x, w) or (l.any_case and std.ascii.eqlIgnoreCase(x, w)))) return true;
    }
    return false;
}

fn tags(l: *const Lang, s: []const u8, st: State, out: ?[]Class) State {
    var i: usize = 0;
    if (st == .block) {
        const e = std.mem.indexOf(u8, s, l.close) orelse {
            paint(out, 0, s.len, .comment);
            return .block;
        };
        i = e + l.close.len;
        paint(out, 0, i, .comment);
    }
    while (i < s.len) {
        if (std.mem.startsWith(u8, s[i..], l.open)) {
            const e = std.mem.indexOfPos(u8, s, i, l.close) orelse {
                paint(out, i, s.len, .comment);
                return .block;
            };
            paint(out, i, e + l.close.len, .comment);
            i = e + l.close.len;
        } else if (s[i] == '<') {
            var e = i + 1;
            while (e < s.len and (isWord(s[e]) or std.mem.indexOfScalar(u8, "/?!:-", s[e]) != null)) e += 1;
            paint(out, i, e, .keyword);
            i = e;
        } else if (s[i] == '"') {
            const e = if (std.mem.indexOfScalarPos(u8, s, i + 1, '"')) |n| n + 1 else s.len;
            paint(out, i, e, .string);
            i = e;
        } else {
            if (s[i] == '>') paint(out, i, i + 1, .keyword);
            if (s[i] == '=' and out != null) {
                var a = i;
                while (a > 0 and (isWord(s[a - 1]) or s[a - 1] == '-' or s[a - 1] == ':')) a -= 1;
                paint(out, a, i, .name);
            }
            i += 1;
        }
    }
    return .normal;
}

fn mark(s: []const u8, st: State, out: ?[]Class) State {
    const t = std.mem.trimLeft(u8, s, " ");
    const fence = std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~");
    if (st == .fence or fence) {
        paint(out, 0, s.len, .code);
        return if (fence == (st == .fence)) .normal else .fence;
    }
    if (out == null) return .normal;
    const in = s.len - t.len;
    var i: usize = in;
    if (t.len == 0) return .normal;
    if (t[0] == '#') {
        const n = std.mem.indexOfNone(u8, t, "#") orelse t.len;
        if (n <= 6 and (n == t.len or t[n] == ' ')) {
            paint(out, 0, s.len, .heading);
            return .normal;
        }
    }
    if (t[0] == '>') {
        paint(out, in, in + 1, .mark);
        i += 1;
    } else if (t.len > 1 and std.mem.indexOfScalar(u8, "-*+", t[0]) != null and t[1] == ' ') {
        paint(out, in, in + 1, .mark);
        i += 2;
    } else if (std.ascii.isDigit(t[0])) {
        const n = std.mem.indexOfNone(u8, t, "0123456789") orelse t.len;
        if (n + 1 < t.len and (t[n] == '.' or t[n] == ')') and t[n + 1] == ' ') {
            paint(out, in, in + n + 1, .mark);
            i += n + 2;
        }
    }
    while (i < s.len) {
        const c = s[i];
        if (c == '\\') {
            i += 2;
        } else if (c == '`') {
            const e = if (std.mem.indexOfScalarPos(u8, s, i + 1, '`')) |n| n + 1 else {
                i += 1;
                continue;
            };
            paint(out, i, e, .code);
            i = e;
        } else if (c == '*' and i + 2 < s.len and s[i + 1] == '*' and s[i + 2] != ' ') {
            const e = if (std.mem.indexOfPos(u8, s, i + 2, "**")) |n| n + 2 else {
                i += 2;
                continue;
            };
            paint(out, i, e, .strong);
            i = e;
        } else if (c == '[') {
            const m = std.mem.indexOfPos(u8, s, i, "](") orelse {
                i += 1;
                continue;
            };
            const e = if (std.mem.indexOfScalarPos(u8, s, m, ')')) |n| n + 1 else s.len;
            paint(out, i, e, .link);
            i = e;
        } else if (c == 'h' and (std.mem.startsWith(u8, s[i..], "http://") or std.mem.startsWith(u8, s[i..], "https://"))) {
            const e = std.mem.indexOfAnyPos(u8, s, i, " \t<>)\"") orelse s.len;
            paint(out, i, e, .link);
            i = e;
        } else i += 1;
    }
    return .normal;
}

const T = std.testing;
fn shape(l: *const Lang, s: []const u8, st: State, want: []const u8, end: State) !void {
    var o: [100]Class = undefined;
    try T.expectEqual(end, scan(l, s, st, o[0..s.len]));
    try T.expectEqual(end, scan(l, s, st, null));
    var b: [100]u8 = undefined;
    for (o[0..s.len], 0..) |c, i| b[i] = ".csnkfhbKlm"[@intFromEnum(c)];
    try T.expectEqualStrings(want, b[0..s.len]);
}
test "colours" {
    try shape(named("zig").?, "const a = f(1, \"x//\"); // hi", .normal, "kkkkk.....f.n..sssss...ccccc", .normal);
    try shape(named("c").?, "x */ int /* y", .block, "cccc.kkk.cccc", .block);
    try shape(named("py").?, "a = '''b", .normal, "....ssss", .triple_single);
    try shape(named("py").?, "b''' # c", .triple_single, "ssss.ccc", .normal);
    try shape(named("json").?, "{\"a\": \"b\"}", .normal, ".fff..sss.", .normal);
    try shape(named("ini").?, "key=a # b", .normal, "fff...ccc", .normal);
    try shape(named("sh").?, "don't $#", .normal, "........", .normal);
    try shape(named("html").?, "<a b=\"c\">d</a>", .normal, "kk.f.sssk.kkkk", .normal);
    try shape(&markdown, "- **b** `c`", .normal, "m.bbbbb.KKK", .normal);
    try shape(&markdown, "```zig", .normal, "KKKKKK", .fence);
    try shape(&markdown, "# x", .fence, "KKK", .fence);
    try T.expectEqualStrings("Shell", of("run", "#!/bin/bash\n").name);
    try T.expectEqualStrings("Markdown", of("README.MD", "").name);
    try T.expectEqualStrings("CMake", of("CMakeLists.txt", "").name);
}
test "no line breaks the scanner" {
    var rnd = std.Random.DefaultPrng.init(1);
    const r = rnd.random();
    const set = "\"'`\\/*#-<>![]()=: a1.\xc3";
    var s: [40]u8 = undefined;
    var o: [40]Class = undefined;
    for (0..200) |_| for (&all) |*l| {
        const n = r.uintLessThan(usize, 40);
        for (s[0..n]) |*c| c.* = set[r.uintLessThan(usize, set.len)];
        for (std.enums.values(State)) |st| _ = scan(l, s[0..n], st, o[0..n]);
    };
}

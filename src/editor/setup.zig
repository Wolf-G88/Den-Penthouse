//! Makes this the program that opens text files, for one user, and puts back
//! what was there. It edits mimeapps.list in the home folder and notes the
//! earlier lines in the file "integration" beside the settings.
const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const fsx = @import("../fsx.zig");
const conf = @import("conf.zig");
const ini = @import("../ini.zig");
const gpa = std.heap.smp_allocator;
const desktop_id = "den-text-editor.desktop";
const section = "Default Applications";

/// Taken over even when another program was chosen before: these are what
/// the editor is for.
const always = [_][]const u8{ "text/plain", "text/markdown", "text/x-markdown" };
/// Taken only when the user hasn't picked a program for them. Desktops that
/// ask `file` for the type use the x-script and x-empty names.
const others = [_][]const u8{
    "inode/x-empty",            "application/x-empty",     "application/x-zerosize",    "text/x-log",              "text/x-readme",          "text/x-ini",
    "application/json",         "text/x-json",             "application/x-ndjson",      "application/yaml",        "application/x-yaml",     "text/yaml",
    "text/x-yaml",              "application/toml",        "application/xml",           "text/xml",                "text/css",               "text/x-diff",
    "text/x-patch",             "application/x-shellscript", "text/x-shellscript",      "text/x-sh",               "text/x-python",          "text/x-python3",
    "text/x-script.python",     "application/javascript",  "text/javascript",           "application/x-javascript", "text/x-csrc",           "text/x-chdr",
    "text/x-c",                 "text/x-c++",              "text/x-c++src",             "text/x-c++hdr",           "text/x-csharp",          "text/x-java",
    "text/x-java-source",       "text/rust",               "text/x-rust",               "text/x-go",               "text/x-zig",             "text/x-lua",
    "text/x-ruby",              "text/x-perl",             "application/x-perl",        "application/x-ruby",      "text/x-php",             "application/x-php",
    "application/sql",          "text/x-sql",              "text/x-makefile",           "text/x-cmake",            "text/x-tex",             "text/x-nfo",
    "text/x-systemd-unit",
    "text/x-asm", "text/x-fortran", "text/x-pascal", "text/x-lisp", "text/x-emacs-lisp", "text/x-common-lisp", "text/x-scheme", "text/x-clojure",
    "text/x-tcl", "text/tcl", "text/x-awk", "text/x-gawk", "text/x-nawk", "application/x-awk", "text/x-m4", "application/x-m4", "text/x-bcpl",
    "text/x-forth", "text/x-execline", "text/x-objective-c", "text/x-objc++src", "text/x-msdos-batch", "application/x-bat", "text/x-ms-regedit",
    "text/x-wine-extension-reg", "text/x-po", "text/x-gettext-translation", "text/x-gettext-translation-template", "text/x-texinfo", "text/x-luatex",
    "text/x-bibtex", "text/troff", "text/x-info", "text/x-systemtap", "text/x-modulefile", "text/x-file", "text/x-dmtf-mif", "text/x-kotlin",
    "text/x-scala", "text/x-groovy", "text/x-swift", "text/x-dart", "application/vnd.dart", "text/x-typescript", "application/typescript",
    "application/vnd.coffeescript", "text/x-haskell", "text/x-literate-haskell", "text/x-erlang", "text/x-elixir", "text/x-ocaml", "text/x-nim",
    "text/x-crystal", "text/julia", "text/x-matlab", "text/x-basic", "text/x-vb", "text/x-cobol", "text/x-adasrc", "text/x-eiffel", "text/x-genie",
    "text/x-vala", "text/x-dsrc", "text/x-verilog", "text/x-svsrc", "text/x-vhdl", "text/x-qml", "text/x-meson", "text/x-dbus-service",
    "text/x-rpm-spec", "text/x-devicetree-source", "text/x-scss", "text/x-sass", "text/x-less", "text/x-twig", "text/x-rst", "text/org",
    "text/x-typst", "text/x-setext", "text/x-todo-txt", "text/x-changelog", "text/x-authors", "text/x-credits", "text/x-copying", "text/x-install",
    "text/x-reject", "text/x-iptables", "text/x-ldif", "text/x-moc", "text/x-idl", "text/x-gherkin", "text/vnd.graphviz", "text/turtle", "text/sgml",
    "text/tab-separated-values", "text/csv-schema", "text/cache-manifest", "text/rfc822-headers", "text/PGP", "text/x.gcode", "text/x-gcode",
    "application/x-csh", "application/x-fishscript", "application/x-powershell", "application/x-setupscript", "application/x-shared-library-la",
    "application/xml-dtd", "application/rdf+xml", "application/xslt+xml", "application/x-gdscript", "application/x-godot-project",
    "application/x-godot-shader", "application/x-gnuplot", "application/x-profile", "application/x-lz4+json", "application/schema+json",
    "application/ld+json", "application/geo+json", "application/json5", "application/x-wine-extension-ini",
    // Not text. The editor shows their bytes; without this they end up in the
    // browser, which takes whatever no program is named for. Kinds that belong
    // to other programs (archives, pictures, Windows programs) stay out.
    "application/octet-stream", "application/x-object", "application/x-sharedlib", "application/x-executable", "application/x-pie-executable",
    "application/x-archive", "application/x-core", "application/x-coredump", "application/x-mach-binary", "application/x-python-bytecode",
    "application/x-bytecode.python", "application/x-java", "application/x-java-applet", "application/wasm", "application/x-elc",
    "application/x-nekovm-bytecode", "application/x-gettext-translation", "application/x-terminfo", "application/x-terminfo2",
    "application/x-linux-journal", "application/x-bplist", "application/x-dbm", "application/x-gdbm", "application/x-tokyocabinet-hash",
    "application/x-git", "application/x-numpy-data", "application/x-edid-dump", "application/x-ms-pdb", "application/x-ms-dmp", "application/x-dmp",
    "application/x-raspberry-eeprom", "application/cbor",
};

fn slurp(p: []const u8) []const u8 {
    return std.fs.cwd().readFileAlloc(gpa, p, 4 << 20) catch "";
}
pub fn active() bool {
    return std.mem.startsWith(u8, ini.get(slurp(fsx.join(gpa, conf.configHome(), "mimeapps.list")), section, "text/plain") orelse "", desktop_id);
}

/// The user's lists, the desktop's own first: it wins where it has a say.
fn lists(a: std.mem.Allocator) ![][]const u8 {
    var l: std.ArrayList([]const u8) = .empty;
    var d = std.fs.cwd().openDir(conf.configHome(), .{ .iterate = true }) catch null;
    if (d) |*o| {
        defer o.close();
        var it = o.iterate();
        while (it.next() catch null) |e| if (std.mem.endsWith(u8, e.name, "-mimeapps.list")) try l.append(a, fsx.join(a, conf.configHome(), e.name));
    }
    try l.append(a, fsx.join(a, conf.configHome(), "mimeapps.list"));
    return l.items;
}

/// `auto` is the package installer: it respects a user who switched this off.
pub fn apply(auto: bool) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = conf.file("integration");
    const before = slurp(note);
    const state = ini.get(before, "Integration", "state") orelse "";
    if (auto and std.mem.eql(u8, state, "off")) return;
    // An update adds new types and leaves every choice made since alone.
    const update = auto and std.mem.eql(u8, state, "on");
    // Asking twice must not record our own lines as the earlier ones.
    var old = if (std.mem.eql(u8, state, "on")) before else "";
    old = ini.set(a, old, "Integration", "state", "on");
    const ls = try lists(a);
    for (ls, 0..) |p, i| {
        const main = i + 1 == ls.len;
        var d = slurp(p);
        for (always ++ others, 0..) |t, k| {
            const was = ini.get(d, section, t) orelse "";
            if (std.mem.startsWith(u8, was, desktop_id)) continue;
            // A desktop's own list only matters for what it names.
            if (was.len == 0 and !main) continue;
            if (was.len > 0 and (update or k >= always.len)) continue;
            old = ini.set(a, old, p, t, was);
            d = ini.set(a, d, section, t, desktop_id);
        }
        try conf.put(p, d);
    }
    try conf.put(note, old);
    refresh();
}
pub fn undo(auto: bool) !void {
    var ar = std.heap.ArenaAllocator.init(gpa);
    defer ar.deinit();
    const a = ar.allocator();
    const note = conf.file("integration");
    const old = slurp(note);
    if (std.mem.eql(u8, ini.get(old, "Integration", "state") orelse "", "on")) {
        for (try lists(a)) |p| {
            var d = slurp(p);
            for (always ++ others) |t| {
                // Leave it alone if the user has picked something else since.
                if (!std.mem.startsWith(u8, ini.get(d, section, t) orelse "", desktop_id)) continue;
                const v = ini.get(old, p, t) orelse "";
                d = ini.set(a, d, section, t, if (v.len > 0) v else null);
            }
            if (d.len > 0) try conf.put(p, d);
        }
    }
    if (auto) std.fs.cwd().deleteFile(note) catch {} else try conf.put(note, "[Integration]\nstate=off\n");
    refresh();
}
fn refresh() void {
    for ([_][]const u8{ "kbuildsycoca6", "kbuildsycoca5" }) |k| if (fsx.have(k)) {
        _ = fsx.launch(&.{k}, null);
        break;
    };
}

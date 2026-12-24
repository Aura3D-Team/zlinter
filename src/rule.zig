//! Every rule, by name. To add one: a field in `Rule`, its line in `Rule.summary`, a mention in PROJECT_STANDARDS.md,
//! and the check itself in `rules/`, with tests.

/// The name is what findings print, and what `// lint: allow(name) reason` takes.
pub const Rule = enum {
    // Bugs and vulnerabilities.
    ignored_error,
    undocumented_panic,
    missing_errdefer,
    dangling_return,
    dangling_store,
    copied_interface,
    unreleased_field,
    use_after_free,
    stale_pointer,
    undefined_field,
    undefined_use,
    unsafe_builtin,
    unchecked_cast,
    unchecked_size,
    hidden_padding,

    // Design.
    global_allocator,
    mutex,
    deinit_pointer,
    debug_print,
    import_cycle,

    // Reading.
    naming,
    file_name,
    late_import,
    code_after_tests,
    undocumented_pub,
    todo_owner,
    format,

    // The file itself, or a comment for this linter. These cannot be allowed.
    syntax,
    allow,

    /// One line for `zlinter --rules`.
    pub fn summary(self: Rule) []const u8 {
        return switch (self) {
            .ignored_error => "an error dropped by `catch {}` outside cleanup, without a comment saying why",
            .undocumented_panic => "`unreachable` or `@panic` without a comment saying why it cannot happen",
            .missing_errdefer => "something acquired that leaks when a later step fails",
            .dangling_return => "a pointer to a local variable, or to what a `defer` frees, returned",
            .dangling_store => "a pointer to a local variable, kept where it outlives the function",
            .copied_interface => "a copy of an `interface`, which only works where it is",
            .unreleased_field => "a field that owns something, and that `deinit` forgets",
            .use_after_free => "memory used after it was freed, or freed twice",
            .stale_pointer => "a pointer into a list or map that grew since, and so may have moved",
            .undefined_field => "a field that defaults to `undefined`, without a comment saying who sets it",
            .undefined_use => "an `undefined` variable that the next statement does not fill",
            .unsafe_builtin => "a builtin that turns off a check of the compiler, without a comment",
            .unchecked_cast => "a cast that data from outside could make illegal, without a comment",
            .unchecked_size => "an allocation whose size could overflow with data from outside, without a comment",
            .hidden_padding => "bytes of an `extern struct` that no field names, and so nothing sets",
            .global_allocator => "a library that picks an allocator instead of taking one",
            .mutex => "a lock: share state through atomics",
            .deinit_pointer => "a `deinit` that takes a copy",
            .debug_print => "a library that prints instead of logging",
            .import_cycle => "files that import each other",
            .naming => "a name in the wrong case",
            .file_name => "PascalCase.zig is a type with fields, snake_case.zig a namespace",
            .late_import => "an `@import` in a function, or below other code",
            .code_after_tests => "public code below the tests",
            .undocumented_pub => "a public declaration without a doc comment",
            .todo_owner => "open work that names nobody: `TODO(name): reason`",
            .format => "not formatted: `--fix` does it",
            .syntax => "code the parser refuses",
            .allow => "a `lint: allow` without a reason, without effect, or of an unknown rule",
        };
    }

    /// Findings nobody can wave through.
    pub fn isAlwaysOn(self: Rule) bool {
        return self == .syntax or self == .allow;
    }
};

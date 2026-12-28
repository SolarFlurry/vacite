const std = @import("std");

const Self = @This();

source: [:0]const u8,
index: u32,

pub const Span = struct { start: u32, end: u32 };

pub const Token = struct {
    tag: Tag,
    loc: Span,

    pub const Tag = enum {
        invalid,
        eof,
        identifier,
        int_literal,
        float_literal,
        string_literal,
        keyword_let,
        keyword_var,
        keyword_func,
        keyword_extern,
        keyword_return,
        keyword_continue,
        keyword_break,
        keyword_yield,
        keyword_case,
        keyword_if,
        keyword_else,
        keyword_for,
        keyword_and,
        keyword_or,
        keyword_do,
        keyword_namespace,
        l_brace,
        r_brace,
        l_paren,
        r_paren,
        l_brack,
        r_brack,
        l_arrow,
        l_arrow_equal,
        r_arrow,
        r_arrow_equal,
        semicolon,
        colon,
        equal,
        equal_equal,
        plus,
        plus_equal,
        minus,
        minus_equal,
        asterisk,
        asterisk_equal,
        slash,
        slash_equal,
        comma,
        period,
        bang,

        pub fn describe(tag: Tag) []const u8 {
            return switch (tag) {
                .eof => "(eof)",
                .identifier => "an identifier",
                .int_literal => "an integer literal",
                .float_literal => "a floating point literal",
                .string_literal => "a string literal",
                .keyword_let => "the keyword 'let'",
                .keyword_var => "the keyword 'var'",
                .keyword_func => "the keyword 'func'",
                .keyword_extern => "the keyword 'extern'",
                .keyword_return => "the keyword 'return'",
                .keyword_continue => "the keyword 'continue'",
                .keyword_break => "the keyword 'break'",
                .keyword_if => "the keyword 'if'",
                .keyword_else => "the keyword 'else'",
                .keyword_for => "the keyword 'for'",
                .keyword_and => "the keyword 'and'",
                .keyword_or => "the keyword 'or'",
                .keyword_do => "the keyword 'do'",
                .keyword_case => "the keyword 'case'",
                .keyword_yield => "the keyword 'yield'",
                .keyword_namespace => "the keyword 'namespace'",
                .l_brace => "'{'",
                .r_brace => "'}'",
                .l_paren => "'('",
                .r_paren => "')'",
                .l_brack => "'['",
                .r_brack => "']'",
                .l_arrow => "'<'",
                .l_arrow_equal => "'<='",
                .r_arrow => "'>'",
                .r_arrow_equal => "'>='",
                .semicolon => "';'",
                .colon => "':'",
                .equal => "'='",
                .equal_equal => "'=='",
                .plus => "'+'",
                .plus_equal => "'+='",
                .minus => "'-'",
                .minus_equal => "'-='",
                .asterisk => "'*'",
                .asterisk_equal => "'*='",
                .slash => "'/'",
                .slash_equal => "'/='",
                .comma => "','",
                .period => "'.'",
                .bang => "'!'",
                .invalid => "(unknown)",
            };
        }
    };

    const keywords = std.StaticStringMap(Tag).initComptime(.{
        .{ "let", .keyword_let },
        .{ "var", .keyword_var },
        .{ "func", .keyword_func },
        .{ "extern", .keyword_extern },
        .{ "return", .keyword_return },
        .{ "continue", .keyword_continue },
        .{ "break", .keyword_break },
        .{ "yield", .keyword_yield },
        .{ "case", .keyword_case },
        .{ "if", .keyword_if },
        .{ "else", .keyword_else },
        .{ "do", .keyword_do },
        .{ "for", .keyword_for },
        .{ "and", .keyword_and },
        .{ "or", .keyword_or },
        .{ "namespace", .keyword_namespace },
    });
};

const State = enum {
    start,
    invalid,
    comment,
    identifier,
    raw_identifier,
    integer,
    float,
    string,
    equal,
    plus,
    minus,
    asterisk,
    slash,
    l_arrow,
    r_arrow,
};

pub fn init(source: [:0]const u8) Self {
    return .{
        .source = source,
        .index = 0,
    };
}

pub fn next(self: *Self) Token {
    var result: Token = .{
        .tag = undefined,
        .loc = .{
            .start = self.index,
            .end = undefined,
        },
    };
    state: switch (State.start) {
        .start => switch (self.source[self.index]) {
            0 => {
                if (self.index == self.source.len) return .{
                    .tag = .eof,
                    .loc = .{
                        .start = self.index,
                        .end = self.index,
                    },
                } else continue :state .invalid;
            },
            ' ', '\t', '\n', '\r' => {
                self.index += 1;
                result.loc.start = self.index;
                continue :state .start;
            },
            '#' => continue :state .comment,
            '`' => {
                result.tag = .identifier;
                self.index += 1;
                continue :state .raw_identifier;
            },
            'a'...'z', 'A'...'Z', '_' => {
                result.tag = .identifier;
                continue :state .identifier;
            },
            '0'...'9' => {
                result.tag = .int_literal;
                continue :state .integer;
            },
            '"' => {
                result.tag = .string_literal;
                self.index += 1;
                continue :state .string;
            },
            '=' => continue :state .equal,
            '+' => continue :state .plus,
            '-' => continue :state .minus,
            '*' => continue :state .asterisk,
            '/' => continue :state .slash,
            '<' => continue :state .l_arrow,
            '>' => continue :state .r_arrow,
            '(' => {
                self.index += 1;
                result.tag = .l_paren;
            },
            ')' => {
                self.index += 1;
                result.tag = .r_paren;
            },
            '[' => {
                self.index += 1;
                result.tag = .l_brack;
            },
            ']' => {
                self.index += 1;
                result.tag = .r_brack;
            },
            '{' => {
                self.index += 1;
                result.tag = .l_brace;
            },
            '}' => {
                self.index += 1;
                result.tag = .r_brace;
            },
            ';' => {
                self.index += 1;
                result.tag = .semicolon;
            },
            ':' => {
                self.index += 1;
                result.tag = .colon;
            },
            ',' => {
                self.index += 1;
                result.tag = .comma;
            },
            '.' => {
                self.index += 1;
                result.tag = .period;
            },
            '!' => {
                self.index += 1;
                result.tag = .bang;
            },
            else => continue :state .invalid,
        },
        .invalid => {
            self.index += 1;
            switch (self.source[self.index]) {
                0 => if (self.index == self.source.len) {
                    result.tag = .invalid;
                } else {
                    continue :state .invalid;
                },
                '\n' => result.tag = .invalid,
                else => continue :state .invalid,
            }
        },
        .comment => {
            self.index += 1;
            switch (self.source[self.index]) {
                0, '\n' => continue :state .start,
                else => continue :state .comment,
            }
        },
        .identifier => {
            self.index += 1;
            switch (self.source[self.index]) {
                'a'...'z', 'A'...'Z', '_', '0'...'9', '-' => continue :state .identifier,
                else => {
                    const ident = self.source[result.loc.start..self.index];
                    if (Token.keywords.get(ident)) |tag| {
                        result.tag = tag;
                    }
                },
            }
        },
        .raw_identifier => switch (self.source[self.index]) {
            '`' => self.index += 1,
            else => {
                self.index += 1;
                continue :state .raw_identifier;
            },
        },
        .integer => {
            self.index += 1;
            switch (self.source[self.index]) {
                '0'...'9', '_' => continue :state .integer,
                '.' => {
                    self.index += 1;
                    result.tag = .float_literal;
                },
                else => {},
            }
        },
        .float => {
            self.index += 1;
            switch (self.source[self.index]) {
                '0'...'9', '_' => continue :state .float,
                else => {},
            }
        },
        .string => switch (self.source[self.index]) {
            '"' => self.index += 1,
            else => {
                self.index += 1;
                continue :state .string;
            },
        },
        .equal => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .equal_equal;
                },
                else => result.tag = .equal,
            }
        },
        .plus => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .plus_equal;
                },
                else => result.tag = .plus,
            }
        },
        .minus => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .minus_equal;
                },
                '-' => {
                    self.index += 1;
                    continue :state .comment;
                },
                else => result.tag = .minus,
            }
        },
        .asterisk => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .asterisk_equal;
                },
                else => result.tag = .asterisk,
            }
        },
        .slash => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .slash_equal;
                },
                else => result.tag = .slash,
            }
        },
        .l_arrow => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .l_arrow_equal;
                },
                else => result.tag = .l_arrow,
            }
        },
        .r_arrow => {
            self.index += 1;
            switch (self.source[self.index]) {
                '=' => {
                    self.index += 1;
                    result.tag = .r_arrow_equal;
                },
                else => result.tag = .r_arrow,
            }
        },
    }

    result.loc.end = self.index;
    return result;
}

/// no need to put the EOF token in `expected`
pub fn testTokenise(
    src: [:0]const u8,
    expected: []const struct { Token.Tag, []const u8 },
) !void {
    var lexer: Self = .init(src);

    for (expected) |expected_tok| {
        const token = lexer.next();

        try std.testing.expectEqualStrings(expected_tok.@"1", src[token.loc.start..token.loc.end]);
        try std.testing.expectEqual(token.tag, expected_tok.@"0");
    }

    if (lexer.next().tag != .eof) {
        return error.TooManyTokens;
    }
}

test "null string" {
    try testTokenise("", &.{});
}

test "single ident" {
    try testTokenise("foo-barBaz", &.{.{ .identifier, "foo-barBaz" }});
}

test "keywords" {
    try testTokenise(
        \\let var func
        \\return continue break yield
        \\case if else do for
        \\and or
        \\namespace
    , &.{
        .{ .keyword_let, "let" },
        .{ .keyword_var, "var" },
        .{ .keyword_func, "func" },
        .{ .keyword_return, "return" },
        .{ .keyword_continue, "continue" },
        .{ .keyword_break, "break" },
        .{ .keyword_yield, "yield" },
        .{ .keyword_case, "case" },
        .{ .keyword_if, "if" },
        .{ .keyword_else, "else" },
        .{ .keyword_do, "do" },
        .{ .keyword_for, "for" },
        .{ .keyword_and, "and" },
        .{ .keyword_or, "or" },
        .{ .keyword_namespace, "namespace" },
    });
}

test "numbers" {
    try testTokenise("1234\n42", &.{
        .{ .int_literal, "1234" },
        .{ .int_literal, "42" },
    });
}

test "comments" {
    try testTokenise(
        \\-- this is a comment
        \\ident
        \\ 78 -- another comment -- still a comment
        \\ - -
        \\--chained
        \\--comments
    , &.{
        .{ .identifier, "ident" },
        .{ .int_literal, "78" },
        .{ .minus, "-" },
        .{ .minus, "-" },
    });
}

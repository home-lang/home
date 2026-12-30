const std = @import("std");

/// Enumeration of all token types recognized by the Home lexer.
///
/// This enum represents every category of lexical token in the Home language,
/// including operators, keywords, literals, and special symbols. Tokens are
/// the atomic units produced by lexical analysis and consumed by the parser.
///
/// Categories:
/// - Single-character tokens: Parentheses, braces, brackets, punctuation
/// - Multi-character operators: Arrows, ranges, compound assignments
/// - Literals: Identifiers, strings, integers, floats
/// - Keywords: Language reserved words (fn, let, if, etc.)
/// - Special: EOF (end of file), Invalid (lexical errors)
pub const TokenType = enum {
    // Single-character tokens
    LeftParen, // (
    RightParen, // )
    LeftBrace, // {
    RightBrace, // }
    LeftBracket, // [
    RightBracket, // ]
    Comma, // ,
    Dot, // .
    DotDot, // ..
    DotDotEqual, // ..=
    DotDotDot, // ...
    Semicolon, // ;
    Colon, // :
    ColonColon, // :: (Rust-style path operator, treated as alias for `.`)
    Question, // ?
    QuestionDot, // ?.
    QuestionQuestion, // ??
    QuestionColon, // ?: (Elvis operator)
    QuestionBracket, // ?[ (safe index)
    At, // @

    // One or two character tokens
    Plus, // +
    PlusEqual, // +=
    PlusBang, // +! (panics on overflow)
    PlusQuestion, // +? (checked add, returns Option)
    PlusPipe, // +| (saturating add, clamps to bounds)
    Minus, // -
    MinusEqual, // -=
    MinusBang, // -! (panics on overflow)
    MinusQuestion, // -? (checked sub, returns Option)
    MinusPipe, // -| (saturating sub, clamps to bounds)
    Star, // *
    StarStar, // ** (power)
    StarEqual, // *=
    StarBang, // *! (panics on overflow)
    StarQuestion, // *? (checked mul, returns Option)
    StarPipe, // *| (saturating mul, clamps to bounds)
    Slash, // /
    TildeSlash, // ~/ (integer division)
    SlashEqual, // /=
    SlashBang, // /! (checked div, panics on div by zero)
    SlashQuestion, // /? (checked div, returns Option)
    Percent, // %
    PercentEqual, // %=
    Bang, // !
    BangEqual, // !=
    Equal, // =
    EqualEqual, // ==
    Greater, // >
    GreaterEqual, // >=
    Less, // <
    LessEqual, // <=
    Ampersand, // &
    AmpersandAmpersand, // &&
    AmpersandEqual, // &=
    Pipe, // |
    PipePipe, // ||
    PipeGreater, // |>
    PipeEqual, // |=
    Caret, // ^
    CaretEqual, // ^=
    Tilde, // ~
    LeftShift, // <<
    LeftShiftEqual, // <<=
    RightShift, // >>
    RightShiftEqual, // >>=
    Arrow, // ->
    FatArrow, // =>

    // Literals
    Identifier,
    String,
    Char, // 'a', '\n', etc.
    StringInterpolationStart, // "text{
    StringInterpolationMid,   // }text{
    StringInterpolationEnd,   // }text"
    Integer,
    Float,
    DocComment, // /// documentation comment

    // Keywords
    And,
    As,
    Asm,
    Async,
    Await,
    Break,
    Case,
    Catch,
    Comptime,
    Const,
    Continue,
    Default,
    Defer,
    Errdefer,
    Do,
    Dyn,
    Else,
    Ensures, // ensures clause for function contracts
    Finally,
    Guard,
    Enum,
    Extend, // extend keyword for extension methods
    False,
    Fn,
    For,
    If,
    Impl,
    Import,
    In,
    Infer, // infer keyword for binding type variables in conditional types
    Is, // is keyword for type narrowing
    It,
    Keyof, // keyof type operator (yields union of property names)
    Let,
    Loop,
    Match,
    Mut,
    Not,
    Null,
    Or,
    OrElse, // orelse — null-coalescing operator (semantically identical to ??)
    Pub,
    Readonly, // readonly modifier on struct fields and Readonly<T> utility
    Requires, // requires clause for function contracts
    Return,
    SelfType,
    SelfValue,
    Spawn,
    Static,
    Struct,
    Switch,
    Test,
    Trait,
    True,
    Try,
    Type,
    Typeof, // typeof type operator (yields the static type of a value)
    Union,
    Unsafe,
    Var, // var keyword for mutable module-level variables
    Where,
    While,
    Assert,
    Export, // export keyword for exported functions
    Extern, // extern keyword for external function declarations
    Inline, // inline modifier for function declarations
    Packed, // packed modifier for struct layout (no padding)

    // Special
    Eof,
    Invalid,
    UnterminatedString,

    /// Convert a TokenType to its string representation.
    ///
    /// Returns the canonical string form of this token type, which is either
    /// the literal symbol for operators/punctuation (e.g., "(", "->") or the
    /// lowercase keyword name for identifiers and keywords.
    ///
    /// Parameters:
    ///   - self: The token type to convert
    ///
    /// Returns: Static string representation of this token type
    pub fn toString(self: TokenType) []const u8 {
        return switch (self) {
            .LeftParen => "(",
            .RightParen => ")",
            .LeftBrace => "{",
            .RightBrace => "}",
            .LeftBracket => "[",
            .RightBracket => "]",
            .Comma => ",",
            .Dot => ".",
            .DotDot => "..",
            .DotDotEqual => "..=",
            .DotDotDot => "...",
            .Semicolon => ";",
            .Colon => ":",
            .ColonColon => "::",
            .Question => "?",
            .QuestionDot => "?.",
            .QuestionQuestion => "??",
            .QuestionColon => "?:",
            .QuestionBracket => "?[",
            .At => "@",
            .Plus => "+",
            .PlusEqual => "+=",
            .PlusBang => "+!",
            .PlusQuestion => "+?",
            .PlusPipe => "+|",
            .Minus => "-",
            .MinusEqual => "-=",
            .MinusBang => "-!",
            .MinusQuestion => "-?",
            .MinusPipe => "-|",
            .Star => "*",
            .StarStar => "**",
            .StarEqual => "*=",
            .StarBang => "*!",
            .StarQuestion => "*?",
            .StarPipe => "*|",
            .Slash => "/",
            .TildeSlash => "~/",
            .SlashEqual => "/=",
            .SlashBang => "/!",
            .SlashQuestion => "/?",
            .Percent => "%",
            .PercentEqual => "%=",
            .Bang => "!",
            .BangEqual => "!=",
            .Equal => "=",
            .EqualEqual => "==",
            .Greater => ">",
            .GreaterEqual => ">=",
            .Less => "<",
            .LessEqual => "<=",
            .Ampersand => "&",
            .AmpersandAmpersand => "&&",
            .AmpersandEqual => "&=",
            .Pipe => "|",
            .PipePipe => "||",
            .PipeGreater => "|>",
            .PipeEqual => "|=",
            .Caret => "^",
            .CaretEqual => "^=",
            .Tilde => "~",
            .LeftShift => "<<",
            .LeftShiftEqual => "<<=",
            .RightShift => ">>",
            .RightShiftEqual => ">>=",
            .Arrow => "->",
            .FatArrow => "=>",
            .Identifier => "identifier",
            .String => "string",
            .Char => "char",
            .StringInterpolationStart => "string_interpolation_start",
            .StringInterpolationMid => "string_interpolation_mid",
            .StringInterpolationEnd => "string_interpolation_end",
            .Integer => "integer",
            .Float => "float",
            .DocComment => "doc_comment",
            .And => "and",
            .As => "as",
            .Asm => "asm",
            .Async => "async",
            .Await => "await",
            .Break => "break",
            .Case => "case",
            .Catch => "catch",
            .Comptime => "comptime",
            .Const => "const",
            .Continue => "continue",
            .Default => "default",
            .Defer => "defer",
            .Errdefer => "errdefer",
            .Do => "do",
            .Dyn => "dyn",
            .Else => "else",
            .Ensures => "ensures",
            .Finally => "finally",
            .Guard => "guard",
            .Enum => "enum",
            .Extend => "extend",
            .False => "false",
            .Fn => "fn",
            .For => "for",
            .If => "if",
            .Impl => "impl",
            .Import => "import",
            .In => "in",
            .Infer => "infer",
            .Is => "is",
            .It => "it",
            .Keyof => "keyof",
            .Let => "let",
            .Loop => "loop",
            .Match => "match",
            .Mut => "mut",
            .Not => "not",
            .Null => "null",
            .Or => "or",
            .OrElse => "orelse",
            .Pub => "pub",
            .Readonly => "readonly",
            .Requires => "requires",
            .Return => "return",
            .SelfType => "Self",
            .SelfValue => "self",
            .Spawn => "spawn",
            .Static => "static",
            .Struct => "struct",
            .Switch => "switch",
            .Trait => "trait",
            .True => "true",
            .Try => "try",
            .Type => "type",
            .Typeof => "typeof",
            .Union => "union",
            .Unsafe => "unsafe",
            .Var => "var",
            .Where => "where",
            .While => "while",
            .Test => "test",
            .Assert => "assert",
            .Export => "export",
            .Extern => "extern",
            .Inline => "inline",
            .Packed => "packed",
            .Eof => "eof",
            .Invalid => "invalid",
            .UnterminatedString => "unterminated string",
        };
    }
};

/// Represents a single token in the source code with location information.
///
/// A Token is the result of lexical analysis, containing:
/// - The token type (keyword, operator, literal, etc.)
/// - The original source text (lexeme)
/// - Source location for error reporting (line and column)
///
/// Tokens are immutable once created and form the input stream for the parser.
pub const Token = struct {
    /// The syntactic category of this token
    type: TokenType,
    /// The actual characters from source that form this token
    lexeme: []const u8,
    /// Line number in source (1-indexed)
    line: usize,
    /// Column number in source (1-indexed)
    column: usize,

    /// Create a new token with the specified attributes.
    ///
    /// Parameters:
    ///   - token_type: The type/category of this token
    ///   - lexeme: The source text for this token (must remain valid)
    ///   - line: Source line number (1-indexed)
    ///   - column: Source column number (1-indexed)
    ///
    /// Returns: Initialized Token struct
    pub fn init(token_type: TokenType, lexeme: []const u8, line: usize, column: usize) Token {
        return Token{
            .type = token_type,
            .lexeme = lexeme,
            .line = line,
            .column = column,
        };
    }

    /// Format this token for display (implements std.fmt formatting).
    ///
    /// Produces a human-readable representation showing the token type,
    /// lexeme, and source location. Format: "TokenType 'lexeme' (line:col)"
    ///
    /// This enables using tokens with std.fmt functions like print().
    ///
    /// Parameters:
    ///   - self: The token to format
    ///   - writer: Output writer to write formatted text to
    ///
    /// Example output: "Integer '123' (1:5)"
    pub fn format(
        self: Token,
        comptime _: []const u8,
        _: std.fmt.FormatOptions,
        writer: anytype,
    ) !void {
        try writer.print("{s:<16} '{s}' ({d}:{d})", .{
            @tagName(self.type),
            self.lexeme,
            self.line,
            self.column,
        });
    }
};

/// Compile-time hash map for efficient keyword recognition.
///
/// This static string map enables O(1) lookup to determine if an identifier
/// is a reserved keyword. It's initialized at compile-time for zero runtime
/// overhead. Used by the lexer to distinguish keywords from user identifiers.
///
/// All Home language keywords are registered here, including control flow
/// (if, else, for), declarations (fn, let, const), and special forms
/// (async, await, match, comptime).
pub const keywords = std.StaticStringMap(TokenType).initComptime(.{
    .{ "and", .And },
    .{ "as", .As },
    .{ "asm", .Asm },
    .{ "async", .Async },
    .{ "await", .Await },
    .{ "break", .Break },
    .{ "case", .Case },
    .{ "catch", .Catch },
    .{ "comptime", .Comptime },
    .{ "const", .Const },
    .{ "continue", .Continue },
    .{ "default", .Default },
    .{ "defer", .Defer },
    .{ "errdefer", .Errdefer },
    .{ "do", .Do },
    .{ "dyn", .Dyn },
    .{ "else", .Else },
    .{ "ensures", .Ensures },
    .{ "finally", .Finally },
    .{ "guard", .Guard },
    .{ "enum", .Enum },
    .{ "extend", .Extend },
    .{ "false", .False },
    .{ "fn", .Fn },
    .{ "for", .For },
    .{ "if", .If },
    .{ "impl", .Impl },
    .{ "import", .Import },
    .{ "in", .In },
    .{ "infer", .Infer },
    .{ "is", .Is },
    .{ "it", .It },
    .{ "keyof", .Keyof },
    .{ "let", .Let },
    .{ "loop", .Loop },
    .{ "match", .Match },
    .{ "mut", .Mut },
    .{ "not", .Not },
    .{ "null", .Null },
    .{ "or", .Or },
    .{ "orelse", .OrElse },
    .{ "pub", .Pub },
    .{ "readonly", .Readonly },
    .{ "requires", .Requires },
    .{ "return", .Return },
    .{ "Self", .SelfType },
    .{ "self", .SelfValue },
    .{ "spawn", .Spawn },
    .{ "static", .Static },
    .{ "struct", .Struct },
    .{ "switch", .Switch },
    .{ "trait", .Trait },
    .{ "true", .True },
    .{ "try", .Try },
    .{ "type", .Type },
    .{ "typeof", .Typeof },
    .{ "union", .Union },
    .{ "unsafe", .Unsafe },
    .{ "where", .Where },
    .{ "while", .While },
    .{ "test", .Test },
    .{ "assert", .Assert },
    .{ "var", .Var },
    .{ "export", .Export },
    .{ "extern", .Extern },
    .{ "inline", .Inline },
    .{ "packed", .Packed },
});

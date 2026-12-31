const std = @import("std");
const Token = @import("lexer").Token;

// Export attribute-related AST nodes
pub const attribute_nodes = @import("attribute_nodes.zig");
pub const Attribute = attribute_nodes.Attribute;
pub const AttributeList = attribute_nodes.AttributeList;
pub const AttributeName = attribute_nodes.AttributeName;

// Export trait-related AST nodes
pub const trait_nodes = @import("trait_nodes.zig");
pub const TraitDecl = trait_nodes.TraitDecl;
pub const ImplDecl = trait_nodes.ImplDecl;
pub const ExtendDecl = trait_nodes.ExtendDecl;
pub const TraitMethod = trait_nodes.TraitMethod;
pub const AssociatedType = trait_nodes.AssociatedType;
pub const WhereClause = trait_nodes.WhereClause;
pub const WhereBound = trait_nodes.WhereBound;
pub const GenericParam = trait_nodes.GenericParam;
pub const TypeExpr = trait_nodes.TypeExpr;
pub const FnParam = trait_nodes.FnParam;

// Export closure-related AST nodes
pub const closure_nodes = @import("closure_nodes.zig");
pub const ClosureExpr = closure_nodes.ClosureExpr;
pub const ClosureParam = closure_nodes.ClosureParam;
pub const ClosureBody = closure_nodes.ClosureBody;
pub const Capture = closure_nodes.Capture;
pub const ClosureTrait = closure_nodes.ClosureTrait;
pub const ClosureEnvironment = closure_nodes.ClosureEnvironment;
pub const ClosureAnalysis = closure_nodes.ClosureAnalysis;

// Export variadic-related AST nodes
pub const variadic_nodes = @import("variadic_nodes.zig");
pub const VariadicParam = variadic_nodes.VariadicParam;
pub const SpreadArg = variadic_nodes.SpreadArg;
pub const VariadicCall = variadic_nodes.VariadicCall;
pub const VariadicInfo = variadic_nodes.VariadicInfo;
pub const BuiltinVariadic = variadic_nodes.BuiltinVariadic;

// Export parameter-related AST nodes
pub const parameter_nodes = @import("parameter_nodes.zig");
pub const EnhancedParameter = parameter_nodes.EnhancedParameter;
pub const NamedArgument = parameter_nodes.NamedArgument;
pub const EnhancedCallExpr = parameter_nodes.EnhancedCallExpr;
pub const ParameterConfig = parameter_nodes.ParameterConfig;
pub const ArgumentMatch = parameter_nodes.ArgumentMatch;
pub const ArgumentResolver = parameter_nodes.ArgumentResolver;
pub const ParameterValidator = parameter_nodes.ParameterValidator;
pub const BuiltinDefaults = parameter_nodes.BuiltinDefaults;

// Export struct literal nodes
pub const struct_literal_nodes = @import("struct_literal_nodes.zig");
pub const StructLiteralExpr = struct_literal_nodes.StructLiteralExpr;
pub const FieldInit = struct_literal_nodes.FieldInit;
pub const StructUpdate = struct_literal_nodes.StructUpdate;
pub const TupleStructLiteral = struct_literal_nodes.TupleStructLiteral;
pub const AnonymousStruct = struct_literal_nodes.AnonymousStruct;
pub const FieldPunning = struct_literal_nodes.FieldPunning;
pub const StructLiteralPattern = struct_literal_nodes.StructLiteralPattern;
pub const StructLiteralBuilder = struct_literal_nodes.StructLiteralBuilder;

// Export comprehension nodes
pub const comprehension_nodes = @import("comprehension_nodes.zig");
pub const ArrayComprehension = comprehension_nodes.ArrayComprehension;
pub const DictComprehension = comprehension_nodes.DictComprehension;
pub const SetComprehension = comprehension_nodes.SetComprehension;
pub const NestedComprehension = comprehension_nodes.NestedComprehension;
pub const ComprehensionClause = comprehension_nodes.ComprehensionClause;
pub const GeneratorExpr = comprehension_nodes.GeneratorExpr;
pub const ComprehensionDesugarer = comprehension_nodes.ComprehensionDesugarer;
pub const ComprehensionTypeInference = comprehension_nodes.ComprehensionTypeInference;
pub const ComprehensionPattern = comprehension_nodes.ComprehensionPattern;

// Export splat/spread nodes
pub const splat_nodes = @import("splat_nodes.zig");
pub const SplatExpr = splat_nodes.SplatExpr;
pub const RestPattern = splat_nodes.RestPattern;
pub const ArrayDestructuring = splat_nodes.ArrayDestructuring;
pub const ObjectDestructuring = splat_nodes.ObjectDestructuring;
pub const SplatParameter = splat_nodes.SplatParameter;
pub const ArraySplat = splat_nodes.ArraySplat;
pub const CallWithSplat = splat_nodes.CallWithSplat;
pub const SplatValidator = splat_nodes.SplatValidator;
pub const SplatDesugarer = splat_nodes.SplatDesugarer;
pub const SplatPattern = splat_nodes.SplatPattern;

// Export multiple dispatch nodes
pub const dispatch_nodes = @import("dispatch_nodes.zig");
pub const MultiDispatchFn = dispatch_nodes.MultiDispatchFn;
pub const DispatchParam = dispatch_nodes.DispatchParam;
pub const DispatchTable = dispatch_nodes.DispatchTable;
pub const DispatchResolver = dispatch_nodes.DispatchResolver;
pub const DispatchCall = dispatch_nodes.DispatchCall;
pub const DispatchAmbiguity = dispatch_nodes.DispatchAmbiguity;
pub const DispatchValidator = dispatch_nodes.DispatchValidator;
pub const DispatchPattern = dispatch_nodes.DispatchPattern;

/// Enumeration of all Abstract Syntax Tree node types in Home.
///
/// This enum categorizes every kind of AST node that can appear in an
/// Home program. Each NodeType corresponds to a specific struct that
/// implements that node's data and behavior.
///
/// Categories:
/// - Literals: Constant values (integers, strings, booleans, arrays)
/// - Expressions: Computations that produce values
/// - Statements: Actions and declarations
/// - Special: Program root and control flow constructs
pub const NodeType = enum {
    // Literals
    IntegerLiteral,
    FloatLiteral,
    StringLiteral,
    CharLiteral,
    InterpolatedString,
    BooleanLiteral,
    NullLiteral,
    ArrayLiteral,
    ArrayRepeat,
    MapLiteral,

    // Identifiers
    Identifier,

    // Expressions
    BinaryExpr,
    UnaryExpr,
    AssignmentExpr,
    CallExpr,
    StaticCallExpr,
    TryExpr,
    TypeCastExpr,
    IndexExpr,
    MemberExpr,
    RangeExpr,
    SliceExpr,
    TernaryExpr,
    PipeExpr,
    SpreadExpr,
    NullCoalesceExpr,
    SafeNavExpr,
    ElvisExpr,
    SafeIndexExpr,
    IfExpr,
    IsExpr,
    ReturnExpr,
    MatchExpr,
    TupleExpr,
    GenericTypeExpr,
    AwaitExpr,
    SpawnExpr,
    ComptimeExpr,
    ReflectExpr,
    MacroExpr,
    InlineAsm,
    ClosureExpr,
    BlockExpr,
    StructLiteral,
    TupleStructLiteral,
    AnonymousStruct,
    ArrayComprehension,
    DictComprehension,
    SetComprehension,
    NestedComprehension,
    GeneratorExpr,
    SplatExpr,
    ArrayDestructuring,
    ObjectDestructuring,
    DispatchCall,

    // Statements
    ImportDecl,
    LetDecl,
    TupleDestructureDecl,
    ConstDecl,
    FnDecl,
    ItTestDecl,
    StructDecl,
    EnumDecl,
    TypeAliasDecl,
    UnionDecl,
    TraitDecl,
    ImplDecl,
    ExtendDecl,
    AssertStmt,
    ReturnStmt,
    IfStmt,
    IfLetStmt,
    WhileStmt,
    DoWhileStmt,
    ForStmt,
    SwitchStmt,
    CaseClause,
    MatchStmt,
    MatchArm,
    TryStmt,
    CatchClause,
    DeferStmt,
    BlockStmt,
    ExprStmt,
    BreakStmt,
    ContinueStmt,

    // Program
    Program,
};

/// Source code location for error reporting and debugging.
///
/// Every AST node tracks its position in the source file to enable
/// helpful error messages with line and column numbers.
pub const SourceLocation = struct {
    /// Line number in source file (1-indexed)
    line: usize,
    /// Column number in source line (1-indexed)
    column: usize,

    /// Create a SourceLocation from a Token.
    ///
    /// Extracts location information from a lexer token.
    ///
    /// Parameters:
    ///   - token: Token to extract location from
    ///
    /// Returns: SourceLocation with token's position
    pub fn fromToken(token: Token) SourceLocation {
        return .{
            .line = token.line,
            .column = token.column,
        };
    }
};

/// Base node structure shared by all AST nodes.
///
/// Every AST node embeds this structure to provide common metadata:
/// - The specific type of node (for runtime type checking)
/// - Source location for error reporting
///
/// This enables polymorphic handling of AST nodes while maintaining
/// type safety through the NodeType tag.
pub const Node = struct {
    /// The specific kind of AST node
    type: NodeType,
    /// Source code location where this node appears
    loc: SourceLocation,
};

/// Integer literal expression.
///
/// Represents a constant integer value in the source code.
/// Stored as i128 so the full unsigned 64-bit range is representable
/// without bitcast tricks. Hex literals like `0xFFFF000000000000`
/// (> i64.max) keep their natural positive value, which lets the
/// type-checker decide signedness against the destination type
/// rather than guessing from a sign-extended bit pattern.
///
/// Example: `42`, `-17`, `0`, `0xFFFFFFFFFFFFFFFF`
pub const IntegerLiteral = struct {
    /// Base node metadata
    node: Node,
    /// The integer value (i128 to fit full u64 range positively)
    value: i128,
    /// Optional type suffix (e.g., "i32", "u64")
    type_suffix: ?[]const u8 = null,

    /// Create a new integer literal node.
    ///
    /// Parameters:
    ///   - value: The integer value
    ///   - loc: Source location
    ///
    /// Returns: Initialized IntegerLiteral
    pub fn init(value: i128, loc: SourceLocation) IntegerLiteral {
        return .{
            .node = .{ .type = .IntegerLiteral, .loc = loc },
            .value = value,
            .type_suffix = null,
        };
    }

    /// Create a new integer literal node with a type suffix.
    ///
    /// Parameters:
    ///   - value: The integer value
    ///   - type_suffix: The type suffix (e.g., "i32", "u64")
    ///   - loc: Source location
    ///
    /// Returns: Initialized IntegerLiteral with type suffix
    pub fn initWithType(value: i128, type_suffix: ?[]const u8, loc: SourceLocation) IntegerLiteral {
        return .{
            .node = .{ .type = .IntegerLiteral, .loc = loc },
            .value = value,
            .type_suffix = type_suffix,
        };
    }
};

/// Floating-point literal expression.
///
/// Represents a constant floating-point value using IEEE 754
/// double-precision (64-bit) format.
///
/// Example: `3.14`, `0.5`, `2.0`
pub const FloatLiteral = struct {
    /// Base node metadata
    node: Node,
    /// The floating-point value
    value: f64,
    /// Optional type suffix (e.g., "f32", "f64")
    type_suffix: ?[]const u8 = null,

    /// Create a new float literal node.
    ///
    /// Parameters:
    ///   - value: The floating-point value
    ///   - loc: Source location
    ///
    /// Returns: Initialized FloatLiteral
    pub fn init(value: f64, loc: SourceLocation) FloatLiteral {
        return .{
            .node = .{ .type = .FloatLiteral, .loc = loc },
            .value = value,
            .type_suffix = null,
        };
    }

    /// Create a new float literal node with a type suffix.
    ///
    /// Parameters:
    ///   - value: The floating-point value
    ///   - type_suffix: The type suffix (e.g., "f32", "f64")
    ///   - loc: Source location
    ///
    /// Returns: Initialized FloatLiteral with type suffix
    pub fn initWithType(value: f64, type_suffix: ?[]const u8, loc: SourceLocation) FloatLiteral {
        return .{
            .node = .{ .type = .FloatLiteral, .loc = loc },
            .value = value,
            .type_suffix = type_suffix,
        };
    }
};

/// String literal expression.
///
/// Represents a constant string value. The value slice includes
/// the surrounding quotes and any escape sequences as they appear
/// in source. Escape sequences are processed during interpretation.
///
/// Example: `"hello"`, `"world\n"`, `"foo\u{1F600}"`
pub const StringLiteral = struct {
    /// Base node metadata
    node: Node,
    /// The string value (with quotes and raw escapes)
    value: []const u8,

    /// Create a new string literal node.
    ///
    /// Parameters:
    ///   - value: The string slice (must remain valid)
    ///   - loc: Source location
    ///
    /// Returns: Initialized StringLiteral
    pub fn init(value: []const u8, loc: SourceLocation) StringLiteral {
        return .{
            .node = .{ .type = .StringLiteral, .loc = loc },
            .value = value,
        };
    }
};

/// Character literal node.
///
/// Represents a single-quoted character like 'a', '\n', '\x41'.
/// The value includes quotes and raw escapes for later processing.
///
/// Example: `'a'`, `'\n'`, `'\x41'`
pub const CharLiteral = struct {
    /// Base node metadata
    node: Node,
    /// The character value (with quotes and raw escapes)
    value: []const u8,

    /// Create a new character literal node.
    ///
    /// Parameters:
    ///   - value: The char slice (must remain valid)
    ///   - loc: Source location
    ///
    /// Returns: Initialized CharLiteral
    pub fn init(value: []const u8, loc: SourceLocation) CharLiteral {
        return .{
            .node = .{ .type = .CharLiteral, .loc = loc },
            .value = value,
        };
    }

    /// Decode a character literal lexeme (including single-char escapes, `\xNN`, `\u{...}`, and UTF-8).
    pub fn decode(lexeme: []const u8) i64 {
        const inner = if (lexeme.len >= 2 and lexeme[0] == '\'' and lexeme[lexeme.len - 1] == '\'')
            lexeme[1 .. lexeme.len - 1]
        else
            lexeme;
        if (inner.len == 0) return 0;
        if (inner[0] == '\\' and inner.len >= 2) {
            return switch (inner[1]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'b' => 0x08,
                '\\' => '\\',
                '\'' => '\'',
                '"' => '"',
                '0' => 0,
                'x' => if (inner.len >= 4)
                    @as(i64, std.fmt.parseInt(u8, inner[2..4], 16) catch inner[1])
                else
                    inner[1],
                'u' => blk: {
                    if (inner.len >= 4 and inner[2] == '{') {
                        if (std.mem.indexOfScalarPos(u8, inner, 3, '}')) |close_idx| {
                            if (close_idx > 3) {
                                const cp = std.fmt.parseInt(u21, inner[3..close_idx], 16) catch break :blk inner[1];
                                break :blk @as(i64, cp);
                            }
                        }
                    }
                    break :blk inner[1];
                },
                else => inner[1],
            };
        }
        if (std.unicode.utf8ByteSequenceLength(inner[0])) |seq_len| {
            if (seq_len <= inner.len) {
                if (std.unicode.utf8Decode(inner[0..seq_len])) |cp| {
                    return @as(i64, cp);
                } else |_| {}
            }
        } else |_| {}
        return inner[0];
    }
};

/// Interpolated string expression.
///
/// Represents a string with embedded expressions using {} syntax.
/// The lexer produces StringInterpolationStart, StringInterpolationMid,
/// and StringInterpolationEnd tokens which the parser combines into
/// this AST node containing alternating string parts and expressions.
///
/// Example: `"Hello {name}!"` -> parts=["Hello ", "!"], exprs=[name_expr]
pub const InterpolatedString = struct {
    /// Base node metadata
    node: Node,
    /// String parts (literal text between expressions)
    parts: [][]const u8,
    /// Expressions to interpolate
    expressions: []Expr,

    /// Create a new interpolated string node.
    ///
    /// Parameters:
    ///   - parts: Array of string literal parts
    ///   - expressions: Array of expressions to interpolate
    ///   - loc: Source location
    ///
    /// Returns: Initialized InterpolatedString
    pub fn init(parts: [][]const u8, expressions: []Expr, loc: SourceLocation) InterpolatedString {
        return .{
            .node = .{ .type = .InterpolatedString, .loc = loc },
            .parts = parts,
            .expressions = expressions,
        };
    }
};

/// Boolean literal expression.
///
/// Represents the constant values `true` or `false`.
///
/// Example: `true`, `false`
pub const BooleanLiteral = struct {
    /// Base node metadata
    node: Node,
    /// The boolean value
    value: bool,

    /// Create a new boolean literal node.
    ///
    /// Parameters:
    ///   - value: The boolean value (true or false)
    ///   - loc: Source location
    ///
    /// Returns: Initialized BooleanLiteral
    pub fn init(value: bool, loc: SourceLocation) BooleanLiteral {
        return .{
            .node = .{ .type = .BooleanLiteral, .loc = loc },
            .value = value,
        };
    }
};

/// Nullish literal expression.
///
/// `undefined` deliberately shares the expression variant with `null` so the
/// expression union remains stable, but its kind must stay distinct: null is
/// a value for optional types while undefined requests uninitialized storage.
pub const NullLiteral = struct {
    pub const Kind = enum {
        null_value,
        undefined_value,
    };

    /// Base node metadata
    node: Node,
    kind: Kind = .null_value,

    /// Create a new null literal node.
    pub fn init(loc: SourceLocation) NullLiteral {
        return .{
            .node = .{ .type = .NullLiteral, .loc = loc },
            .kind = .null_value,
        };
    }

    /// Create a typed `undefined` placeholder for uninitialized storage.
    pub fn initUndefined(loc: SourceLocation) NullLiteral {
        return .{
            .node = .{ .type = .NullLiteral, .loc = loc },
            .kind = .undefined_value,
        };
    }

    pub fn isUndefined(self: NullLiteral) bool {
        return self.kind == .undefined_value;
    }
};

/// Identifier expression.
///
/// Represents a variable or function name. Identifiers are resolved
/// during semantic analysis to determine what they refer to.
///
/// Example: `x`, `foo`, `_temp`, `myVariable123`
pub const Identifier = struct {
    /// Base node metadata
    node: Node,
    /// The identifier name (without any qualification)
    name: []const u8,

    /// Create a new identifier node.
    ///
    /// Parameters:
    ///   - name: The identifier name (must remain valid)
    ///   - loc: Source location
    ///
    /// Returns: Initialized Identifier
    pub fn init(name: []const u8, loc: SourceLocation) Identifier {
        return .{
            .node = .{ .type = .Identifier, .loc = loc },
            .name = name,
        };
    }
};

/// Inline assembly expression.
///
/// Represents raw assembly code that should be emitted directly into
/// the generated output. Used for low-level operations like CPU instructions,
/// I/O port access, and other hardware-specific operations in kernel code.
///
/// Example: `asm("cli")`, `asm("hlt")`, `asm("outb %al, %dx")`
/// One operand of an inline-assembly block: `[name] "constraint" (expr)`.
/// The name is optional — a template may refer to operands positionally.
pub const AsmOperand = struct {
    /// Symbolic name used as `%[name]` in the template, if given.
    name: ?[]const u8,
    /// Constraint text as written: `{dx}`, `={al}`, `r`, `=r`, `+r`.
    constraint: []const u8,
    /// The value for an input, or the destination for an output.
    expr: *Expr,
};

pub const InlineAsm = struct {
    /// Base node metadata
    node: Node,
    /// The assembly instruction string (without quotes)
    instruction: []const u8,
    /// Whether `instruction` was assembled from adjacent string literals and
    /// therefore must be released with the rest of the expression.
    instruction_owned: bool = false,
    /// Outputs, inputs, and clobbers from the `: : :` sections. Empty for
    /// the bare `asm("instr")` form.
    ///
    /// These used to be discarded: the parser consumed the operand sections
    /// as opaque tokens and produced an InlineAsm with an *empty* instruction,
    /// so codegen emitted nothing at all. Every port read, port write, CPUID,
    /// and control-register access in a kernel written against this compiler
    /// silently did nothing.
    outputs: []const AsmOperand = &.{},
    inputs: []const AsmOperand = &.{},
    clobbers: []const []const u8 = &.{},

    /// Create a new inline assembly node.
    ///
    /// Parameters:
    ///   - instruction: The assembly instruction string (must remain valid)
    ///   - loc: Source location
    ///
    /// Returns: Initialized InlineAsm
    pub fn initWithOperands(
        instruction: []const u8,
        outputs: []const AsmOperand,
        inputs: []const AsmOperand,
        clobbers: []const []const u8,
        instruction_owned: bool,
        loc: SourceLocation,
    ) InlineAsm {
        return .{
            .node = .{ .type = .InlineAsm, .loc = loc },
            .instruction = instruction,
            .outputs = outputs,
            .inputs = inputs,
            .clobbers = clobbers,
            .instruction_owned = instruction_owned,
        };
    }

    pub fn init(instruction: []const u8, loc: SourceLocation) InlineAsm {
        return .{
            .node = .{ .type = .InlineAsm, .loc = loc },
            .instruction = instruction,
        };
    }
};

/// Binary operator types for expressions.
///
/// These operators combine two operands to produce a result.
/// Includes arithmetic, comparison, logical, bitwise, and assignment operators.
///
/// Precedence and associativity are handled by the parser using
/// the Precedence enum in parser.zig.
pub const BinaryOp = enum {
    Add, // +
    Sub, // -
    Mul, // *
    Div, // /
    IntDiv, // ~/ (integer division)
    Mod, // %
    Power, // ** (exponentiation)
    // Checked arithmetic - panic on overflow/error
    CheckedAdd, // +! (panics on overflow)
    CheckedSub, // -! (panics on overflow)
    CheckedMul, // *! (panics on overflow)
    CheckedDiv, // /! (panics on div by zero)
    // Checked arithmetic with Option return - returns Option
    SaturatingAdd, // +? (returns Option, None on overflow)
    SaturatingSub, // -? (returns Option, None on overflow)
    SaturatingMul, // *? (returns Option, None on overflow)
    SaturatingDiv, // /? (returns Option, None on div by zero)
    // Clamping arithmetic - clamps to type bounds
    ClampAdd, // +| (saturates to max/min on overflow)
    ClampSub, // -| (saturates to max/min on underflow)
    ClampMul, // *| (saturates to max/min on overflow)
    Equal, // ==
    NotEqual, // !=
    Less, // <
    LessEq, // <=
    Greater, // >
    GreaterEq, // >=
    And, // &&
    Or, // ||
    BitAnd, // &
    BitOr, // |
    BitXor, // ^
    LeftShift, // <<
    RightShift, // >>
    Assign, // =
};

/// Binary expression combining two operands with an operator.
///
/// Represents operations like `a + b`, `x == y`, `foo && bar`.
/// The operands are full expressions that are evaluated before
/// applying the operator.
///
/// Examples:
/// - `2 + 3` (arithmetic)
/// - `x < 10` (comparison)
/// - `a && b` (logical)
/// - `flags | mask` (bitwise)
pub const BinaryExpr = struct {
    /// Base node metadata
    node: Node,
    /// The binary operator
    op: BinaryOp,
    /// Left operand expression
    left: *Expr,
    /// Right operand expression
    right: *Expr,

    /// Create a new binary expression node.
    ///
    /// Parameters:
    ///   - allocator: Allocator for the node
    ///   - op: Binary operator
    ///   - left: Left operand (owned by this node)
    ///   - right: Right operand (owned by this node)
    ///   - loc: Source location
    ///
    /// Returns: Pointer to allocated BinaryExpr
    /// Errors: OutOfMemory if allocation fails
    pub fn init(allocator: std.mem.Allocator, op: BinaryOp, left: *Expr, right: *Expr, loc: SourceLocation) !*BinaryExpr {
        const expr = try allocator.create(BinaryExpr);
        expr.* = .{
            .node = .{ .type = .BinaryExpr, .loc = loc },
            .op = op,
            .left = left,
            .right = right,
        };
        return expr;
    }
};

/// Unary operator types for expressions.
///
/// These operators apply to a single operand.
pub const UnaryOp = enum {
    /// Negation: `-x` (arithmetic negation)
    Neg,
    /// Logical NOT: `!x` (boolean negation)
    Not,
    /// Bitwise NOT: `~x` (bitwise complement)
    BitNot,
    /// Dereference: `*ptr` (load value from pointer)
    Deref,
    /// Address-of: `&var` (get address of variable)
    AddressOf,
    /// Immutable borrow: `&x` (borrow without mutation)
    Borrow,
    /// Mutable borrow: `&mut x` (borrow with mutation)
    BorrowMut,
};

/// Unary expression applying an operator to a single operand.
///
/// Represents operations like `-x` (negation) or `!flag` (NOT).
///
/// Examples:
/// - `-42` (numeric negation)
/// - `!is_valid` (logical NOT)
pub const UnaryExpr = struct {
    /// Base node metadata
    node: Node,
    /// The unary operator
    op: UnaryOp,
    operand: *Expr,

    pub fn init(allocator: std.mem.Allocator, op: UnaryOp, operand: *Expr, loc: SourceLocation) !*UnaryExpr {
        const expr = try allocator.create(UnaryExpr);
        expr.* = .{
            .node = .{ .type = .UnaryExpr, .loc = loc },
            .op = op,
            .operand = operand,
        };
        return expr;
    }
};

/// Assignment expression (e.g., x = 5)
pub const AssignmentExpr = struct {
    node: Node,
    target: *Expr, // Should be an Identifier, IndexExpr, or MemberExpr
    value: *Expr,

    pub fn init(allocator: std.mem.Allocator, target: *Expr, value: *Expr, loc: SourceLocation) !*AssignmentExpr {
        const expr = try allocator.create(AssignmentExpr);
        expr.* = .{
            .node = .{ .type = .AssignmentExpr, .loc = loc },
            .target = target,
            .value = value,
        };
        return expr;
    }
};

/// Named argument in function call (for named parameter support)
pub const NamedArg = struct {
    name: []const u8,
    value: *Expr,
};

/// Call expression
pub const CallExpr = struct {
    node: Node,
    callee: *Expr,
    args: []const *Expr,
    /// Named arguments (empty if none provided)
    named_args: []const NamedArg = &.{},

    pub fn init(allocator: std.mem.Allocator, callee: *Expr, args: []const *Expr, loc: SourceLocation) !*CallExpr {
        const expr = try allocator.create(CallExpr);
        expr.* = .{
            .node = .{ .type = .CallExpr, .loc = loc },
            .callee = callee,
            .args = args,
            .named_args = &.{},
        };
        return expr;
    }

    pub fn initWithNamedArgs(allocator: std.mem.Allocator, callee: *Expr, args: []const *Expr, named_args: []const NamedArg, loc: SourceLocation) !*CallExpr {
        const expr = try allocator.create(CallExpr);
        expr.* = .{
            .node = .{ .type = .CallExpr, .loc = loc },
            .callee = callee,
            .args = args,
            .named_args = named_args,
        };
        return expr;
    }
};

/// Static method call expression (Type::method())
///
/// Represents a call to a static/associated method on a type,
/// using the double-colon syntax common in Rust-like languages.
/// Example: HashMap::new(), Vec::with_capacity(10)
pub const StaticCallExpr = struct {
    node: Node,
    type_name: []const u8,
    method_name: []const u8,
    args: []const *Expr,
    /// Named arguments (empty if none provided)
    named_args: []const NamedArg = &.{},

    pub fn init(allocator: std.mem.Allocator, type_name: []const u8, method_name: []const u8, args: []const *Expr, loc: SourceLocation) !*StaticCallExpr {
        const expr = try allocator.create(StaticCallExpr);
        expr.* = .{
            .node = .{ .type = .StaticCallExpr, .loc = loc },
            .type_name = type_name,
            .method_name = method_name,
            .args = args,
            .named_args = &.{},
        };
        return expr;
    }

    pub fn initWithNamedArgs(allocator: std.mem.Allocator, type_name: []const u8, method_name: []const u8, args: []const *Expr, named_args: []const NamedArg, loc: SourceLocation) !*StaticCallExpr {
        const expr = try allocator.create(StaticCallExpr);
        expr.* = .{
            .node = .{ .type = .StaticCallExpr, .loc = loc },
            .type_name = type_name,
            .method_name = method_name,
            .args = args,
            .named_args = named_args,
        };
        return expr;
    }
};

/// Try expression (error propagation with ?)
pub const TryExpr = struct {
    node: Node,
    operand: *Expr,
    /// Optional else branch for try...else syntax (e.g., try parse() else { default })
    else_branch: ?*Expr = null,

    pub fn init(allocator: std.mem.Allocator, operand: *Expr, loc: SourceLocation) !*TryExpr {
        const expr = try allocator.create(TryExpr);
        expr.* = .{
            .node = .{ .type = .TryExpr, .loc = loc },
            .operand = operand,
            .else_branch = null,
        };
        return expr;
    }

    /// Create a try-else expression (try operand else default_value)
    pub fn initWithElse(allocator: std.mem.Allocator, operand: *Expr, else_branch: *Expr, loc: SourceLocation) !*TryExpr {
        const expr = try allocator.create(TryExpr);
        expr.* = .{
            .node = .{ .type = .TryExpr, .loc = loc },
            .operand = operand,
            .else_branch = else_branch,
        };
        return expr;
    }
};

/// Array literal
pub const ArrayLiteral = struct {
    node: Node,
    elements: []const *Expr,
    explicit_type: ?[]const u8 = null, // For typed array literals like [16]f32{ ... }

    pub fn init(allocator: std.mem.Allocator, elements: []const *Expr, loc: SourceLocation) !*ArrayLiteral {
        const expr = try allocator.create(ArrayLiteral);
        expr.* = .{
            .node = .{ .type = .ArrayLiteral, .loc = loc },
            .elements = elements,
            .explicit_type = null,
        };
        return expr;
    }
};

/// Array repeat expression [value; count]
pub const ArrayRepeat = struct {
    node: Node,
    value: *Expr,
    count: []const u8,
    /// For expression-based counts (e.g., [val; CONST] instead of [val; 10])
    count_expr: ?*Expr = null,

    pub fn init(allocator: std.mem.Allocator, value: *Expr, count: []const u8, loc: SourceLocation) !*ArrayRepeat {
        const expr = try allocator.create(ArrayRepeat);
        expr.* = .{
            .node = .{ .type = .ArrayRepeat, .loc = loc },
            .value = value,
            .count = count,
            .count_expr = null,
        };
        return expr;
    }

    /// Initialize with an expression for the count (allows const/variable counts)
    pub fn initWithExpr(allocator: std.mem.Allocator, value: *Expr, count_expr: *Expr, loc: SourceLocation) !*ArrayRepeat {
        const expr = try allocator.create(ArrayRepeat);
        expr.* = .{
            .node = .{ .type = .ArrayRepeat, .loc = loc },
            .value = value,
            .count = "", // Empty string, use count_expr instead
            .count_expr = count_expr,
        };
        return expr;
    }
};

/// Map/Dictionary literal entry
pub const MapEntry = struct {
    key: *Expr,
    value: *Expr,
};

/// Map/Dictionary literal expression.
///
/// Represents a dictionary/map literal with key-value pairs.
///
/// Example: `{"key": "value", "foo": 123}`
pub const MapLiteral = struct {
    node: Node,
    entries: []const MapEntry,

    pub fn init(allocator: std.mem.Allocator, entries: []const MapEntry, loc: SourceLocation) !*MapLiteral {
        const expr = try allocator.create(MapLiteral);
        expr.* = .{
            .node = .{ .type = .MapLiteral, .loc = loc },
            .entries = entries,
        };
        return expr;
    }
};

/// Type cast expression (value as Type)
pub const TypeCastExpr = struct {
    node: Node,
    value: *Expr,
    target_type: []const u8,

    pub fn init(allocator: std.mem.Allocator, value: *Expr, target_type: []const u8, loc: SourceLocation) !*TypeCastExpr {
        const expr = try allocator.create(TypeCastExpr);
        expr.* = .{
            .node = .{ .type = .TypeCastExpr, .loc = loc },
            .value = value,
            .target_type = target_type,
        };
        return expr;
    }
};

/// Index expression (array[index])
pub const IndexExpr = struct {
    node: Node,
    array: *Expr,
    index: *Expr,

    pub fn init(allocator: std.mem.Allocator, array: *Expr, index: *Expr, loc: SourceLocation) !*IndexExpr {
        const expr = try allocator.create(IndexExpr);
        expr.* = .{
            .node = .{ .type = .IndexExpr, .loc = loc },
            .array = array,
            .index = index,
        };
        return expr;
    }
};

/// Member access expression (struct.field)
pub const MemberExpr = struct {
    node: Node,
    object: *Expr,
    member: []const u8,
    /// True when the parser saw `::` rather than `.`, allowing a following
    /// call to lower into `StaticCallExpr` without losing path syntax.
    is_static: bool = false,

    pub fn init(allocator: std.mem.Allocator, object: *Expr, member: []const u8, loc: SourceLocation) !*MemberExpr {
        const expr = try allocator.create(MemberExpr);
        expr.* = .{
            .node = .{ .type = .MemberExpr, .loc = loc },
            .object = object,
            .member = member,
            .is_static = false,
        };
        return expr;
    }
};

/// Range expression (e.g., 0..10, 1..=100)
pub const RangeExpr = struct {
    node: Node,
    start: *Expr,
    end: *Expr,
    inclusive: bool, // true for ..=, false for ..
    /// Optional step for strided iteration: `for i in 0..10 step 2`.
    /// When null, the step defaults to 1. The parser only sets this for
    /// for-loop ranges; free-standing range expressions always have it
    /// null and use step 1.
    step: ?*Expr = null,

    pub fn init(allocator: std.mem.Allocator, start: *Expr, end: *Expr, inclusive: bool, loc: SourceLocation) !*RangeExpr {
        const expr = try allocator.create(RangeExpr);
        expr.* = .{
            .node = .{ .type = .RangeExpr, .loc = loc },
            .start = start,
            .end = end,
            .inclusive = inclusive,
        };
        return expr;
    }
};

/// Slice expression (e.g., array[1..3], array[..5], array[2..])
pub const SliceExpr = struct {
    node: Node,
    array: *Expr,
    start: ?*Expr, // null means slice from beginning
    end: ?*Expr, // null means slice to end
    inclusive: bool, // true for ..=, false for ..

    pub fn init(allocator: std.mem.Allocator, array: *Expr, start: ?*Expr, end: ?*Expr, inclusive: bool, loc: SourceLocation) !*SliceExpr {
        const expr = try allocator.create(SliceExpr);
        expr.* = .{
            .node = .{ .type = .SliceExpr, .loc = loc },
            .array = array,
            .start = start,
            .end = end,
            .inclusive = inclusive,
        };
        return expr;
    }
};

/// Ternary expression (condition ? true_val : false_val)
pub const TernaryExpr = struct {
    node: Node,
    condition: *Expr,
    true_val: *Expr,
    false_val: *Expr,

    pub fn init(allocator: std.mem.Allocator, condition: *Expr, true_val: *Expr, false_val: *Expr, loc: SourceLocation) !*TernaryExpr {
        const expr = try allocator.create(TernaryExpr);
        expr.* = .{
            .node = .{ .type = .TernaryExpr, .loc = loc },
            .condition = condition,
            .true_val = true_val,
            .false_val = false_val,
        };
        return expr;
    }
};

/// Pipe expression (value |> function)
pub const PipeExpr = struct {
    node: Node,
    left: *Expr,
    right: *Expr,

    pub fn init(allocator: std.mem.Allocator, left: *Expr, right: *Expr, loc: SourceLocation) !*PipeExpr {
        const expr = try allocator.create(PipeExpr);
        expr.* = .{
            .node = .{ .type = .PipeExpr, .loc = loc },
            .left = left,
            .right = right,
        };
        return expr;
    }
};

/// Spread expression (...array)
pub const SpreadExpr = struct {
    node: Node,
    operand: *Expr,

    pub fn init(allocator: std.mem.Allocator, operand: *Expr, loc: SourceLocation) !*SpreadExpr {
        const expr = try allocator.create(SpreadExpr);
        expr.* = .{
            .node = .{ .type = .SpreadExpr, .loc = loc },
            .operand = operand,
        };
        return expr;
    }
};

/// Null coalescing expression (value ?? default)
pub const NullCoalesceExpr = struct {
    node: Node,
    left: *Expr,
    right: *Expr,

    pub fn init(allocator: std.mem.Allocator, left: *Expr, right: *Expr, loc: SourceLocation) !*NullCoalesceExpr {
        const expr = try allocator.create(NullCoalesceExpr);
        expr.* = .{
            .node = .{ .type = .NullCoalesceExpr, .loc = loc },
            .left = left,
            .right = right,
        };
        return expr;
    }
};

/// Safe navigation expression (object?.member)
pub const SafeNavExpr = struct {
    node: Node,
    object: *Expr,
    member: []const u8,

    pub fn init(allocator: std.mem.Allocator, object: *Expr, member: []const u8, loc: SourceLocation) !*SafeNavExpr {
        const expr = try allocator.create(SafeNavExpr);
        expr.* = .{
            .node = .{ .type = .SafeNavExpr, .loc = loc },
            .object = object,
            .member = member,
        };
        return expr;
    }
};

/// Elvis expression (value ?: default) - alias for null coalescing
pub const ElvisExpr = struct {
    node: Node,
    left: *Expr,
    right: *Expr,

    pub fn init(allocator: std.mem.Allocator, left: *Expr, right: *Expr, loc: SourceLocation) !*ElvisExpr {
        const expr = try allocator.create(ElvisExpr);
        expr.* = .{
            .node = .{ .type = .ElvisExpr, .loc = loc },
            .left = left,
            .right = right,
        };
        return expr;
    }
};

/// Safe index expression (array?[index]) - returns null if array is null or index out of bounds
pub const SafeIndexExpr = struct {
    node: Node,
    object: *Expr,
    index: *Expr,

    pub fn init(allocator: std.mem.Allocator, object: *Expr, index: *Expr, loc: SourceLocation) !*SafeIndexExpr {
        const expr = try allocator.create(SafeIndexExpr);
        expr.* = .{
            .node = .{ .type = .SafeIndexExpr, .loc = loc },
            .object = object,
            .index = index,
        };
        return expr;
    }
};

/// If expression - if as an expression that returns a value
/// Example: let x = if (cond) { value1 } else { value2 }
pub const IfExpr = struct {
    node: Node,
    condition: *Expr,
    then_branch: *Expr,
    else_branch: *Expr,

    pub fn init(allocator: std.mem.Allocator, condition: *Expr, then_branch: *Expr, else_branch: *Expr, loc: SourceLocation) !*IfExpr {
        const expr = try allocator.create(IfExpr);
        expr.* = .{
            .node = .{ .type = .IfExpr, .loc = loc },
            .condition = condition,
            .then_branch = then_branch,
            .else_branch = else_branch,
        };
        return expr;
    }
};

/// Is expression - type narrowing check
/// Example: if (value is string) { value.len() }
/// Returns true if value is of the specified type, enabling type narrowing in the branch
pub const IsExpr = struct {
    node: Node,
    value: *Expr,
    type_name: []const u8,
    negated: bool, // true for "is not" syntax

    pub fn init(allocator: std.mem.Allocator, value: *Expr, type_name: []const u8, negated: bool, loc: SourceLocation) !*IsExpr {
        const expr = try allocator.create(IsExpr);
        expr.* = .{
            .node = .{ .type = .IsExpr, .loc = loc },
            .value = value,
            .type_name = type_name,
            .negated = negated,
        };
        return expr;
    }
};

/// Block expression - a sequence of statements as an expression
/// Example: { let x = 1; x + 1 }
pub const BlockExpr = struct {
    node: Node,
    statements: []const Stmt,
    /// True only for a source-level `unsafe { ... }` expression. Keeping this
    /// bit in the AST lets semantic passes enforce unsafe operations without
    /// changing the ownership/layout of ordinary block expressions.
    is_unsafe: bool = false,

    pub fn init(allocator: std.mem.Allocator, statements: []const Stmt, loc: SourceLocation) !*BlockExpr {
        const expr = try allocator.create(BlockExpr);
        expr.* = .{
            .node = .{ .type = .BlockExpr, .loc = loc },
            .statements = statements,
        };
        return expr;
    }
};

/// Return expression (for use in match arms and other expression contexts)
pub const ReturnExpr = struct {
    node: Node,
    value: ?*Expr,

    pub fn init(allocator: std.mem.Allocator, value: ?*Expr, loc: SourceLocation) !*ReturnExpr {
        const expr = try allocator.create(ReturnExpr);
        expr.* = .{
            .node = .{ .type = .ReturnExpr, .loc = loc },
            .value = value,
        };
        return expr;
    }
};

/// Match arm for match expressions
pub const MatchExprArm = struct {
    pattern: *Expr,
    guard: ?*Expr,
    body: *Expr,
};

/// Match expression - pattern matching as an expression
/// Example: let x = match value { Ok(v) => v, Err(_) => 0 }
pub const MatchExpr = struct {
    node: Node,
    value: *Expr,
    arms: []const MatchExprArm,

    pub fn init(allocator: std.mem.Allocator, value: *Expr, arms: []const MatchExprArm, loc: SourceLocation) !*MatchExpr {
        const expr = try allocator.create(MatchExpr);
        expr.* = .{
            .node = .{ .type = .MatchExpr, .loc = loc },
            .value = value,
            .arms = arms,
        };
        return expr;
    }
};

/// Tuple expression ((a, b, c))
pub const TupleExpr = struct {
    node: Node,
    elements: []const *Expr,

    pub fn init(allocator: std.mem.Allocator, elements: []const *Expr, loc: SourceLocation) !*TupleExpr {
        const expr = try allocator.create(TupleExpr);
        expr.* = .{
            .node = .{ .type = .TupleExpr, .loc = loc },
            .elements = elements,
        };
        return expr;
    }
};

/// Generic type expression (e.g., Vec<T>, Option<String>)
pub const GenericTypeExpr = struct {
    node: Node,
    base_type: []const u8,
    type_args: []const []const u8,

    pub fn init(allocator: std.mem.Allocator, base_type: []const u8, type_args: []const []const u8, loc: SourceLocation) !*GenericTypeExpr {
        const expr = try allocator.create(GenericTypeExpr);
        expr.* = .{
            .node = .{ .type = .GenericTypeExpr, .loc = loc },
            .base_type = base_type,
            .type_args = type_args,
        };
        return expr;
    }
};

/// Await expression (await future_expr)
pub const AwaitExpr = struct {
    node: Node,
    expression: *Expr,

    pub fn init(allocator: std.mem.Allocator, expression: *Expr, loc: SourceLocation) !*AwaitExpr {
        const expr = try allocator.create(AwaitExpr);
        expr.* = .{
            .node = .{ .type = .AwaitExpr, .loc = loc },
            .expression = expression,
        };
        return expr;
    }
};

/// Spawn expression (`spawn expr`, `spawn(expr)`, `spawn { ... }`)
/// Spawns a concurrent thread or executor task and returns a `JoinHandle<T>`.
pub const SpawnExpr = struct {
    node: Node,
    expression: *Expr,

    pub fn init(allocator: std.mem.Allocator, expression: *Expr, loc: SourceLocation) !*SpawnExpr {
        const expr = try allocator.create(SpawnExpr);
        expr.* = .{
            .node = .{ .type = .SpawnExpr, .loc = loc },
            .expression = expression,
        };
        return expr;
    }
};

/// Comptime expression (comptime expr)
/// Evaluates expression at compile time
pub const ComptimeExpr = struct {
    node: Node,
    expression: *Expr,

    pub fn init(allocator: std.mem.Allocator, expression: *Expr, loc: SourceLocation) !*ComptimeExpr {
        const expr = try allocator.create(ComptimeExpr);
        expr.* = .{
            .node = .{ .type = .ComptimeExpr, .loc = loc },
            .expression = expression,
        };
        return expr;
    }
};

/// Reflection expression (@TypeOf, @sizeOf, @alignOf, @offsetOf, @typeInfo, @fieldName, @fieldType)
pub const ReflectExpr = struct {
    node: Node,
    kind: ReflectKind,
    target: *Expr,
    second_arg: ?*Expr, // For two-arg builtins like @atan2, @min, @max, @pow, and first arg for @memcpy/@memset
    third_arg: ?*Expr, // For three-arg builtins like @memcpy, @memset
    field_name: ?[]const u8, // For @offsetOf, @fieldName, @fieldType
    target_type: ?[]const u8, // For @intToFloat, @floatToInt, @intCast, etc.

    pub const ReflectKind = enum {
        TypeOf, // @TypeOf(expr) - returns type of expression
        SizeOf, // @sizeOf(Type) - returns size in bytes
        /// @targetIs("aarch64") - true when compiling for that architecture.
        /// Folded at compile time so the branch not taken is never emitted,
        /// which is the whole point: a dead branch holding inline assembly
        /// for the other architecture must not reach the assembler.
        TargetIs,
        AlignOf, // @alignOf(Type) - returns alignment in bytes
        OffsetOf, // @offsetOf(Type, "field") - returns field offset
        TypeInfo, // @typeInfo(Type) - returns type metadata
        FieldName, // @fieldName(Type, index) - returns field name
        FieldType, // @fieldType(Type, "field") - returns field type
        IntFromPtr, // @intFromPtr(ptr) - convert pointer to integer
        PtrFromInt, // @ptrFromInt(int) - convert integer to pointer
        Truncate, // @truncate(value) - truncate to smaller type
        As, // @as(Type, value) - explicit type cast
        BitCast, // @bitCast(value) - reinterpret bits as different type
        // Type casting builtins
        IntCast, // @intCast(type, value) - cast to int type
        FloatCast, // @floatCast(type, value) - cast to float type
        PtrCast, // @ptrCast(type, ptr) - cast pointer type
        PtrToInt, // @ptrToInt(ptr) - convert pointer to integer
        IntToFloat, // @intToFloat(value) - convert int to float
        FloatToInt, // @floatToInt(value) - convert float to int
        EnumToInt, // @enumToInt(enum) - convert enum to int
        IntToEnum, // @intToEnum(type, int) - convert int to enum
        // Memory builtins
        // Both 2-arg (Zig 0.11+ slice) and 3-arg (legacy ptr+len) forms accepted.
        MemSet, // @memset(slice, byte) | @memset(ptr, value, len)
        MemCpy, // @memcpy(dst_slice, src_slice) | @memcpy(dest, src, len)
        // Math builtins
        Sqrt, // @sqrt(value) - square root
        Sin, // @sin(value) - sine
        Cos, // @cos(value) - cosine
        Tan, // @tan(value) - tangent
        Acos, // @acos(value) - arc cosine
        Asin, // @asin(value) - arc sine
        Atan, // @atan(value) - arc tangent
        Atan2, // @atan2(y, x) - two-argument arc tangent
        Abs, // @abs(value) - absolute value
        Min, // @min(a, b) - minimum
        Max, // @max(a, b) - maximum
        Floor, // @floor(value) - floor
        Ceil, // @ceil(value) - ceiling
        Pow, // @pow(base, exp) - power
        Exp, // @exp(value) - exponential
        Log, // @log(value) - natural log
        // C-style variadic builtins
        VaStart, // @va_start() | @va_start(ap)
        VaArg, // @va_arg(ap, T)
        VaEnd, // @va_end(ap)
        VaCopy, // @va_copy(dst, src)
        // Opaque external/low-level builtins (@import, @byteSwap, @alignCast, etc.)
        OpaqueBuiltin,
    };

    pub fn init(
        allocator: std.mem.Allocator,
        kind: ReflectKind,
        target: *Expr,
        second_arg: ?*Expr,
        third_arg: ?*Expr,
        field_name: ?[]const u8,
        target_type: ?[]const u8,
        loc: SourceLocation,
    ) !*ReflectExpr {
        const expr = try allocator.create(ReflectExpr);
        expr.* = .{
            .node = .{ .type = .ReflectExpr, .loc = loc },
            .kind = kind,
            .target = target,
            .second_arg = second_arg,
            .third_arg = third_arg,
            .field_name = field_name,
            .target_type = target_type,
        };
        return expr;
    }
};

/// Macro expression (macro invocation with !)
/// Example: debug!("value = {}", value)
pub const MacroExpr = struct {
    node: Node,
    name: []const u8,
    args: []*Expr,

    pub fn init(
        allocator: std.mem.Allocator,
        name: []const u8,
        args: []*Expr,
        loc: SourceLocation,
    ) !*MacroExpr {
        const expr = try allocator.create(MacroExpr);
        expr.* = .{
            .node = .{ .type = .MacroExpr, .loc = loc },
            .name = name,
            .args = args,
        };
        return expr;
    }
};

/// Expression wrapper (tagged union)
pub const Expr = union(NodeType) {
    IntegerLiteral: IntegerLiteral,
    FloatLiteral: FloatLiteral,
    StringLiteral: StringLiteral,
    CharLiteral: CharLiteral,
    InterpolatedString: *InterpolatedString,
    BooleanLiteral: BooleanLiteral,
    NullLiteral: NullLiteral,
    ArrayLiteral: *ArrayLiteral,
    ArrayRepeat: *ArrayRepeat,
    MapLiteral: *MapLiteral,
    Identifier: Identifier,
    BinaryExpr: *BinaryExpr,
    UnaryExpr: *UnaryExpr,
    AssignmentExpr: *AssignmentExpr,
    CallExpr: *CallExpr,
    StaticCallExpr: *StaticCallExpr,
    TryExpr: *TryExpr,
    TypeCastExpr: *TypeCastExpr,
    IndexExpr: *IndexExpr,
    MemberExpr: *MemberExpr,
    RangeExpr: *RangeExpr,
    SliceExpr: *SliceExpr,
    TernaryExpr: *TernaryExpr,
    PipeExpr: *PipeExpr,
    SpreadExpr: *SpreadExpr,
    NullCoalesceExpr: *NullCoalesceExpr,
    SafeNavExpr: *SafeNavExpr,
    ElvisExpr: *ElvisExpr,
    SafeIndexExpr: *SafeIndexExpr,
    IfExpr: *IfExpr,
    IsExpr: *IsExpr,
    ReturnExpr: *ReturnExpr,
    MatchExpr: *MatchExpr,
    TupleExpr: *TupleExpr,
    GenericTypeExpr: *GenericTypeExpr,
    AwaitExpr: *AwaitExpr,
    SpawnExpr: *SpawnExpr,
    ComptimeExpr: *ComptimeExpr,
    ReflectExpr: *ReflectExpr,
    MacroExpr: *MacroExpr,
    InlineAsm: InlineAsm,
    ClosureExpr: *ClosureExpr,
    BlockExpr: *BlockExpr,
    StructLiteral: *StructLiteralExpr,
    TupleStructLiteral: *TupleStructLiteral,
    AnonymousStruct: *AnonymousStruct,
    ArrayComprehension: *ArrayComprehension,
    DictComprehension: *DictComprehension,
    SetComprehension: *SetComprehension,
    NestedComprehension: *NestedComprehension,
    GeneratorExpr: *GeneratorExpr,
    SplatExpr: *SplatExpr,
    ArrayDestructuring: *ArrayDestructuring,
    ObjectDestructuring: *ObjectDestructuring,
    DispatchCall: *DispatchCall,
    ImportDecl: void,
    LetDecl: void,
    TupleDestructureDecl: void,
    ConstDecl: void,
    FnDecl: void,
    ItTestDecl: void,
    StructDecl: void,
    EnumDecl: void,
    TypeAliasDecl: void,
    UnionDecl: void,
    TraitDecl: void,
    ImplDecl: void,
    ExtendDecl: *ExtendDecl,
    AssertStmt: void,
    ReturnStmt: void,
    IfStmt: void,
    IfLetStmt: void,
    WhileStmt: void,
    DoWhileStmt: void,
    ForStmt: void,
    SwitchStmt: void,
    CaseClause: void,
    MatchStmt: void,
    MatchArm: void,
    TryStmt: void,
    CatchClause: void,
    DeferStmt: void,
    BlockStmt: void,
    ExprStmt: void,
    BreakStmt: void,
    ContinueStmt: void,
    Program: void,

    pub fn getLocation(self: Expr) SourceLocation {
        return switch (self) {
            .IntegerLiteral => |lit| lit.node.loc,
            .FloatLiteral => |lit| lit.node.loc,
            .StringLiteral => |lit| lit.node.loc,
            .CharLiteral => |lit| lit.node.loc,
            .BooleanLiteral => |lit| lit.node.loc,
            .NullLiteral => |lit| lit.node.loc,
            .ArrayLiteral => |lit| lit.node.loc,
            .ArrayRepeat => |lit| lit.node.loc,
            .MapLiteral => |lit| lit.node.loc,
            .StructLiteral => |lit| lit.node.loc,
            .Identifier => |id| id.node.loc,
            .BinaryExpr => |expr| expr.node.loc,
            .UnaryExpr => |expr| expr.node.loc,
            .AssignmentExpr => |expr| expr.node.loc,
            .CallExpr => |expr| expr.node.loc,
            .StaticCallExpr => |expr| expr.node.loc,
            .TryExpr => |expr| expr.node.loc,
            .TypeCastExpr => |expr| expr.node.loc,
            .IndexExpr => |expr| expr.node.loc,
            .MemberExpr => |expr| expr.node.loc,
            .RangeExpr => |expr| expr.node.loc,
            .SliceExpr => |expr| expr.node.loc,
            .TernaryExpr => |expr| expr.node.loc,
            .PipeExpr => |expr| expr.node.loc,
            .SpreadExpr => |expr| expr.node.loc,
            .NullCoalesceExpr => |expr| expr.node.loc,
            .SafeNavExpr => |expr| expr.node.loc,
            .ElvisExpr => |expr| expr.node.loc,
            .SafeIndexExpr => |expr| expr.node.loc,
            .IfExpr => |expr| expr.node.loc,
            .MatchExpr => |expr| expr.node.loc,
            .TupleExpr => |expr| expr.node.loc,
            .GenericTypeExpr => |expr| expr.node.loc,
            .AwaitExpr => |expr| expr.node.loc,
            .SpawnExpr => |expr| expr.node.loc,
            .ClosureExpr => |expr| expr.node.loc,
            .BlockExpr => |expr| expr.node.loc,
            .InterpolatedString => |expr| expr.node.loc,
            .ReturnExpr => |expr| expr.node.loc,
            .ComptimeExpr => |expr| expr.node.loc,
            .ReflectExpr => |expr| expr.node.loc,
            .MacroExpr => |expr| expr.node.loc,
            .InlineAsm => |asm_| asm_.node.loc,
            .TupleStructLiteral => |expr| expr.node.loc,
            .AnonymousStruct => |expr| expr.node.loc,
            .ArrayComprehension => |expr| expr.node.loc,
            .DictComprehension => |expr| expr.node.loc,
            .SetComprehension => |expr| expr.node.loc,
            .NestedComprehension => |expr| expr.node.loc,
            .GeneratorExpr => |expr| expr.node.loc,
            .SplatExpr => |expr| expr.node.loc,
            .ArrayDestructuring => |expr| expr.node.loc,
            .ObjectDestructuring => |expr| expr.node.loc,
            .DispatchCall => |expr| expr.node.loc,
            .IsExpr => |expr| expr.node.loc,
            .ExtendDecl => |expr| expr.node.loc,
            else => std.debug.panic("getLocation called on non-expression variant: {s}", .{@tagName(self)}),
        };
    }
};

/// Function parameter
pub const Parameter = struct {
    name: []const u8,
    type_name: []const u8,
    default_value: ?*Expr,
    loc: SourceLocation,
    /// True for C-style variadic parameters declared as `name: ...`
    /// (e.g. `fn kprintf(fmt: &str, args: ...)`). When set, `type_name`
    /// is the placeholder `"..."` and the parameter must be the last
    /// in the parameter list. Full va_args lowering is left to codegen
    /// for now; the type checker / codegen can treat it as an opaque
    /// pass-through identifier so printf-family forwarders compile.
    is_variadic: bool = false,
};

/// Import declaration
/// Represents an import statement like: import basics/os/serial
/// Supports aliasing: import basics/os/serial as Serial
pub const ImportDecl = struct {
    node: Node,
    /// Module path segments (e.g., ["basics", "os", "serial"])
    path: []const []const u8,
    /// Optional import list (e.g., { Serial, init })
    imports: ?[]const []const u8,
    /// Optional alias for the module (e.g., "as Serial")
    alias: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, path: []const []const u8, imports: ?[]const []const u8, alias: ?[]const u8, loc: SourceLocation) !*ImportDecl {
        const decl = try allocator.create(ImportDecl);
        decl.* = .{
            .node = .{ .type = .ImportDecl, .loc = loc },
            .path = path,
            .imports = imports,
            .alias = alias,
        };
        return decl;
    }
};

/// Let declaration
pub const LetDecl = struct {
    node: Node,
    name: []const u8,
    type_name: ?[]const u8,
    value: ?*Expr,
    is_mutable: bool,
    is_public: bool = false,
    /// True when this binding was declared with the `static` keyword.
    /// Distinguishes module-level long-lived storage from stack-local
    /// `let`. `static` alone is immutable; `static mut` additionally
    /// sets is_mutable = true.
    is_static: bool = false,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, type_name: ?[]const u8, value: ?*Expr, is_mutable: bool, loc: SourceLocation) !*LetDecl {
        const decl = try allocator.create(LetDecl);
        decl.* = .{
            .node = .{ .type = .LetDecl, .loc = loc },
            .name = name,
            .type_name = type_name,
            .value = value,
            .is_mutable = is_mutable,
        };
        return decl;
    }
};

/// Tuple destructuring declaration: let (a, b) = expr
pub const TupleDestructureDecl = struct {
    node: Node,
    names: []const []const u8,
    value: *Expr,
    is_mutable: bool,

    pub fn init(allocator: std.mem.Allocator, names: []const []const u8, value: *Expr, is_mutable: bool, loc: SourceLocation) !*TupleDestructureDecl {
        const decl = try allocator.create(TupleDestructureDecl);
        decl.* = .{
            .node = .{ .type = .TupleDestructureDecl, .loc = loc },
            .names = names,
            .value = value,
            .is_mutable = is_mutable,
        };
        return decl;
    }
};

/// Assert statement
pub const AssertStmt = struct {
    node: Node,
    condition: *Expr,
    message: ?*Expr, // Optional message expression

    pub fn init(allocator: std.mem.Allocator, condition: *Expr, message: ?*Expr, loc: SourceLocation) !*AssertStmt {
        const stmt = try allocator.create(AssertStmt);
        stmt.* = .{
            .node = .{ .type = .AssertStmt, .loc = loc },
            .condition = condition,
            .message = message,
        };
        return stmt;
    }
};

/// Return statement
pub const ReturnStmt = struct {
    node: Node,
    value: ?*Expr,

    pub fn init(allocator: std.mem.Allocator, value: ?*Expr, loc: SourceLocation) !*ReturnStmt {
        const stmt = try allocator.create(ReturnStmt);
        stmt.* = .{
            .node = .{ .type = .ReturnStmt, .loc = loc },
            .value = value,
        };
        return stmt;
    }
};

/// If statement
pub const IfStmt = struct {
    node: Node,
    condition: *Expr,
    then_block: *BlockStmt,
    else_block: ?*BlockStmt,

    pub fn init(allocator: std.mem.Allocator, condition: *Expr, then_block: *BlockStmt, else_block: ?*BlockStmt, loc: SourceLocation) !*IfStmt {
        const stmt = try allocator.create(IfStmt);
        stmt.* = .{
            .node = .{ .type = .IfStmt, .loc = loc },
            .condition = condition,
            .then_block = then_block,
            .else_block = else_block,
        };
        return stmt;
    }
};

/// If-let statement for pattern matching (e.g., if let Some(x) = expr { ... })
pub const IfLetStmt = struct {
    node: Node,
    pattern: []const u8, // The pattern variant name (e.g., "Some", "Ok")
    binding: ?[]const u8, // The bound variable name (e.g., "x" in Some(x)), null if no binding
    value: *Expr, // The expression being matched
    then_block: *BlockStmt,
    else_block: ?*BlockStmt,

    pub fn init(allocator: std.mem.Allocator, pattern: []const u8, binding: ?[]const u8, value: *Expr, then_block: *BlockStmt, else_block: ?*BlockStmt, loc: SourceLocation) !*IfLetStmt {
        const stmt = try allocator.create(IfLetStmt);
        stmt.* = .{
            .node = .{ .type = .IfLetStmt, .loc = loc },
            .pattern = pattern,
            .binding = binding,
            .value = value,
            .then_block = then_block,
            .else_block = else_block,
        };
        return stmt;
    }
};

/// While statement with optional label for break/continue
pub const WhileStmt = struct {
    node: Node,
    condition: *Expr,
    body: *BlockStmt,
    /// Optional label for labeled break/continue (e.g., 'outer: while ...)
    label: ?[]const u8 = null,
    /// Optional Zig-style continue-expression: `while (cond) : (cexpr) { ... }`.
    /// When present, `cexpr` is evaluated after each body iteration AND on
    /// `continue` jumps, immediately before the next condition test.
    continue_expr: ?*Expr = null,

    pub fn init(allocator: std.mem.Allocator, condition: *Expr, body: *BlockStmt, loc: SourceLocation) !*WhileStmt {
        const stmt = try allocator.create(WhileStmt);
        stmt.* = .{
            .node = .{ .type = .WhileStmt, .loc = loc },
            .condition = condition,
            .body = body,
            .label = null,
            .continue_expr = null,
        };
        return stmt;
    }

    pub fn initWithLabel(allocator: std.mem.Allocator, condition: *Expr, body: *BlockStmt, label: []const u8, loc: SourceLocation) !*WhileStmt {
        const stmt = try allocator.create(WhileStmt);
        stmt.* = .{
            .node = .{ .type = .WhileStmt, .loc = loc },
            .condition = condition,
            .body = body,
            .label = label,
            .continue_expr = null,
        };
        return stmt;
    }

    /// Initialize with an explicit continue-expression and optional label.
    pub fn initWithContinueExpr(
        allocator: std.mem.Allocator,
        condition: *Expr,
        body: *BlockStmt,
        continue_expr: ?*Expr,
        label: ?[]const u8,
        loc: SourceLocation,
    ) !*WhileStmt {
        const stmt = try allocator.create(WhileStmt);
        stmt.* = .{
            .node = .{ .type = .WhileStmt, .loc = loc },
            .condition = condition,
            .body = body,
            .label = label,
            .continue_expr = continue_expr,
        };
        return stmt;
    }
};

/// For statement with optional label for break/continue
pub const ForStmt = struct {
    node: Node,
    iterator: []const u8,
    iterable: *Expr,
    body: *BlockStmt,
    /// Optional index variable for enumerate (e.g., for i, item in items)
    index: ?[]const u8 = null,
    /// Optional tuple bindings for destructuring (e.g., for (a, b, c) in items)
    tuple_bindings: ?[]const []const u8 = null,
    /// Optional label for labeled break/continue (e.g., 'outer: for ...)
    label: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, iterator: []const u8, iterable: *Expr, body: *BlockStmt, index: ?[]const u8, loc: SourceLocation) !*ForStmt {
        const stmt = try allocator.create(ForStmt);
        stmt.* = .{
            .node = .{ .type = .ForStmt, .loc = loc },
            .iterator = iterator,
            .iterable = iterable,
            .body = body,
            .index = index,
            .tuple_bindings = null,
            .label = null,
        };
        return stmt;
    }

    /// Initialize with tuple destructuring bindings
    pub fn initWithTuple(allocator: std.mem.Allocator, bindings: []const []const u8, iterable: *Expr, body: *BlockStmt, loc: SourceLocation) !*ForStmt {
        const stmt = try allocator.create(ForStmt);
        stmt.* = .{
            .node = .{ .type = .ForStmt, .loc = loc },
            .iterator = "", // Empty when using tuple bindings
            .iterable = iterable,
            .body = body,
            .index = null,
            .tuple_bindings = bindings,
            .label = null,
        };
        return stmt;
    }

    /// Initialize with a label for break/continue
    pub fn initWithLabel(allocator: std.mem.Allocator, iterator: []const u8, iterable: *Expr, body: *BlockStmt, index: ?[]const u8, label: []const u8, loc: SourceLocation) !*ForStmt {
        const stmt = try allocator.create(ForStmt);
        stmt.* = .{
            .node = .{ .type = .ForStmt, .loc = loc },
            .iterator = iterator,
            .iterable = iterable,
            .body = body,
            .index = index,
            .tuple_bindings = null,
            .label = label,
        };
        return stmt;
    }
};

/// Do-while statement (do { ... } while condition)
pub const DoWhileStmt = struct {
    node: Node,
    body: *BlockStmt,
    condition: *Expr,

    pub fn init(allocator: std.mem.Allocator, body: *BlockStmt, condition: *Expr, loc: SourceLocation) !*DoWhileStmt {
        const stmt = try allocator.create(DoWhileStmt);
        stmt.* = .{
            .node = .{ .type = .DoWhileStmt, .loc = loc },
            .body = body,
            .condition = condition,
        };
        return stmt;
    }
};

/// Case clause for switch statement
pub const CaseClause = struct {
    node: Node,
    patterns: []const *Expr, // Can match multiple patterns
    body: []const Stmt,
    is_default: bool,

    pub fn init(allocator: std.mem.Allocator, patterns: []const *Expr, body: []const Stmt, is_default: bool, loc: SourceLocation) !*CaseClause {
        const clause = try allocator.create(CaseClause);
        clause.* = .{
            .node = .{ .type = .CaseClause, .loc = loc },
            .patterns = patterns,
            .body = body,
            .is_default = is_default,
        };
        return clause;
    }
};

/// Switch statement (switch value { case 1: ..., default: ... })
pub const SwitchStmt = struct {
    node: Node,
    value: *Expr,
    cases: []const *CaseClause,

    pub fn init(allocator: std.mem.Allocator, value: *Expr, cases: []const *CaseClause, loc: SourceLocation) !*SwitchStmt {
        const stmt = try allocator.create(SwitchStmt);
        stmt.* = .{
            .node = .{ .type = .SwitchStmt, .loc = loc },
            .value = value,
            .cases = cases,
        };
        return stmt;
    }
};

/// Pattern matching statement
/// match value {
///     Pattern1 => expr1,
///     Pattern2 if guard => expr2,
///     _ => default
/// }
pub const MatchStmt = struct {
    node: Node,
    value: *Expr,
    arms: []const *MatchArm,

    pub fn init(allocator: std.mem.Allocator, value: *Expr, arms: []const *MatchArm, loc: SourceLocation) !*MatchStmt {
        const stmt = try allocator.create(MatchStmt);
        stmt.* = .{
            .node = .{ .type = .MatchStmt, .loc = loc },
            .value = value,
            .arms = arms,
        };
        return stmt;
    }
};

/// Match arm with pattern and optional guard
pub const MatchArm = struct {
    node: Node,
    pattern: *Pattern,
    guard: ?*Expr, // Optional guard expression (if condition)
    body: *Expr, // Expression to evaluate if pattern matches

    pub fn init(
        allocator: std.mem.Allocator,
        pattern: *Pattern,
        guard: ?*Expr,
        body: *Expr,
        loc: SourceLocation,
    ) !*MatchArm {
        const arm = try allocator.create(MatchArm);
        arm.* = .{
            .node = .{ .type = .MatchArm, .loc = loc },
            .pattern = pattern,
            .guard = guard,
            .body = body,
        };
        return arm;
    }
};

/// Pattern for destructuring and pattern matching.
///
/// Patterns are used in match expressions and destructuring assignments
/// to match values and extract components. They support:
/// - Literal matching (exact value comparison)
/// - Variable binding (capture matched values)
/// - Structural destructuring (tuples, arrays, structs)
/// - Variant matching (enum pattern matching)
/// - Guards and or-patterns for complex conditions
///
/// Examples:
/// ```home
/// match value {
///   0 => "zero",                    // Literal pattern
///   x => "other",                   // Identifier binding
///   (a, b) => "tuple",              // Tuple destructure
///   [first, ...rest] => "array",    // Array with rest
///   Point { x, y } => "struct",     // Struct destructure
///   Some(v) => "variant",           // Enum variant
///   1..10 => "range",               // Range pattern
///   A | B | C => "alternatives",    // Or pattern
/// }
/// ```
pub const Pattern = union(enum) {
    // Literal patterns
    IntLiteral: i64,
    FloatLiteral: f64,
    StringLiteral: []const u8,
    BoolLiteral: bool,

    // Identifier pattern (binds variable)
    Identifier: []const u8,

    // Wildcard pattern (_)
    Wildcard,

    // Tuple pattern: (a, b, c)
    Tuple: []const *Pattern,

    // Array pattern: [a, b, c] or [head, ...tail]
    Array: struct {
        elements: []const *Pattern,
        rest: ?[]const u8, // For spread pattern
    },

    // Struct pattern: Point { x, y } or Point { x: px, y: py }
    Struct: struct {
        name: []const u8,
        fields: []const FieldPattern,
    },

    // Enum variant pattern: Some(value) or None
    EnumVariant: struct {
        variant: []const u8,
        payload: ?*Pattern,
    },

    // Range pattern: 1..10 or 'a'..'z'
    Range: struct {
        start: *Expr,
        end: *Expr,
        inclusive: bool,
    },

    // Or pattern: A | B | C
    Or: []const *Pattern,

    // As pattern: pattern @ identifier
    // Binds the matched value to a name while also matching the pattern
    // Example: Some(x) @ result => use both x and result
    As: struct {
        pattern: *Pattern,
        identifier: []const u8,
    },

    pub const FieldPattern = struct {
        name: []const u8,
        pattern: *Pattern,
        shorthand: bool, // true for { x } instead of { x: x }
    };
};

/// Catch clause for try statement
pub const CatchClause = struct {
    node: Node,
    error_name: ?[]const u8, // null for catch-all
    body: *BlockStmt,

    pub fn init(allocator: std.mem.Allocator, error_name: ?[]const u8, body: *BlockStmt, loc: SourceLocation) !*CatchClause {
        const clause = try allocator.create(CatchClause);
        clause.* = .{
            .node = .{ .type = .CatchClause, .loc = loc },
            .error_name = error_name,
            .body = body,
        };
        return clause;
    }
};

/// Try-catch-finally statement
pub const TryStmt = struct {
    node: Node,
    try_block: *BlockStmt,
    catch_clauses: []const *CatchClause,
    finally_block: ?*BlockStmt,

    pub fn init(allocator: std.mem.Allocator, try_block: *BlockStmt, catch_clauses: []const *CatchClause, finally_block: ?*BlockStmt, loc: SourceLocation) !*TryStmt {
        const stmt = try allocator.create(TryStmt);
        stmt.* = .{
            .node = .{ .type = .TryStmt, .loc = loc },
            .try_block = try_block,
            .catch_clauses = catch_clauses,
            .finally_block = finally_block,
        };
        return stmt;
    }
};

/// Defer / errdefer statement (`defer expr` or `errdefer expr`)
pub const DeferStmt = struct {
    node: Node,
    body: *Expr,
    /// True for `errdefer` (runs only when exiting via error / `?` unwind; infallible).
    is_errdefer: bool = false,

    pub fn init(allocator: std.mem.Allocator, body: *Expr, loc: SourceLocation) !*DeferStmt {
        const stmt = try allocator.create(DeferStmt);
        stmt.* = .{
            .node = .{ .type = .DeferStmt, .loc = loc },
            .body = body,
        };
        return stmt;
    }
};

/// Break statement with optional label
/// Examples: break, break 'outer_loop
pub const BreakStmt = struct {
    node: Node,
    label: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, label: ?[]const u8, loc: SourceLocation) !*BreakStmt {
        const stmt = try allocator.create(BreakStmt);
        stmt.* = .{
            .node = .{ .type = .BreakStmt, .loc = loc },
            .label = label,
        };
        return stmt;
    }
};

/// Continue statement with optional label
/// Examples: continue, continue 'outer_loop
pub const ContinueStmt = struct {
    node: Node,
    label: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, label: ?[]const u8, loc: SourceLocation) !*ContinueStmt {
        const stmt = try allocator.create(ContinueStmt);
        stmt.* = .{
            .node = .{ .type = .ContinueStmt, .loc = loc },
            .label = label,
        };
        return stmt;
    }
};

/// Statement wrapper
pub const Stmt = union(NodeType) {
    // Unused expression variants (for union completeness)
    IntegerLiteral: void,
    FloatLiteral: void,
    StringLiteral: void,
    CharLiteral: void,
    InterpolatedString: void,
    BooleanLiteral: void,
    NullLiteral: void,
    ArrayLiteral: void,
    ArrayRepeat: void,
    MapLiteral: void,
    Identifier: void,
    BinaryExpr: void,
    UnaryExpr: void,
    AssignmentExpr: void,
    CallExpr: void,
    StaticCallExpr: void,
    TryExpr: void,
    TypeCastExpr: void,
    IndexExpr: void,
    MemberExpr: void,
    RangeExpr: void,
    SliceExpr: void,
    TernaryExpr: void,
    PipeExpr: void,
    SpreadExpr: void,
    NullCoalesceExpr: void,
    SafeNavExpr: void,
    ElvisExpr: void,
    SafeIndexExpr: void,
    IfExpr: void,
    IsExpr: void,
    ReturnExpr: void,
    MatchExpr: void,
    TupleExpr: void,
    GenericTypeExpr: void,
    AwaitExpr: void,
    SpawnExpr: void,
    ComptimeExpr: void,
    ReflectExpr: void,
    MacroExpr: void,
    InlineAsm: void,
    ClosureExpr: void,
    BlockExpr: void,
    StructLiteral: void, // Handled via pointer deinit
    TupleStructLiteral: void,
    AnonymousStruct: void,
    ArrayComprehension: *ArrayComprehension,
    DictComprehension: *DictComprehension,
    SetComprehension: *SetComprehension,
    NestedComprehension: *NestedComprehension,
    GeneratorExpr: *GeneratorExpr,
    SplatExpr: void,
    ArrayDestructuring: void,
    ObjectDestructuring: void,
    DispatchCall: void,

    // Statement variants (order must match NodeType enum)
    ImportDecl: *ImportDecl,
    LetDecl: *LetDecl,
    TupleDestructureDecl: *TupleDestructureDecl,
    ConstDecl: void,
    FnDecl: *FnDecl,
    ItTestDecl: *ItTestDecl,
    StructDecl: *StructDecl,
    EnumDecl: *EnumDecl,
    TypeAliasDecl: *TypeAliasDecl,
    UnionDecl: *UnionDecl,
    TraitDecl: *TraitDecl,
    ImplDecl: *ImplDecl,
    ExtendDecl: *ExtendDecl,
    AssertStmt: *AssertStmt,
    ReturnStmt: *ReturnStmt,
    IfStmt: *IfStmt,
    IfLetStmt: *IfLetStmt,
    WhileStmt: *WhileStmt,
    DoWhileStmt: *DoWhileStmt,
    ForStmt: *ForStmt,
    SwitchStmt: *SwitchStmt,
    CaseClause: *CaseClause,
    MatchStmt: *MatchStmt,
    MatchArm: *MatchArm,
    TryStmt: *TryStmt,
    CatchClause: *CatchClause,
    DeferStmt: *DeferStmt,
    BlockStmt: *BlockStmt,
    ExprStmt: *Expr,
    BreakStmt: *BreakStmt,
    ContinueStmt: *ContinueStmt,
    Program: void,
};

/// Block statement
pub const BlockStmt = struct {
    node: Node,
    statements: []Stmt,
    /// True only for a source-level `unsafe { ... }` statement.
    is_unsafe: bool = false,

    pub fn init(allocator: std.mem.Allocator, statements: []Stmt, loc: SourceLocation) !*BlockStmt {
        const block = try allocator.create(BlockStmt);
        block.* = .{
            .node = .{ .type = .BlockStmt, .loc = loc },
            .statements = statements,
        };
        return block;
    }
};

/// Struct field
pub const StructField = struct {
    name: []const u8,
    type_name: []const u8,
    loc: SourceLocation,
    bit_width: ?u32 = null, // For bitfield: number of bits (e.g., `x: u32:4` = 4 bits)
    default_value: ?*Expr = null, // Default value for the field
};

/// Struct layout specification
pub const StructLayout = enum {
    Auto, // Default ABI-compatible layout
    Packed, // No padding, fields packed tightly
    Extern, // C-compatible layout for FFI
    Aligned, // Explicit alignment specified
};

/// Struct declaration
pub const StructDecl = struct {
    node: Node,
    name: []const u8,
    fields: []const StructField,
    type_params: []const GenericParam, // Generic type parameters with optional trait bounds
    methods: []const *FnDecl = &.{}, // Methods defined inside struct body
    is_public: bool = false,
    attributes: []const Attribute = &.{},
    doc_comment: ?[]const u8 = null, // Documentation comment (/// ...)
    layout: StructLayout = .Auto, // Struct memory layout
    alignment: ?u32 = null, // Explicit alignment in bytes (for Aligned layout)
    /// Backing integer type of a bitfield struct, from either
    /// `packed struct(u64) { ... }` or `packed struct Name: u64 { ... }`.
    /// When set, the struct IS that integer and its fields are bit ranges
    /// within it, so codegen must extract and insert rather than load and
    /// store at byte offsets.
    backing_type: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, fields: []const StructField, type_params: []const GenericParam, loc: SourceLocation) !*StructDecl {
        const decl = try allocator.create(StructDecl);
        decl.* = .{
            .node = .{ .type = .StructDecl, .loc = loc },
            .name = name,
            .fields = fields,
            .type_params = type_params,
        };
        return decl;
    }

    pub fn initWithMethods(allocator: std.mem.Allocator, name: []const u8, fields: []const StructField, type_params: []const GenericParam, methods: []const *FnDecl, loc: SourceLocation) !*StructDecl {
        const decl = try allocator.create(StructDecl);
        decl.* = .{
            .node = .{ .type = .StructDecl, .loc = loc },
            .name = name,
            .fields = fields,
            .type_params = type_params,
            .methods = methods,
        };
        return decl;
    }

    pub fn isGeneric(self: *const StructDecl) bool {
        return self.type_params.len > 0;
    }
};

/// Enum variant
pub const EnumVariant = struct {
    name: []const u8,
    data_type: ?[]const u8, // Optional associated data type
    value: ?i64 = null, // Optional explicit value assignment (e.g., RED = 0)
};

/// Enum declaration
pub const EnumDecl = struct {
    node: Node,
    name: []const u8,
    variants: []const EnumVariant,
    /// Methods defined inside the enum body (Zig-style associated
    /// functions: `pub fn foo(self: EnumName) ... { ... }`). Empty
    /// when the enum body has only variants.
    methods: []const *FnDecl = &.{},
    is_public: bool = false,
    attributes: []const Attribute = &.{},
    /// Optional explicit tag (discriminant) type. Supports both
    /// `enum Name: u8 { ... }` (TS-style colon form) and the
    /// Zig-style `enum(u8) { ... }` form. Null means the compiler
    /// picks a default tag type based on the variant count.
    tag_type: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, name: []const u8, variants: []const EnumVariant, loc: SourceLocation) !*EnumDecl {
        const decl = try allocator.create(EnumDecl);
        decl.* = .{
            .node = .{ .type = .EnumDecl, .loc = loc },
            .name = name,
            .variants = variants,
        };
        return decl;
    }

    pub fn initWithMethods(
        allocator: std.mem.Allocator,
        name: []const u8,
        variants: []const EnumVariant,
        methods: []const *FnDecl,
        loc: SourceLocation,
    ) !*EnumDecl {
        const decl = try allocator.create(EnumDecl);
        decl.* = .{
            .node = .{ .type = .EnumDecl, .loc = loc },
            .name = name,
            .variants = variants,
            .methods = methods,
        };
        return decl;
    }
};

/// Union variant (like enum with data)
pub const UnionVariant = struct {
    name: []const u8,
    type_name: ?[]const u8, // Type of the variant's data
};

/// Union declaration (discriminated union)
pub const UnionDecl = struct {
    node: Node,
    name: []const u8,
    variants: []const UnionVariant,
    is_public: bool = false,
    attributes: []const Attribute = &.{},

    pub fn init(allocator: std.mem.Allocator, name: []const u8, variants: []const UnionVariant, loc: SourceLocation) !*UnionDecl {
        const decl = try allocator.create(UnionDecl);
        decl.* = .{
            .node = .{ .type = .UnionDecl, .loc = loc },
            .name = name,
            .variants = variants,
        };
        return decl;
    }
};

/// Type alias declaration
pub const TypeAliasDecl = struct {
    node: Node,
    name: []const u8,
    name_owned: bool = false,
    /// Function-type aliases (and tuple/array forms) produce a freshly
    /// allocated string here; primitive aliases reuse the token lexeme
    /// (which lives in the lexer's source buffer). The discriminator
    /// `target_type_owned` tells the AST deinit which case applies so
    /// it can free without double-free or freeing into source memory.
    target_type: []const u8,
    target_type_owned: bool = false,
    /// Optional refinement predicate (`type Percent = u64 where self <= 100`, RFC 0003).
    refinement_predicate: ?*Expr = null,
    is_public: bool = false,
    attributes: []const Attribute = &.{},

    pub fn init(allocator: std.mem.Allocator, name: []const u8, target_type: []const u8, loc: SourceLocation) !*TypeAliasDecl {
        const decl = try allocator.create(TypeAliasDecl);
        decl.* = .{
            .node = .{ .type = .TypeAliasDecl, .loc = loc },
            .name = name,
            .target_type = target_type,
        };
        return decl;
    }

    /// Constructor variant used when `target_type` is heap-allocated by
    /// the parser (function-type aliases, tuple/array forms). The AST
    /// takes ownership and frees it during `deinitStmt`.
    pub fn initOwned(allocator: std.mem.Allocator, name: []const u8, target_type: []const u8, loc: SourceLocation) !*TypeAliasDecl {
        const decl = try allocator.create(TypeAliasDecl);
        decl.* = .{
            .node = .{ .type = .TypeAliasDecl, .loc = loc },
            .name = name,
            .target_type = target_type,
            .target_type_owned = true,
        };
        return decl;
    }
};

/// Function declaration
/// Contract clause for design-by-contract
pub const ContractClause = struct {
    /// The condition expression that must hold
    condition: *Expr,
    /// Optional error message when contract fails
    message: ?[]const u8 = null,
    /// Optional return-value binder for `ensures |name| condition`
    result_binding: ?[]const u8 = null,
    /// Source location of the `requires` or `ensures` keyword
    loc: SourceLocation = .{ .line = 0, .column = 0 },
};

pub const FnDecl = struct {
    node: Node,
    name: []const u8,
    params: []const Parameter,
    return_type: ?[]const u8,
    body: *BlockStmt,
    is_async: bool,
    type_params: []const GenericParam,
    is_test: bool = false,
    is_public: bool = false,
    is_exported: bool = false, // export keyword for C ABI exports
    is_inline: bool = false, // inline keyword for inline-hint functions
    /// `unsafe fn name(...)` may perform unsafe operations in its body and
    /// requires an unsafe context at each call site.
    is_unsafe: bool = false,
    is_forward_decl: bool = false, // `fn name(args)` with no body (issue #17): binds the name, no definition emitted
    /// `extern fn name(args)` — the symbol is defined outside Home, by
    /// hand-written assembly or another object file, so it must not be given a
    /// module prefix at any reference site.
    is_extern: bool = false,
    variadic_param: ?VariadicParam = null,
    attributes: []const Attribute = &.{}, // Attributes attached to this function
    doc_comment: ?[]const u8 = null, // Documentation comment (/// ...)
    /// Preconditions that must hold on function entry (requires clauses)
    requires_clauses: []const ContractClause = &.{},
    /// Postconditions that must hold on function exit (ensures clauses)
    /// In ensures clauses, |result| binds the return value
    ensures_clauses: []const ContractClause = &.{},
    /// Declared static capabilities (`fn f() needs { Fs, Clock }`, RFC 0003)
    needs_clauses: []const []const u8 = &.{},
    /// Generic where-clause bounds (`where T: Display + Clone, U: Eq`)
    where_clauses: []const WhereBound = &.{},

    pub fn init(allocator: std.mem.Allocator, name: []const u8, params: []const Parameter, return_type: ?[]const u8, body: *BlockStmt, is_async: bool, type_params: []const GenericParam, is_test: bool, loc: SourceLocation) !*FnDecl {
        const decl = try allocator.create(FnDecl);
        decl.* = .{
            .node = .{ .type = .FnDecl, .loc = loc },
            .name = name,
            .params = params,
            .return_type = return_type,
            .body = body,
            .is_async = is_async,
            .type_params = type_params,
            .is_test = is_test,
        };
        return decl;
    }

    pub fn isGeneric(self: *const FnDecl) bool {
        return self.type_params.len > 0;
    }
};

/// Inline test declaration using it('description') syntax
/// Example: it('can add two numbers') { ... }
pub const ItTestDecl = struct {
    node: Node,
    description: []const u8,
    body: *BlockStmt,

    pub fn init(allocator: std.mem.Allocator, description: []const u8, body: *BlockStmt, loc: SourceLocation) !*ItTestDecl {
        const decl = try allocator.create(ItTestDecl);
        decl.* = .{
            .node = .{ .type = .ItTestDecl, .loc = loc },
            .description = description,
            .body = body,
        };
        return decl;
    }
};

/// Program (top-level)
pub const Program = struct {
    statements: []Stmt,

    pub fn init(allocator: std.mem.Allocator, statements: []Stmt) !*Program {
        const program = try allocator.create(Program);
        program.* = .{
            .statements = statements,
        };
        return program;
    }

    pub fn deinit(self: *Program, allocator: std.mem.Allocator) void {
        // Free all statements recursively
        for (self.statements) |stmt| {
            deinitStmt(stmt, allocator);
        }
        allocator.free(self.statements);
        allocator.destroy(self);
    }

    pub fn deinitStmt(stmt: Stmt, allocator: std.mem.Allocator) void {
        switch (stmt) {
            .ImportDecl => |decl| {
                allocator.free(decl.path);
                if (decl.imports) |imports| allocator.free(imports);
                allocator.destroy(decl);
            },
            .LetDecl => |decl| {
                // Free type_name if allocated (via dupe in parseTypeAnnotation)
                if (decl.type_name) |type_name| {
                    if (type_name.len > 0) {
                        allocator.free(type_name);
                    }
                }
                if (decl.value) |val| deinitExpr(val, allocator);
                allocator.destroy(decl);
            },
            .FnDecl => |decl| {
                // Free type_name strings in params (allocated via dupe in parseTypeAnnotation)
                for (decl.params) |param| {
                    if (param.type_name.len > 0) {
                        allocator.free(param.type_name);
                    }
                    if (param.default_value) |value| deinitExpr(value, allocator);
                }
                // Free return_type if allocated
                if (decl.return_type) |ret_type| {
                    if (ret_type.len > 0) {
                        allocator.free(ret_type);
                    }
                }
                allocator.free(decl.params);
                for (decl.requires_clauses) |clause| {
                    deinitExpr(clause.condition, allocator);
                }
                if (decl.requires_clauses.len > 0) {
                    allocator.free(decl.requires_clauses);
                }
                for (decl.ensures_clauses) |clause| {
                    deinitExpr(clause.condition, allocator);
                }
                if (decl.ensures_clauses.len > 0) {
                    allocator.free(decl.ensures_clauses);
                }
                if (decl.needs_clauses.len > 0) {
                    allocator.free(decl.needs_clauses);
                }
                for (decl.where_clauses) |wc| {
                    if (wc.trait_bounds.len > 0) allocator.free(wc.trait_bounds);
                }
                if (decl.where_clauses.len > 0) {
                    allocator.free(decl.where_clauses);
                }
                for (decl.type_params) |tp| {
                    if (tp.bounds.len > 0) allocator.free(tp.bounds);
                }
                if (decl.type_params.len > 0) {
                    allocator.free(decl.type_params);
                }
                if (decl.variadic_param) |vp| {
                    var vp_copy = vp;
                    vp_copy.deinit(allocator);
                }
                deinitAttributes(decl.attributes, allocator);
                deinitBlockStmt(decl.body, allocator);
                allocator.destroy(decl);
            },
            .ItTestDecl => |decl| {
                deinitBlockStmt(decl.body, allocator);
                allocator.destroy(decl);
            },
            .StructDecl => |decl| {
                if (decl.backing_type) |bt| allocator.free(bt);
                // Free type_name strings and default values in fields
                for (decl.fields) |field| {
                    if (field.type_name.len > 0) {
                        allocator.free(field.type_name);
                    }
                    if (field.default_value) |dv| {
                        deinitExpr(dv, allocator);
                    }
                }
                for (decl.type_params) |tp| {
                    if (tp.bounds.len > 0) allocator.free(tp.bounds);
                }
                if (decl.type_params.len > 0) {
                    allocator.free(decl.type_params);
                }
                // Free methods (they have their own FnDecl nodes)
                for (decl.methods) |method| {
                    deinitStmt(.{ .FnDecl = method }, allocator);
                }
                if (decl.methods.len > 0) {
                    allocator.free(decl.methods);
                }
                allocator.free(decl.fields);
                deinitAttributes(decl.attributes, allocator);
                allocator.destroy(decl);
            },
            .EnumDecl => |decl| {
                if (decl.tag_type) |tag_type| allocator.free(tag_type);
                for (decl.variants) |variant| {
                    if (variant.data_type) |data_type| allocator.free(data_type);
                }
                allocator.free(decl.variants);
                for (decl.methods) |method| {
                    deinitStmt(.{ .FnDecl = method }, allocator);
                }
                if (decl.methods.len > 0) {
                    allocator.free(decl.methods);
                }
                deinitAttributes(decl.attributes, allocator);
                allocator.destroy(decl);
            },
            .UnionDecl => |decl| {
                for (decl.variants) |variant| {
                    if (variant.type_name) |type_name| allocator.free(type_name);
                }
                allocator.free(decl.variants);
                deinitAttributes(decl.attributes, allocator);
                allocator.destroy(decl);
            },
            .TypeAliasDecl => |decl| {
                if (decl.name_owned) allocator.free(decl.name);
                if (decl.target_type_owned) allocator.free(decl.target_type);
                if (decl.refinement_predicate) |pred| deinitExpr(pred, allocator);
                deinitAttributes(decl.attributes, allocator);
                allocator.destroy(decl);
            },
            .TraitDecl => |decl| {
                decl.deinit(allocator);
                allocator.destroy(decl);
            },
            .ImplDecl => |decl| {
                decl.deinit(allocator);
                allocator.destroy(decl);
            },
            .ExtendDecl => |decl| {
                decl.deinit(allocator);
                allocator.destroy(decl);
            },
            .ReturnStmt => |ret| {
                if (ret.value) |val| deinitExpr(val, allocator);
                allocator.destroy(ret);
            },
            .IfStmt => |if_stmt| {
                deinitExpr(if_stmt.condition, allocator);
                deinitBlockStmt(if_stmt.then_block, allocator);
                if (if_stmt.else_block) |else_block| {
                    deinitBlockStmt(else_block, allocator);
                }
                allocator.destroy(if_stmt);
            },
            .WhileStmt => |while_stmt| {
                deinitExpr(while_stmt.condition, allocator);
                if (while_stmt.continue_expr) |cexpr| deinitExpr(cexpr, allocator);
                deinitBlockStmt(while_stmt.body, allocator);
                allocator.destroy(while_stmt);
            },
            .ForStmt => |for_stmt| {
                deinitExpr(for_stmt.iterable, allocator);
                deinitBlockStmt(for_stmt.body, allocator);
                allocator.destroy(for_stmt);
            },
            .BlockStmt => |block| {
                deinitBlockStmt(block, allocator);
            },
            .ExprStmt => |expr| {
                deinitExpr(expr, allocator);
            },
            .AssertStmt => |assert_stmt| {
                deinitExpr(assert_stmt.condition, allocator);
                if (assert_stmt.message) |msg| deinitExpr(msg, allocator);
                allocator.destroy(assert_stmt);
            },
            .DoWhileStmt => |dw| {
                deinitBlockStmt(dw.body, allocator);
                deinitExpr(dw.condition, allocator);
                allocator.destroy(dw);
            },
            .DeferStmt => |defer_stmt| {
                deinitExpr(defer_stmt.body, allocator);
                allocator.destroy(defer_stmt);
            },
            .TryStmt => |try_stmt| {
                deinitBlockStmt(try_stmt.try_block, allocator);
                for (try_stmt.catch_clauses) |cc| {
                    deinitBlockStmt(cc.body, allocator);
                    allocator.destroy(cc);
                }
                allocator.free(try_stmt.catch_clauses);
                if (try_stmt.finally_block) |fb| deinitBlockStmt(fb, allocator);
                allocator.destroy(try_stmt);
            },
            .IfLetStmt => |if_let| {
                deinitExpr(if_let.value, allocator);
                deinitBlockStmt(if_let.then_block, allocator);
                if (if_let.else_block) |eb| deinitBlockStmt(eb, allocator);
                allocator.destroy(if_let);
            },
            .SwitchStmt => |sw| {
                deinitExpr(sw.value, allocator);
                for (sw.cases) |case| {
                    for (case.patterns) |pat| deinitExpr(pat, allocator);
                    for (case.body) |body_stmt| deinitStmt(body_stmt, allocator);
                    allocator.free(case.patterns);
                    allocator.free(case.body);
                    allocator.destroy(case);
                }
                allocator.free(sw.cases);
                allocator.destroy(sw);
            },
            .MatchStmt => |m| {
                deinitExpr(m.value, allocator);
                for (m.arms) |arm| {
                    deinitPattern(arm.pattern, allocator);
                    if (arm.guard) |g| deinitExpr(g, allocator);
                    deinitExpr(arm.body, allocator);
                    allocator.destroy(arm);
                }
                allocator.free(m.arms);
                allocator.destroy(m);
            },
            .TupleDestructureDecl => |td| {
                deinitExpr(td.value, allocator);
                allocator.free(td.names);
                allocator.destroy(td);
            },
            .BreakStmt => |bs| allocator.destroy(bs),
            .ContinueStmt => |cs| allocator.destroy(cs),
            else => {},
        }
    }

    fn deinitAttributes(attributes: []const Attribute, allocator: std.mem.Allocator) void {
        for (attributes) |attribute| {
            var owned = attribute;
            owned.deinit(allocator);
        }
        if (attributes.len > 0) allocator.free(attributes);
    }

    fn deinitPattern(pattern: *Pattern, allocator: std.mem.Allocator) void {
        switch (pattern.*) {
            .StringLiteral => |value| allocator.free(value),
            .Tuple => |elements| {
                for (elements) |element| deinitPattern(element, allocator);
                allocator.free(elements);
            },
            .Array => |array| {
                for (array.elements) |element| deinitPattern(element, allocator);
                allocator.free(array.elements);
            },
            .Struct => |struct_pattern| {
                for (struct_pattern.fields) |field| deinitPattern(field.pattern, allocator);
                allocator.free(struct_pattern.fields);
            },
            .EnumVariant => |variant| {
                if (variant.payload) |payload| deinitPattern(payload, allocator);
            },
            .Range => |range| {
                deinitExpr(range.start, allocator);
                deinitExpr(range.end, allocator);
            },
            .Or => |patterns| {
                for (patterns) |child| deinitPattern(child, allocator);
                allocator.free(patterns);
            },
            .As => |as_pattern| deinitPattern(as_pattern.pattern, allocator),
            else => {},
        }
        allocator.destroy(pattern);
    }

    pub fn deinitBlockStmt(block: *BlockStmt, allocator: std.mem.Allocator) void {
        for (block.statements) |stmt| {
            deinitStmt(stmt, allocator);
        }
        allocator.free(block.statements);
        allocator.destroy(block);
    }

    pub fn deinitExpr(expr: *Expr, allocator: std.mem.Allocator) void {
        switch (expr.*) {
            .BinaryExpr => |binary| {
                deinitExpr(binary.left, allocator);
                deinitExpr(binary.right, allocator);
                allocator.destroy(binary);
            },
            .UnaryExpr => |unary| {
                deinitExpr(unary.operand, allocator);
                allocator.destroy(unary);
            },
            .AssignmentExpr => |assign| {
                deinitExpr(assign.target, allocator);
                deinitExpr(assign.value, allocator);
                allocator.destroy(assign);
            },
            .CallExpr => |call| {
                deinitExpr(call.callee, allocator);
                for (call.args) |arg| {
                    deinitExpr(arg, allocator);
                }
                for (call.named_args) |named_arg| {
                    deinitExpr(named_arg.value, allocator);
                }
                allocator.free(call.args);
                if (call.named_args.len > 0) {
                    allocator.free(call.named_args);
                }
                allocator.destroy(call);
            },
            .ArrayLiteral => |array| {
                for (array.elements) |elem| {
                    deinitExpr(elem, allocator);
                }
                if (array.explicit_type) |explicit_type| allocator.free(explicit_type);
                allocator.free(array.elements);
                allocator.destroy(array);
            },
            .IndexExpr => |index| {
                deinitExpr(index.array, allocator);
                deinitExpr(index.index, allocator);
                allocator.destroy(index);
            },
            .MemberExpr => |member| {
                deinitExpr(member.object, allocator);
                allocator.destroy(member);
            },
            .RangeExpr => |range| {
                deinitExpr(range.start, allocator);
                deinitExpr(range.end, allocator);
                allocator.destroy(range);
            },
            .SliceExpr => |slice| {
                deinitExpr(slice.array, allocator);
                if (slice.start) |start| deinitExpr(start, allocator);
                if (slice.end) |end| deinitExpr(end, allocator);
                allocator.destroy(slice);
            },
            .TryExpr => |try_e| {
                deinitExpr(try_e.operand, allocator);
                if (try_e.else_branch) |eb| deinitExpr(eb, allocator);
                allocator.destroy(try_e);
            },
            .TypeCastExpr => |cast| {
                deinitExpr(cast.value, allocator);
                allocator.free(cast.target_type);
                allocator.destroy(cast);
            },
            .TernaryExpr => |tern| {
                deinitExpr(tern.condition, allocator);
                deinitExpr(tern.true_val, allocator);
                deinitExpr(tern.false_val, allocator);
                allocator.destroy(tern);
            },
            .NullCoalesceExpr => |nc| {
                deinitExpr(nc.left, allocator);
                deinitExpr(nc.right, allocator);
                allocator.destroy(nc);
            },
            .PipeExpr => |pipe| {
                deinitExpr(pipe.left, allocator);
                deinitExpr(pipe.right, allocator);
                allocator.destroy(pipe);
            },
            .SpreadExpr => |spread| {
                deinitExpr(spread.operand, allocator);
                allocator.destroy(spread);
            },
            .SafeNavExpr => |sn| {
                deinitExpr(sn.object, allocator);
                allocator.destroy(sn);
            },
            .AwaitExpr => |aw| {
                deinitExpr(aw.expression, allocator);
                allocator.destroy(aw);
            },
            .SpawnExpr => |sp| {
                deinitExpr(sp.expression, allocator);
                allocator.destroy(sp);
            },
            .ReturnExpr => |ret| {
                if (ret.value) |v| deinitExpr(v, allocator);
                allocator.destroy(ret);
            },
            .MapLiteral => |map| {
                for (map.entries) |entry| {
                    deinitExpr(entry.key, allocator);
                    deinitExpr(entry.value, allocator);
                }
                allocator.free(map.entries);
                allocator.destroy(map);
            },
            .StaticCallExpr => |sc| {
                for (sc.args) |arg| {
                    deinitExpr(arg, allocator);
                }
                for (sc.named_args) |named_arg| {
                    deinitExpr(named_arg.value, allocator);
                }
                allocator.free(sc.args);
                if (sc.named_args.len > 0) {
                    allocator.free(sc.named_args);
                }
                allocator.destroy(sc);
            },
            .ElvisExpr => |elvis| {
                deinitExpr(elvis.left, allocator);
                deinitExpr(elvis.right, allocator);
                allocator.destroy(elvis);
            },
            .SafeIndexExpr => |si| {
                deinitExpr(si.object, allocator);
                deinitExpr(si.index, allocator);
                allocator.destroy(si);
            },
            .IfExpr => |if_e| {
                deinitExpr(if_e.condition, allocator);
                deinitExpr(if_e.then_branch, allocator);
                deinitExpr(if_e.else_branch, allocator);
                allocator.destroy(if_e);
            },
            .IsExpr => |is_e| {
                deinitExpr(is_e.value, allocator);
                allocator.destroy(is_e);
            },
            .ArrayRepeat => |rep| {
                deinitExpr(rep.value, allocator);
                if (rep.count_expr) |ce| deinitExpr(ce, allocator);
                allocator.destroy(rep);
            },
            .ComptimeExpr => |ct| {
                deinitExpr(ct.expression, allocator);
                allocator.destroy(ct);
            },
            .MatchExpr => |me| {
                deinitExpr(me.value, allocator);
                for (me.arms, 0..) |arm, i| {
                    deinitExpr(arm.pattern, allocator);
                    if (arm.guard) |guard| {
                        var seen = false;
                        for (me.arms[0..i]) |prev| {
                            if (prev.guard == guard) {
                                seen = true;
                                break;
                            }
                        }
                        if (!seen) deinitExpr(guard, allocator);
                    }
                    var seen_body = false;
                    for (me.arms[0..i]) |prev| {
                        if (prev.body == arm.body) {
                            seen_body = true;
                            break;
                        }
                    }
                    if (!seen_body) deinitExpr(arm.body, allocator);
                }
                allocator.free(me.arms);
                allocator.destroy(me);
            },
            .BlockExpr => |be| {
                for (be.statements) |stmt| deinitStmt(stmt, allocator);
                allocator.free(be.statements);
                allocator.destroy(be);
            },
            .ReflectExpr => |re| {
                deinitExpr(re.target, allocator);
                if (re.second_arg) |arg| deinitExpr(arg, allocator);
                if (re.third_arg) |arg| deinitExpr(arg, allocator);
                if (re.target_type) |target_type| allocator.free(target_type);
                allocator.destroy(re);
            },
            .MacroExpr => |macro| {
                for (macro.args) |arg| deinitExpr(arg, allocator);
                allocator.free(macro.args);
                allocator.destroy(macro);
            },
            .InlineAsm => |inline_asm| {
                for (inline_asm.outputs) |output| deinitExpr(output.expr, allocator);
                for (inline_asm.inputs) |input| deinitExpr(input.expr, allocator);
                if (inline_asm.outputs.len > 0) allocator.free(inline_asm.outputs);
                if (inline_asm.inputs.len > 0) allocator.free(inline_asm.inputs);
                if (inline_asm.clobbers.len > 0) allocator.free(inline_asm.clobbers);
                if (inline_asm.instruction_owned) allocator.free(inline_asm.instruction);
            },
            .StructLiteral => |struct_lit| {
                struct_lit.deinit(allocator);
                allocator.destroy(struct_lit);
            },
            .TupleStructLiteral => |tuple_lit| {
                tuple_lit.deinit(allocator);
                allocator.destroy(tuple_lit);
            },
            .AnonymousStruct => |anon| {
                anon.deinit(allocator);
                allocator.destroy(anon);
            },
            .TupleExpr => |tuple| {
                for (tuple.elements) |elem| deinitExpr(elem, allocator);
                allocator.free(tuple.elements);
                allocator.destroy(tuple);
            },
            .ClosureExpr => |closure| {
                closure.deinit(allocator);
                allocator.destroy(closure);
            },
            .InterpolatedString => |interp| {
                if (interp.parts.len > 0) allocator.free(interp.parts);
                if (interp.expressions.len > 0) allocator.free(interp.expressions);
                allocator.destroy(interp);
            },
            .GenericTypeExpr => |gte| {
                if (gte.type_args.len > 0) allocator.free(gte.type_args);
                allocator.destroy(gte);
            },
            .ArrayComprehension => |ac| {
                ac.deinit(allocator);
                allocator.destroy(ac);
            },
            .DictComprehension => |dc| {
                dc.deinit(allocator);
                allocator.destroy(dc);
            },
            .SetComprehension => |sc| {
                sc.deinit(allocator);
                allocator.destroy(sc);
            },
            .NestedComprehension => |nc| {
                nc.deinit(allocator);
                allocator.destroy(nc);
            },
            .GeneratorExpr => |ge| {
                ge.deinit(allocator);
                allocator.destroy(ge);
            },
            .SplatExpr => |se| {
                se.deinit(allocator);
                allocator.destroy(se);
            },
            .ArrayDestructuring => |ad| {
                ad.deinit(allocator);
                allocator.destroy(ad);
            },
            .ObjectDestructuring => |od| {
                od.deinit(allocator);
                allocator.destroy(od);
            },
            .DispatchCall => |dc| {
                dc.deinit(allocator);
                allocator.destroy(dc);
            },
            else => {},
        }
        allocator.destroy(expr);
    }
};

// =============================================================================
// Tests
// =============================================================================

test "ast: IntegerLiteral init" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = IntegerLiteral.init(42, loc);

    try testing.expectEqual(NodeType.IntegerLiteral, lit.node.type);
    try testing.expectEqual(@as(i64, 42), lit.value);
    try testing.expectEqual(@as(usize, 1), lit.node.loc.line);
    try testing.expectEqual(@as(usize, 1), lit.node.loc.column);
    try testing.expect(lit.type_suffix == null);
}

test "ast: IntegerLiteral initWithType" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 5, .column = 10 };
    const lit = IntegerLiteral.initWithType(100, "i32", loc);

    try testing.expectEqual(NodeType.IntegerLiteral, lit.node.type);
    try testing.expectEqual(@as(i64, 100), lit.value);
    try testing.expectEqualStrings("i32", lit.type_suffix.?);
}

test "ast: FloatLiteral init" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = FloatLiteral.init(3.14, loc);

    try testing.expectEqual(NodeType.FloatLiteral, lit.node.type);
    try testing.expectApproxEqAbs(@as(f64, 3.14), lit.value, 0.001);
    try testing.expect(lit.type_suffix == null);
}

test "ast: FloatLiteral initWithType" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = FloatLiteral.initWithType(2.5, "f32", loc);

    try testing.expectEqual(NodeType.FloatLiteral, lit.node.type);
    try testing.expectApproxEqAbs(@as(f64, 2.5), lit.value, 0.001);
    try testing.expectEqualStrings("f32", lit.type_suffix.?);
}

test "ast: StringLiteral init" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = StringLiteral.init("hello", loc);

    try testing.expectEqual(NodeType.StringLiteral, lit.node.type);
    try testing.expectEqualStrings("hello", lit.value);
}

test "ast: BooleanLiteral true" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = BooleanLiteral.init(true, loc);

    try testing.expectEqual(NodeType.BooleanLiteral, lit.node.type);
    try testing.expect(lit.value == true);
}

test "ast: BooleanLiteral false" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = BooleanLiteral.init(false, loc);

    try testing.expectEqual(NodeType.BooleanLiteral, lit.node.type);
    try testing.expect(lit.value == false);
}

test "ast: NullLiteral init" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const lit = NullLiteral.init(loc);
    const undefined_lit = NullLiteral.initUndefined(loc);

    try testing.expectEqual(NodeType.NullLiteral, lit.node.type);
    try testing.expectEqual(NullLiteral.Kind.null_value, lit.kind);
    try testing.expectEqual(NodeType.NullLiteral, undefined_lit.node.type);
    try testing.expectEqual(NullLiteral.Kind.undefined_value, undefined_lit.kind);
}

test "ast: Identifier init" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const ident = Identifier.init("myVariable", loc);

    try testing.expectEqual(NodeType.Identifier, ident.node.type);
    try testing.expectEqualStrings("myVariable", ident.name);
}

test "ast: NodeType enum values" {
    const testing = std.testing;
    // Verify key node types exist
    try testing.expect(@intFromEnum(NodeType.IntegerLiteral) != @intFromEnum(NodeType.FloatLiteral));
    try testing.expect(@intFromEnum(NodeType.BinaryExpr) != @intFromEnum(NodeType.UnaryExpr));
    try testing.expect(@intFromEnum(NodeType.NullLiteral) != @intFromEnum(NodeType.BooleanLiteral));
}

test "ast: ArrayLiteral init" {
    const testing = std.testing;
    const loc = SourceLocation{ .line = 1, .column = 1 };
    const elements = &[_]*Expr{};
    const lit = try ArrayLiteral.init(testing.allocator, elements, loc);
    defer testing.allocator.destroy(lit);

    try testing.expectEqual(NodeType.ArrayLiteral, lit.node.type);
    try testing.expectEqual(@as(usize, 0), lit.elements.len);
}

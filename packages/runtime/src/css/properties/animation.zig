pub const css = @import("../css_parser.zig");

const SmallList = css.SmallList;
const Printer = css.Printer;
const PrintErr = css.PrintErr;

const CustomIdent = css.css_values.ident.CustomIdent;
const CSSString = css.css_values.string.CSSString;
const CSSNumber = css.css_values.number.CSSNumber;
const DashedIdent = css.css_values.ident.DashedIdent;
const Time = css.css_values.time.Time;
const EasingFunction = css.css_values.easing.EasingFunction;

/// A list of animations.
pub const AnimationList = SmallList(Animation, 1);

/// A list of animation names.
pub const AnimationNameList = SmallList(AnimationName, 1);

/// A value for the [animation](https://drafts.csswg.org/css-animations/#animation) shorthand property.
pub const Animation = struct {
    /// The animation name.
    name: AnimationName,
    /// The animation duration.
    duration: Time,
    /// The easing function for the animation.
    timing_function: EasingFunction,
    /// The number of times the animation will run.
    iteration_count: AnimationIterationCount,
    /// The direction of the animation.
    direction: AnimationDirection,
    /// The current play state of the animation.
    play_state: AnimationPlayState,
    /// The animation delay.
    delay: Time,
    /// The animation fill mode.
    fill_mode: AnimationFillMode,
    /// The animation timeline.
    timeline: AnimationTimeline,

    // The animation longhands other than `animation-name` stay unparsed, so there is no shorthand to
    // longhand mapping yet.

    pub fn parse(input: *css.Parser) css.Result(@This()) {
        var name: ?AnimationName = null;
        var duration: ?Time = null;
        var timing_function: ?EasingFunction = null;
        var iteration_count: ?AnimationIterationCount = null;
        var direction: ?AnimationDirection = null;
        var play_state: ?AnimationPlayState = null;
        var delay: ?Time = null;
        var fill_mode: ?AnimationFillMode = null;
        var timeline: ?AnimationTimeline = null;

        while (true) {
            if (duration == null) {
                if (input.tryParse(Time.parse, .{}).asValue()) |value| {
                    duration = value;
                    continue;
                }
            }
            if (timing_function == null) {
                if (input.tryParse(EasingFunction.parse, .{}).asValue()) |value| {
                    timing_function = value;
                    continue;
                }
            }
            if (delay == null) {
                if (input.tryParse(Time.parse, .{}).asValue()) |value| {
                    delay = value;
                    continue;
                }
            }
            if (iteration_count == null) {
                if (input.tryParse(AnimationIterationCount.parse, .{}).asValue()) |value| {
                    iteration_count = value;
                    continue;
                }
            }
            if (direction == null) {
                if (input.tryParse(AnimationDirection.parse, .{}).asValue()) |value| {
                    direction = value;
                    continue;
                }
            }
            if (fill_mode == null) {
                if (input.tryParse(AnimationFillMode.parse, .{}).asValue()) |value| {
                    fill_mode = value;
                    continue;
                }
            }
            if (play_state == null) {
                if (input.tryParse(AnimationPlayState.parse, .{}).asValue()) |value| {
                    play_state = value;
                    continue;
                }
            }
            if (name == null) {
                if (input.tryParse(AnimationName.parse, .{}).asValue()) |value| {
                    name = value;
                    continue;
                }
            }
            if (timeline == null) {
                if (input.tryParse(AnimationTimeline.parse, .{}).asValue()) |value| {
                    timeline = value;
                    continue;
                }
            }
            break;
        }

        return .{
            .result = Animation{
                .name = name orelse .none,
                .duration = duration orelse Time{ .seconds = 0.0 },
                .timing_function = timing_function orelse .ease,
                .iteration_count = iteration_count orelse .default(),
                .direction = direction orelse .default(),
                .play_state = play_state orelse .default(),
                .delay = delay orelse Time{ .seconds = 0.0 },
                .fill_mode = fill_mode orelse .default(),
                .timeline = timeline orelse .default(),
            },
        };
    }

    pub fn toCss(this: *const @This(), dest: *Printer) PrintErr!void {
        const name: ?[]const u8 = switch (this.name) {
            .none => null,
            .ident => |ident| ident.v,
            .string => |string| string,
        };

        // The components are printed even when the name is `none`: `animation: 2s` must keep its
        // duration. A name spelled like a component's keyword forces that component to be shown.
        var wrote_any = false;

        if (!this.duration.isZero() or !this.delay.isZero()) {
            try separate(dest, &wrote_any);
            try this.duration.toCss(dest);
        }

        if (!this.timing_function.isEase() or (name != null and EasingFunction.isIdent(name.?))) {
            try separate(dest, &wrote_any);
            try this.timing_function.toCss(dest);
        }

        if (!this.delay.isZero()) {
            try separate(dest, &wrote_any);
            try this.delay.toCss(dest);
        }

        if (!this.iteration_count.eql(&AnimationIterationCount.default()) or
            (name != null and bun.strings.eqlCaseInsensitiveASCIIICheckLength(name.?, "infinite")))
        {
            try separate(dest, &wrote_any);
            try this.iteration_count.toCss(dest);
        }

        if (this.direction != AnimationDirection.default() or spells(AnimationDirection, dest, name)) {
            try separate(dest, &wrote_any);
            try this.direction.toCss(dest);
        }

        if (this.fill_mode != AnimationFillMode.default() or
            (name != null and !bun.strings.eqlCaseInsensitiveASCIIICheckLength(name.?, "none") and
                spells(AnimationFillMode, dest, name)))
        {
            try separate(dest, &wrote_any);
            try this.fill_mode.toCss(dest);
        }

        if (this.play_state != AnimationPlayState.default() or spells(AnimationPlayState, dest, name)) {
            try separate(dest, &wrote_any);
            try this.play_state.toCss(dest);
        }

        // A `none` name is redundant once another component was written.
        if (this.name != .none or !wrote_any) {
            try separate(dest, &wrote_any);
            try this.name.toCss(dest);
        }

        if (this.name != .none and !this.timeline.eql(&AnimationTimeline.default())) {
            try dest.writeChar(' ');
            try this.timeline.toCss(dest);
        }
    }

    fn separate(dest: *Printer, wrote_any: *bool) PrintErr!void {
        if (wrote_any.*) try dest.writeChar(' ');
        wrote_any.* = true;
    }

    fn spells(comptime T: type, dest: *Printer, name: ?[]const u8) bool {
        return css.parse_utility.parseString(dest.allocator, T, name orelse return false, T.parse).isOk();
    }

    pub fn deepClone(this: *const @This(), allocator: std.mem.Allocator) @This() {
        return css.implementDeepClone(@This(), this, allocator);
    }

    pub fn eql(lhs: *const @This(), rhs: *const @This()) bool {
        return css.implementEql(@This(), lhs, rhs);
    }

    pub fn hash(this: *const @This(), hasher: *std.hash.Wyhash) void {
        return css.implementHash(@This(), this, hasher);
    }
};

/// A value for the [animation-name](https://drafts.csswg.org/css-animations/#animation-name) property.
pub const AnimationName = union(enum) {
    /// The `none` keyword.
    none,
    /// An identifier of a `@keyframes` rule.
    ident: CustomIdent,
    /// A `<string>` name of a `@keyframes` rule.
    string: CSSString,

    const This = @This();

    pub fn parse(input: *css.Parser) css.Result(This) {
        if (input.tryParse(css.Parser.expectIdentMatching, .{"none"}).isOk()) return .{ .result = .none };
        if (input.tryParse(css.Parser.expectString, .{}).asValue()) |string| return .{ .result = .{ .string = string } };
        return switch (CustomIdent.parse(input)) {
            .result => |ident| .{ .result = .{ .ident = ident } },
            .err => |e| .{ .err = e },
        };
    }

    pub fn deepClone(this: *const @This(), allocator: std.mem.Allocator) @This() {
        return css.implementDeepClone(@This(), this, allocator);
    }

    pub fn hash(this: *const @This(), hasher: *std.hash.Wyhash) void {
        return css.implementHash(@This(), this, hasher);
    }

    pub fn eql(lhs: *const @This(), rhs: *const @This()) bool {
        return css.implementEql(@This(), lhs, rhs);
    }

    pub fn toCss(this: *const This, dest: *Printer) PrintErr!void {
        const css_module_animation_enabled = if (dest.css_module) |css_module|
            css_module.config.animation
        else
            false;

        switch (this.*) {
            .none => return dest.writeStr("none"),
            .ident => |s| {
                if (css_module_animation_enabled) {
                    if (dest.css_module) |*css_module| {
                        css_module.getReference(dest.allocator, s.v, dest.loc.source_index);
                    }
                }
                return s.toCssWithOptions(dest, css_module_animation_enabled);
            },
            .string => |s| {
                if (css_module_animation_enabled) {
                    if (dest.css_module) |*css_module| {
                        css_module.getReference(dest.allocator, s, dest.loc.source_index);
                    }
                }

                // CSS-wide keywords and `none` cannot remove quotes
                if (bun.strings.eqlCaseInsensitiveASCIIICheckLength(s, "none") or
                    css.css_values.ident.isReservedCustomIdent(s))
                {
                    css.serializer.serializeString(s, dest) catch return dest.addFmtError();
                    return;
                }

                return dest.writeIdent(s, css_module_animation_enabled);
            },
        }
    }
};

/// A value for the [animation-iteration-count](https://drafts.csswg.org/css-animations/#animation-iteration-count) property.
pub const AnimationIterationCount = union(enum) {
    /// The animation will repeat the specified number of times.
    number: CSSNumber,
    /// The animation will repeat forever.
    infinite,

    pub const parse = css.DeriveParse(@This()).parse;
    pub const toCss = css.DeriveToCss(@This()).toCss;

    pub fn default() AnimationIterationCount {
        return .{ .number = 1.0 };
    }

    pub fn deepClone(this: *const @This(), allocator: std.mem.Allocator) @This() {
        return css.implementDeepClone(@This(), this, allocator);
    }

    pub fn hash(this: *const @This(), hasher: *std.hash.Wyhash) void {
        return css.implementHash(@This(), this, hasher);
    }

    pub fn eql(lhs: *const @This(), rhs: *const @This()) bool {
        return css.implementEql(@This(), lhs, rhs);
    }
};

/// A value for the [animation-direction](https://drafts.csswg.org/css-animations/#animation-direction) property.
pub const AnimationDirection = enum {
    /// The animation is played as specified
    normal,
    /// The animation is played in reverse.
    reverse,
    /// The animation iterations alternate between forward and reverse.
    alternate,
    /// The animation iterations alternate between forward and reverse, with reverse occurring first.
    @"alternate-reverse",

    const css_impl = css.DefineEnumProperty(@This());
    pub const eql = css_impl.eql;
    pub const hash = css_impl.hash;
    pub const parse = css_impl.parse;
    pub const toCss = css_impl.toCss;
    pub const deepClone = css_impl.deepClone;

    pub fn default() AnimationDirection {
        return .normal;
    }
};

/// A value for the [animation-play-state](https://drafts.csswg.org/css-animations/#animation-play-state) property.
pub const AnimationPlayState = enum {
    /// The animation is playing.
    running,
    /// The animation is paused.
    paused,

    const css_impl = css.DefineEnumProperty(@This());
    pub const eql = css_impl.eql;
    pub const hash = css_impl.hash;
    pub const parse = css_impl.parse;
    pub const toCss = css_impl.toCss;
    pub const deepClone = css_impl.deepClone;

    pub fn default() AnimationPlayState {
        return .running;
    }
};

/// A value for the [animation-fill-mode](https://drafts.csswg.org/css-animations/#animation-fill-mode) property.
pub const AnimationFillMode = enum {
    /// The animation has no effect while not playing.
    none,
    /// After the animation, the ending values are applied.
    forwards,
    /// Before the animation, the starting values are applied.
    backwards,
    /// Both forwards and backwards apply.
    both,

    const css_impl = css.DefineEnumProperty(@This());
    pub const eql = css_impl.eql;
    pub const hash = css_impl.hash;
    pub const parse = css_impl.parse;
    pub const toCss = css_impl.toCss;
    pub const deepClone = css_impl.deepClone;

    pub fn default() AnimationFillMode {
        return .none;
    }
};

/// A value for the [animation-timeline](https://drafts.csswg.org/css-animations-2/#animation-timeline) property.
pub const AnimationTimeline = union(enum) {
    /// The animation's timeline is a DocumentTimeline, more specifically the default document timeline.
    auto,
    /// The animation is not associated with a timeline.
    none,
    /// A timeline referenced by name.
    dashed_ident: DashedIdent,

    pub const parse = css.DeriveParse(@This()).parse;
    pub const toCss = css.DeriveToCss(@This()).toCss;

    pub fn deepClone(this: *const @This(), allocator: std.mem.Allocator) @This() {
        return css.implementDeepClone(@This(), this, allocator);
    }

    pub fn hash(this: *const @This(), hasher: *std.hash.Wyhash) void {
        return css.implementHash(@This(), this, hasher);
    }

    pub fn eql(lhs: *const @This(), rhs: *const @This()) bool {
        return css.implementEql(@This(), lhs, rhs);
    }

    pub fn default() AnimationTimeline {
        return .auto;
    }
};

const bun = @import("bun");
const std = @import("std");

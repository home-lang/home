// Home Programming Language - Cocoa/AppKit FFI Bindings
// Provides macOS window management and event handling via Cocoa
//
// This module uses the Objective-C runtime to interface with macOS frameworks

const std = @import("std");
const builtin = @import("builtin");
const ffi = @import("ffi");

// ============================================================================
// Objective-C Runtime Types
// ============================================================================

pub const id = ?*anyopaque;
pub const Class = ?*opaque {};
pub const SEL = ?*opaque {};
pub const IMP = ?*const fn () callconv(.c) void;
pub const Method = ?*opaque {};
pub const Ivar = ?*opaque {};
pub const Protocol = ?*opaque {};

pub const BOOL = u8;
pub const YES: BOOL = 1;
pub const NO: BOOL = 0;

pub const NSInteger = c_long;
pub const NSUInteger = c_ulong;
pub const CGFloat = f64;

// ============================================================================
// CoreGraphics Types
// ============================================================================

pub const CGPoint = extern struct {
    x: CGFloat,
    y: CGFloat,
};

pub const CGSize = extern struct {
    width: CGFloat,
    height: CGFloat,
};

pub const CGRect = extern struct {
    origin: CGPoint,
    size: CGSize,
};

pub fn CGRectMake(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) CGRect {
    return CGRect{
        .origin = CGPoint{ .x = x, .y = y },
        .size = CGSize{ .width = width, .height = height },
    };
}

pub const CGContextRef = ?*opaque {};

// ============================================================================
// NSRange
// ============================================================================

pub const NSRange = extern struct {
    location: NSUInteger,
    length: NSUInteger,
};

pub fn NSMakeRange(location: NSUInteger, length: NSUInteger) NSRange {
    return NSRange{ .location = location, .length = length };
}

// ============================================================================
// Objective-C Runtime Functions
// ============================================================================

pub extern "c" fn objc_getClass(name: [*:0]const u8) Class;
pub extern "c" fn objc_allocateClassPair(superclass: Class, name: [*:0]const u8, extraBytes: usize) Class;
pub extern "c" fn objc_registerClassPair(cls: Class) void;
pub extern "c" fn objc_disposeClassPair(cls: Class) void;

pub extern "c" fn sel_registerName(str: [*:0]const u8) SEL;
pub extern "c" fn sel_getName(sel: SEL) [*:0]const u8;

pub extern "c" fn class_addMethod(cls: Class, name: SEL, imp: IMP, types: [*:0]const u8) BOOL;
pub extern "c" fn class_addIvar(cls: Class, name: [*:0]const u8, size: usize, alignment: u8, types: [*:0]const u8) BOOL;
pub extern "c" fn class_addProtocol(cls: Class, protocol: Protocol) BOOL;

pub extern "c" fn objc_getProtocol(name: [*:0]const u8) Protocol;

pub extern "c" fn object_getIvar(obj: id, ivar: Ivar) id;
pub extern "c" fn object_setIvar(obj: id, ivar: Ivar, value: id) void;
pub extern "c" fn object_getInstanceVariable(obj: id, name: [*:0]const u8, outValue: ?*?*anyopaque) Ivar;

// Message sending (variadic - requires wrapper functions)
pub extern "c" fn objc_msgSend() void;
pub extern "c" fn objc_msgSend_stret() void;
pub extern "c" fn objc_msgSend_fpret() void;

fn objcMsgSendSymbol(comptime ReturnType: type) *const anyopaque {
    // On x86_64 macOS, floating-point returns use objc_msgSend_fpret and
    // large struct returns (> 16 bytes) use objc_msgSend_stret. ARM64 always uses objc_msgSend.
    if (comptime builtin.cpu.arch == .x86_64) {
        if (ReturnType == f32 or ReturnType == f64 or ReturnType == f80) {
            return @ptrCast(&objc_msgSend_fpret);
        }
        if (@typeInfo(ReturnType) == .@"struct" and @sizeOf(ReturnType) > 16) {
            return @ptrCast(&objc_msgSend_stret);
        }
    }
    return @ptrCast(&objc_msgSend);
}

// Type-safe message send wrappers (ABI-aware for ARM64 & x86_64)
pub fn msgSend(obj: id, selector: SEL, comptime ReturnType: type) ReturnType {
    const func = @as(*const fn (id, SEL) callconv(.c) ReturnType, @ptrCast(@alignCast(objcMsgSendSymbol(ReturnType))));
    return func(obj, selector);
}

pub fn msgSend1(obj: id, selector: SEL, comptime ReturnType: type, arg1: anytype) ReturnType {
    const func = @as(*const fn (id, SEL, @TypeOf(arg1)) callconv(.c) ReturnType, @ptrCast(@alignCast(objcMsgSendSymbol(ReturnType))));
    return func(obj, selector, arg1);
}

pub fn msgSend2(obj: id, selector: SEL, comptime ReturnType: type, arg1: anytype, arg2: anytype) ReturnType {
    const func = @as(*const fn (id, SEL, @TypeOf(arg1), @TypeOf(arg2)) callconv(.c) ReturnType, @ptrCast(@alignCast(objcMsgSendSymbol(ReturnType))));
    return func(obj, selector, arg1, arg2);
}

pub fn msgSend3(obj: id, selector: SEL, comptime ReturnType: type, arg1: anytype, arg2: anytype, arg3: anytype) ReturnType {
    const func = @as(*const fn (id, SEL, @TypeOf(arg1), @TypeOf(arg2), @TypeOf(arg3)) callconv(.c) ReturnType, @ptrCast(@alignCast(objcMsgSendSymbol(ReturnType))));
    return func(obj, selector, arg1, arg2, arg3);
}

pub fn msgSend4(obj: id, selector: SEL, comptime ReturnType: type, arg1: anytype, arg2: anytype, arg3: anytype, arg4: anytype) ReturnType {
    const func = @as(*const fn (id, SEL, @TypeOf(arg1), @TypeOf(arg2), @TypeOf(arg3), @TypeOf(arg4)) callconv(.c) ReturnType, @ptrCast(@alignCast(objcMsgSendSymbol(ReturnType))));
    return func(obj, selector, arg1, arg2, arg3, arg4);
}

// ============================================================================
// Autorelease Pool (real Objective-C runtime symbols)
// ============================================================================

pub extern "c" fn objc_autoreleasePoolPush() id;
pub extern "c" fn objc_autoreleasePoolPop(pool: id) void;

pub fn NSAutoreleasePoolPush() id {
    return objc_autoreleasePoolPush();
}

pub fn NSAutoreleasePoolPop(pool: id) void {
    objc_autoreleasePoolPop(pool);
}

// ============================================================================
// NSApplication Constants
// ============================================================================

pub const NSApplicationActivationPolicy = enum(NSInteger) {
    Regular = 0,
    Accessory = 1,
    Prohibited = 2,
};

/// AppKit NSWindowStyleMask (matches NSWindow.h bit positions exactly).
/// Borderless is all bits zero (`NSWindowStyleMask.Borderless`).
pub const NSWindowStyleMask = packed struct(NSUInteger) {
    titled: bool = false, // 1 << 0
    closable: bool = false, // 1 << 1
    miniaturizable: bool = false, // 1 << 2
    resizable: bool = false, // 1 << 3
    utility_window: bool = false, // 1 << 4 (NSPanel)
    _padding1: u1 = 0, // bit 5
    doc_modal_window: bool = false, // 1 << 6 (NSPanel)
    nonactivating_panel: bool = false, // 1 << 7 (NSPanel)
    textured_background: bool = false, // 1 << 8
    _padding2: u3 = 0, // bits 9..11
    unified_title_and_toolbar: bool = false, // 1 << 12
    hud_window: bool = false, // 1 << 13 (NSPanel)
    fullscreen: bool = false, // 1 << 14
    fullsize_content_view: bool = false, // 1 << 15
    _padding3: std.meta.Int(.unsigned, @bitSizeOf(NSUInteger) - 16) = 0,

    pub const Borderless = NSWindowStyleMask{};

    pub const Default = NSWindowStyleMask{
        .titled = true,
        .closable = true,
        .miniaturizable = true,
        .resizable = true,
    };
};

comptime {
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask.Borderless)) == 0);
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .titled = true })) == (1 << 0));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .closable = true })) == (1 << 1));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .miniaturizable = true })) == (1 << 2));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .resizable = true })) == (1 << 3));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .textured_background = true })) == (1 << 8));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .unified_title_and_toolbar = true })) == (1 << 12));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .fullscreen = true })) == (1 << 14));
    std.debug.assert(@as(NSUInteger, @bitCast(NSWindowStyleMask{ .fullsize_content_view = true })) == (1 << 15));
}

pub const NSBackingStoreType = enum(NSUInteger) {
    Retained = 0,
    Nonretained = 1,
    Buffered = 2,
};

pub const NSEventType = enum(NSUInteger) {
    LeftMouseDown = 1,
    LeftMouseUp = 2,
    RightMouseDown = 3,
    RightMouseUp = 4,
    MouseMoved = 5,
    LeftMouseDragged = 6,
    RightMouseDragged = 7,
    MouseEntered = 8,
    MouseExited = 9,
    KeyDown = 10,
    KeyUp = 11,
    FlagsChanged = 12,
    AppKitDefined = 13,
    SystemDefined = 14,
    ApplicationDefined = 15,
    Periodic = 16,
    CursorUpdate = 17,
    ScrollWheel = 22,
    TabletPoint = 23,
    TabletProximity = 24,
    OtherMouseDown = 25,
    OtherMouseUp = 26,
    OtherMouseDragged = 27,
    _,
};

pub const NSEventModifierFlags = packed struct(NSUInteger) {
    _padding1: u16 = 0,
    caps_lock: bool = false,
    shift: bool = false,
    control: bool = false,
    option: bool = false,
    command: bool = false,
    numeric_pad: bool = false,
    help: bool = false,
    function_: bool = false,
    _padding2: u40 = 0,
};

// ============================================================================
// OpenGL Context Constants
// ============================================================================

pub const NSOpenGLPixelFormatAttribute = enum(u32) {
    AllRenderers = 1,
    DoubleBuffer = 5,
    Stereo = 6,
    AuxBuffers = 7,
    ColorSize = 8,
    AlphaSize = 11,
    DepthSize = 12,
    StencilSize = 13,
    AccumSize = 14,
    MinimumPolicy = 51,
    MaximumPolicy = 52,
    OffScreen = 53,
    FullScreen = 54,
    SampleBuffers = 55,
    Samples = 56,
    AuxDepthStencil = 57,
    ColorFloat = 58,
    Multisample = 59,
    Supersample = 60,
    SampleAlpha = 61,
    RendererID = 70,
    SingleRenderer = 71,
    NoRecovery = 72,
    Accelerated = 73,
    ClosestPolicy = 74,
    Robust = 75,
    BackingStore = 76,
    MPSafe = 78,
    Window = 80,
    MultiScreen = 81,
    Compliant = 83,
    ScreenMask = 84,
    PixelBuffer = 90,
    RemotePixelBuffer = 91,
    AllowOfflineRenderers = 96,
    AcceleratedCompute = 97,
    OpenGLProfile = 99,
    VirtualScreenCount = 128,

    // Terminate attribute list
    Zero = 0,
};

pub const NSOpenGLProfileVersion = enum(u32) {
    Legacy = 0x1000,
    Core3_2 = 0x3200,
    Core4_1 = 0x4100,
};

// ============================================================================
// Helper Functions
// ============================================================================

/// Get a selector by name
pub fn sel(name: [*:0]const u8) SEL {
    return sel_registerName(name);
}

/// Get a class by name
pub fn getClass(name: [*:0]const u8) Class {
    return objc_getClass(name);
}

/// Allocate an instance of a class
pub fn alloc(class: Class) id {
    return msgSend(class, sel("alloc"), id);
}

/// Initialize an instance
pub fn init(object: id) id {
    return msgSend(object, sel("init"), id);
}

/// Release an object
pub fn release(object: id) void {
    _ = msgSend(object, sel("release"), void);
}

/// Retain an object
pub fn retain(object: id) id {
    return msgSend(object, sel("retain"), id);
}

/// Autorelease an object
pub fn autorelease(object: id) id {
    return msgSend(object, sel("autorelease"), id);
}

/// Create NSString from C string
pub fn createNSString(str: [*:0]const u8) id {
    const NSString = getClass("NSString");
    const alloc_obj = alloc(NSString);
    return msgSend1(alloc_obj, sel("initWithUTF8String:"), id, str);
}

/// Create NSNumber from integer
pub fn createNSNumber(value: i64) id {
    const NSNumber = getClass("NSNumber");
    return msgSend1(NSNumber, sel("numberWithLongLong:"), id, value);
}

/// Create NSNumber from float
pub fn createNSNumberFloat(value: f64) id {
    const NSNumber = getClass("NSNumber");
    return msgSend1(NSNumber, sel("numberWithDouble:"), id, value);
}

// ============================================================================
// NSApplication Helpers
// ============================================================================

pub fn NSApp() id {
    const NSApplication = getClass("NSApplication");
    return msgSend(NSApplication, sel("sharedApplication"), id);
}

pub fn setActivationPolicy(policy: NSApplicationActivationPolicy) void {
    const app = NSApp();
    _ = msgSend1(app, sel("setActivationPolicy:"), BOOL, @intFromEnum(policy));
}

pub fn activateIgnoringOtherApps(app: id, flag: bool) void {
    _ = msgSend1(app, sel("activateIgnoringOtherApps:"), void, if (flag) YES else NO);
}

pub fn finishLaunching(app: id) void {
    _ = msgSend(app, sel("finishLaunching"), void);
}

pub fn run(app: id) void {
    _ = msgSend(app, sel("run"), void);
}

pub fn terminate(app: id) void {
    _ = msgSend1(app, sel("terminate:"), void, @as(id, null));
}

// ============================================================================
// NSWindow Helpers
// ============================================================================

pub fn createWindow(rect: CGRect, style: NSWindowStyleMask, backing: NSBackingStoreType, defer_display: bool) id {
    const NSWindow = getClass("NSWindow");
    const window = alloc(NSWindow);
    return msgSend4(
        window,
        sel("initWithContentRect:styleMask:backing:defer:"),
        id,
        rect,
        @as(NSUInteger, @bitCast(style)),
        @intFromEnum(backing),
        if (defer_display) YES else NO,
    );
}

pub fn setWindowTitle(window: id, title: [*:0]const u8) void {
    const title_str = createNSString(title);
    _ = msgSend1(window, sel("setTitle:"), void, title_str);
    release(title_str);
}

pub fn makeKeyAndOrderFront(window: id) void {
    _ = msgSend1(window, sel("makeKeyAndOrderFront:"), void, @as(id, null));
}

pub fn center(window: id) void {
    _ = msgSend(window, sel("center"), void);
}

pub fn setDelegate(window: id, delegate: id) void {
    _ = msgSend1(window, sel("setDelegate:"), void, delegate);
}

pub fn contentView(window: id) id {
    return msgSend(window, sel("contentView"), id);
}

// ============================================================================
// NSEvent Helpers
// ============================================================================

pub fn nextEventMatchingMask(app: id, mask: NSUInteger, untilDate: id, inMode: id, dequeue: bool) id {
    return msgSend4(
        app,
        sel("nextEventMatchingMask:untilDate:inMode:dequeue:"),
        id,
        mask,
        untilDate,
        inMode,
        if (dequeue) YES else NO,
    );
}

pub fn sendEvent(app: id, event: id) void {
    _ = msgSend1(app, sel("sendEvent:"), void, event);
}

pub fn eventType(event: id) NSEventType {
    const type_val = msgSend(event, sel("type"), NSUInteger);
    return @enumFromInt(type_val);
}

pub fn keyCode(event: id) u16 {
    return @intCast(msgSend(event, sel("keyCode"), c_ushort));
}

pub fn modifierFlags(event: id) NSEventModifierFlags {
    const flags = msgSend(event, sel("modifierFlags"), NSUInteger);
    return @bitCast(flags);
}

pub fn characters(event: id) id {
    return msgSend(event, sel("characters"), id);
}

pub fn mouseLocation(event: id) CGPoint {
    return msgSend(event, sel("locationInWindow"), CGPoint);
}

// ============================================================================
// NSOpenGLView Helpers
// ============================================================================

/// Create OpenGL pixel format from raw u32 attribute array.
/// Guarantees a trailing 0 terminator even if the caller omits it.
pub fn createOpenGLPixelFormat(attributes: []const u32) id {
    const NSOpenGLPixelFormat = getClass("NSOpenGLPixelFormat");
    if (NSOpenGLPixelFormat == null) return null;

    if (attributes.len > 0 and attributes[attributes.len - 1] == 0) {
        const pixel_format = alloc(NSOpenGLPixelFormat);
        return msgSend1(pixel_format, sel("initWithAttributes:"), id, attributes.ptr);
    }

    var stack_buf: [64]u32 = undefined;
    if (attributes.len < stack_buf.len) {
        @memcpy(stack_buf[0..attributes.len], attributes);
        stack_buf[attributes.len] = 0;
        const pixel_format = alloc(NSOpenGLPixelFormat);
        return msgSend1(pixel_format, sel("initWithAttributes:"), id, &stack_buf);
    }

    const heap_buf = std.heap.page_allocator.alloc(u32, attributes.len + 1) catch return null;
    defer std.heap.page_allocator.free(heap_buf);
    @memcpy(heap_buf[0..attributes.len], attributes);
    heap_buf[attributes.len] = 0;

    const pixel_format = alloc(NSOpenGLPixelFormat);
    return msgSend1(pixel_format, sel("initWithAttributes:"), id, heap_buf.ptr);
}

/// Create OpenGL pixel format from enum attributes
pub fn createOpenGLPixelFormatEnum(attributes: []const NSOpenGLPixelFormatAttribute) id {
    const NSOpenGLPixelFormat = getClass("NSOpenGLPixelFormat");
    if (NSOpenGLPixelFormat == null) return null;

    var attrs: std.ArrayList(u32) = .empty;
    defer attrs.deinit(std.heap.page_allocator);

    attrs.ensureTotalCapacity(std.heap.page_allocator, attributes.len + 1) catch return null;
    for (attributes) |attr| {
        attrs.appendAssumeCapacity(@intFromEnum(attr));
    }
    attrs.appendAssumeCapacity(0); // Null-terminate

    const pixel_format = alloc(NSOpenGLPixelFormat);
    return msgSend1(pixel_format, sel("initWithAttributes:"), id, attrs.items.ptr);
}

pub fn createOpenGLContext(pixel_format: id, share_context: ?id) id {
    const NSOpenGLContext = getClass("NSOpenGLContext");
    const context = alloc(NSOpenGLContext);
    return msgSend2(context, sel("initWithFormat:shareContext:"), id, pixel_format, share_context orelse @as(id, null));
}

pub fn makeCurrentContext(context: id) void {
    _ = msgSend(context, sel("makeCurrentContext"), void);
}

pub fn flushBuffer(context: id) void {
    _ = msgSend(context, sel("flushBuffer"), void);
}

pub fn setView(context: id, view: id) void {
    _ = msgSend1(context, sel("setView:"), void, view);
}

/// Disable Retina scaling for OpenGL view - makes OpenGL use 1:1 pixel mapping
/// This is important for games that want to control their own resolution
pub fn setWantsBestResolutionOpenGLSurface(view: id, wants: bool) void {
    _ = msgSend1(view, sel("setWantsBestResolutionOpenGLSurface:"), void, if (wants) YES else NO);
}

/// Get the backing scale factor for a window (1.0 for non-Retina, 2.0 for Retina)
pub fn backingScaleFactor(window: id) CGFloat {
    return msgSend(window, sel("backingScaleFactor"), CGFloat);
}

// ============================================================================
// Utility Functions
// ============================================================================

/// Get NSString as C string
pub fn getNSStringCString(ns_string: id, buffer: []u8) bool {
    const result = msgSend3(
        ns_string,
        sel("getCString:maxLength:encoding:"),
        BOOL,
        buffer.ptr,
        buffer.len,
        @as(NSUInteger, 4), // NSUTF8StringEncoding
    );
    return result == YES;
}

/// Create date for distant past (useful for non-blocking event polling)
pub fn distantPast() id {
    const NSDate = getClass("NSDate");
    return msgSend(NSDate, sel("distantPast"), id);
}

/// Create date for distant future
pub fn distantFuture() id {
    const NSDate = getClass("NSDate");
    return msgSend(NSDate, sel("distantFuture"), id);
}

/// Get default run loop mode
pub fn defaultRunLoopMode() id {
    const NSRunLoopCommonModes_ptr = @extern(*id, .{ .name = "NSDefaultRunLoopMode" });
    return NSRunLoopCommonModes_ptr.*;
}

// ============================================================================
// Virtual Key Codes (macOS)
// ============================================================================

pub const kVK_ANSI_A: u16 = 0x00;
pub const kVK_ANSI_S: u16 = 0x01;
pub const kVK_ANSI_D: u16 = 0x02;
pub const kVK_ANSI_F: u16 = 0x03;
pub const kVK_ANSI_H: u16 = 0x04;
pub const kVK_ANSI_G: u16 = 0x05;
pub const kVK_ANSI_Z: u16 = 0x06;
pub const kVK_ANSI_X: u16 = 0x07;
pub const kVK_ANSI_C: u16 = 0x08;
pub const kVK_ANSI_V: u16 = 0x09;
pub const kVK_ANSI_B: u16 = 0x0B;
pub const kVK_ANSI_Q: u16 = 0x0C;
pub const kVK_ANSI_W: u16 = 0x0D;
pub const kVK_ANSI_E: u16 = 0x0E;
pub const kVK_ANSI_R: u16 = 0x0F;
pub const kVK_ANSI_Y: u16 = 0x10;
pub const kVK_ANSI_T: u16 = 0x11;
pub const kVK_ANSI_1: u16 = 0x12;
pub const kVK_ANSI_2: u16 = 0x13;
pub const kVK_ANSI_3: u16 = 0x14;
pub const kVK_ANSI_4: u16 = 0x15;
pub const kVK_ANSI_6: u16 = 0x16;
pub const kVK_ANSI_5: u16 = 0x17;
pub const kVK_ANSI_Equal: u16 = 0x18;
pub const kVK_ANSI_9: u16 = 0x19;
pub const kVK_ANSI_7: u16 = 0x1A;
pub const kVK_ANSI_Minus: u16 = 0x1B;
pub const kVK_ANSI_8: u16 = 0x1C;
pub const kVK_ANSI_0: u16 = 0x1D;
pub const kVK_Return: u16 = 0x24;
pub const kVK_Tab: u16 = 0x30;
pub const kVK_Space: u16 = 0x31;
pub const kVK_Delete: u16 = 0x33;
pub const kVK_Escape: u16 = 0x35;
pub const kVK_LeftArrow: u16 = 0x7B;
pub const kVK_RightArrow: u16 = 0x7C;
pub const kVK_DownArrow: u16 = 0x7D;
pub const kVK_UpArrow: u16 = 0x7E;

// ============================================================================
// Audio - NSSound
// ============================================================================

/// Load and play an audio file using NSSound
pub fn playSound(path: [*:0]const u8) id {
    const NSSound = objc_getClass("NSSound");
    if (NSSound == null) return null;

    const NSString = objc_getClass("NSString");
    if (NSString == null) return null;

    // Create NSString from path
    const stringWithUTF8String = sel_registerName("stringWithUTF8String:");
    const pathString = msgSendCStr(NSString, stringWithUTF8String, path);
    if (pathString == null) return null;

    // Create NSSound with file path
    const alloc_sel = sel_registerName("alloc");
    const sound = msgSend(NSSound, alloc_sel, id);
    if (sound == null) return null;

    const initWithContentsOfFile = sel_registerName("initWithContentsOfFile:byReference:");
    const initialized = msgSendIdBool(sound, initWithContentsOfFile, pathString, YES);
    if (initialized == null) return null;

    // Play the sound
    const play_sel = sel_registerName("play");
    _ = msgSend(initialized, play_sel, BOOL);

    return initialized;
}

/// Stop a playing sound
pub fn stopSound(sound: id) void {
    if (sound == null) return;
    const stop_sel = sel_registerName("stop");
    _ = msgSend(sound, stop_sel, BOOL);
}

/// Set sound to loop
pub fn setSoundLoops(sound: id, loops: bool) void {
    if (sound == null) return;
    const setLoops = sel_registerName("setLoops:");
    _ = msgSendBool(sound, setLoops, if (loops) YES else NO);
}

/// Check if sound is playing
pub fn isSoundPlaying(sound: id) bool {
    if (sound == null) return false;
    const isPlaying = sel_registerName("isPlaying");
    return msgSend(sound, isPlaying, BOOL) != 0;
}

/// Release a sound object
pub fn releaseSound(sound: id) void {
    if (sound == null) return;
    const release_sel = sel_registerName("release");
    _ = msgSend(sound, release_sel, void);
}

// Helper for msgSend with id argument and BOOL
fn msgSendIdBool(obj: id, selector: SEL, arg1: id, arg2: BOOL) id {
    const func = @as(*const fn (id, SEL, id, BOOL) callconv(.c) id, @ptrCast(&objc_msgSend));
    return func(obj, selector, arg1, arg2);
}

// Helper for msgSend with BOOL argument
fn msgSendBool(obj: id, selector: SEL, arg: BOOL) void {
    const func = @as(*const fn (id, SEL, BOOL) callconv(.c) void, @ptrCast(&objc_msgSend));
    return func(obj, selector, arg);
}

// Helper for msgSend with id argument (Class methods)
fn msgSendId1(obj: id, selector: SEL, arg: id) id {
    const func = @as(*const fn (id, SEL, id) callconv(.c) id, @ptrCast(&objc_msgSend));
    return func(obj, selector, arg);
}

// Helper for msgSend with C string argument (for stringWithUTF8String:)
fn msgSendCStr(obj: id, selector: SEL, arg: [*:0]const u8) id {
    const func = @as(*const fn (id, SEL, [*:0]const u8) callconv(.c) id, @ptrCast(&objc_msgSend));
    return func(obj, selector, arg);
}

// ============================================================================
// Tests
// ============================================================================

test "Cocoa types" {
    const testing = std.testing;

    // Verify sizes
    try testing.expectEqual(@as(usize, 16), @sizeOf(CGPoint));
    try testing.expectEqual(@as(usize, 16), @sizeOf(CGSize));
    try testing.expectEqual(@as(usize, 32), @sizeOf(CGRect));
}

test "CGRect creation" {
    const testing = std.testing;

    const rect = CGRectMake(0, 0, 800, 600);
    try testing.expectEqual(@as(CGFloat, 0), rect.origin.x);
    try testing.expectEqual(@as(CGFloat, 0), rect.origin.y);
    try testing.expectEqual(@as(CGFloat, 800), rect.size.width);
    try testing.expectEqual(@as(CGFloat, 600), rect.size.height);
}

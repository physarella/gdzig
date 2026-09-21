/// Registers a method on a class.
///
/// Example:
/// ```
/// godot.registerMethod(MyClass, .decl(.myMethod));
/// ```
pub fn registerMethod(comptime Class: type, comptime config: MethodConfig(Class)) void {
    var class_name: StringName = gdzig.extension.className(Class);
    var method_name: StringName = .fromComptimeLatin1(config.name);

    classdb.registerMethod(Class, void, &class_name, .{
        .name = &method_name,
        .flags = config.flags,
        .return_value_info = config.return_value_info,
        .return_value_metadata = config.return_value_metadata,
        .argument_info = config.argument_info,
        .argument_metadata = config.argument_metadata,
        .default_arguments = config.default_arguments,
    }, .{
        .call = config.call,
        .ptr_call = config.ptr_call,
    });
}

pub fn MethodConfig(comptime Class: type) type {
    return struct {
        name: [:0]const u8,
        return_type: type = void,
        flags: MethodFlags = .{},
        return_value_info: ?*classdb.PropertyInfo = null,
        return_value_metadata: classdb.MethodArgumentMetadata = .none,
        argument_info: []const classdb.PropertyInfo = &.{},
        argument_metadata: []const classdb.MethodArgumentMetadata = &.{},
        default_arguments: []const *const Variant = &.{},
        call: ?classdb.Call(Class, void) = null,
        ptr_call: ?classdb.PtrCall(Class, void) = null,

        const Self = @This();

        /// Creates a MethodConfig from a method name and decl name.
        /// The name is what Godot sees (snake_case), decl_name is the Zig decl.
        pub fn fromName(comptime name: [:0]const u8, comptime decl_name: [:0]const u8, comptime options: Registry.Method(Class).CreateOptions) Self {
            const MethodType = @TypeOf(@field(Class, decl_name));
            const Args = @typeInfo(MethodType).@"fn".param_types;
            const ReturnType = @typeInfo(MethodType).@"fn".return_type orelse void;
            const receiver_kind: ReceiverKind = .fromParams(Class, Args);
            const arg_offset: usize = if (receiver_kind == .instance) 1 else 0;
            const arg_count = Args.len - arg_offset;
            var flags = options.flags;
            flags.method_flag_static = receiver_kind == .none;

            const return_value: classdb.PropertyInfo = .forType(ReturnType);

            const arg_infos: [arg_count]classdb.PropertyInfo = comptime blk: {
                var infos: [arg_count]classdb.PropertyInfo = undefined;
                for (0..arg_count) |i| {
                    const ArgType = Args[i + arg_offset].?;
                    infos[i] = .forType(ArgType);
                }
                break :blk infos;
            };

            // Godot declares defaults for the trailing parameters.
            const defaults = options.default_arguments;
            const first_default = arg_count - defaults.len;

            const arg_metas: [arg_count]classdb.MethodArgumentMetadata = comptime blk: {
                var metas: [arg_count]classdb.MethodArgumentMetadata = undefined;
                for (0..arg_count) |i| {
                    metas[i] = .none;
                }
                break :blk metas;
            };

            const Callbacks = struct {
                const method = @field(Class, decl_name);

                // Arguments are borrowed and a returned value is handed over, on
                // both paths. On this one that means releasing what `as` copied
                // out of the Variants, and the result once `Variant.init` has
                // copied it; ptrcall borrows and moves by bit-copy instead.
                fn call(instance: ?*Class, args: []const *const Variant) gdzig.CallError!Variant {
                    if (args.len > arg_count) return error.TooManyArguments;
                    if (args.len < first_default) return error.TooFewArguments;

                    var call_args: std.meta.ArgsTuple(MethodType) = undefined;
                    if (receiver_kind == .instance) call_args[0] = instance orelse return error.InstanceIsNull;

                    var converted: usize = 0;
                    defer inline for (arg_offset..Args.len) |i| {
                        if (i - arg_offset < converted) release(Args[i].?, &call_args[i]);
                    };

                    inline for (arg_offset..Args.len) |i| {
                        const ArgType = Args[i].?;
                        const src: *const Variant = if (i - arg_offset < args.len)
                            args[i - arg_offset]
                        else if (comptime i - arg_offset >= first_default)
                            defaults[i - arg_offset - first_default]
                        else
                            unreachable; // count checked above
                        call_args[i] = if (ArgType == Variant)
                            src.clone()
                        else
                            src.as(ArgType) orelse return error.InvalidArgument;
                        converted += 1;
                    }

                    if (ReturnType == void) {
                        @call(.auto, method, call_args);
                        return Variant.nil;
                    } else if (ReturnType == Variant) {
                        // Pass through: `Variant.init(Variant, ...)` would ask Godot
                        // for a NIL conversion constructor, which is null.
                        return @call(.auto, method, call_args);
                    } else {
                        var result = @call(.auto, method, call_args);
                        defer release(ReturnType, &result);
                        return Variant.init(ReturnType, result);
                    }
                }

                fn ptrCall(instance: ?*Class, args: ?[*]const *const anyopaque, ret: ?*anyopaque) void {
                    var call_args: std.meta.ArgsTuple(MethodType) = undefined;
                    if (receiver_kind == .instance) call_args[0] = instance.?;
                    inline for (arg_offset..Args.len) |i| {
                        const ArgType = Args[i].?;
                        call_args[i] = ptrToArg(ArgType, args.?[i - arg_offset]);
                    }
                    if (ReturnType == void) {
                        @call(.auto, method, call_args);
                    } else {
                        var result = @call(.auto, method, call_args);
                        if (ret) |r| {
                            writePtrReturn(ReturnType, r, result);
                        } else {
                            release(ReturnType, &result);
                        }
                    }
                }
            };

            return .{
                .name = name,
                .return_type = ReturnType,
                .flags = flags,
                .return_value_info = if (ReturnType != void) @constCast(&return_value) else null,
                .argument_info = @constCast(&arg_infos),
                .argument_metadata = @constCast(&arg_metas),
                .default_arguments = options.default_arguments,
                .call = Callbacks.call,
                .ptr_call = Callbacks.ptrCall,
            };
        }

        /// Creates a getter method for a class field.
        /// name: the method name Godot sees (e.g., "get_health")
        /// field_name: the Zig field name (e.g., "health")
        pub fn getter(comptime name: [:0]const u8, comptime field_name: [:0]const u8) Self {
            const FieldType = @FieldType(Class, field_name);

            const return_value: classdb.PropertyInfo = .forType(FieldType);

            // The field stays the instance's, so what goes out is a copy.
            const Callbacks = struct {
                fn call(instance: ?*Class, _: []const *const Variant) gdzig.CallError!Variant {
                    const receiver = instance orelse return error.InstanceIsNull;
                    if (FieldType == Variant) return @field(receiver, field_name).clone();
                    return .init(FieldType, @field(receiver, field_name));
                }

                fn ptrCall(instance: ?*Class, _: ?[*]const *const anyopaque, ret: ?*anyopaque) void {
                    const receiver = instance.?;
                    if (ret) |r| {
                        writePtrReturn(FieldType, r, duplicate(FieldType, @field(receiver, field_name)));
                    }
                }
            };

            return .{
                .name = name,
                .return_type = FieldType,
                .return_value_info = @constCast(&return_value),
                .call = Callbacks.call,
                .ptr_call = Callbacks.ptrCall,
            };
        }

        /// Creates a setter method for a class field.
        /// name: the method name Godot sees (e.g., "set_health")
        /// field_name: the Zig field name (e.g., "health")
        ///
        /// The field's old value is released, so it must always hold an
        /// initialized one.
        pub fn setter(comptime name: [:0]const u8, comptime field_name: [:0]const u8) Self {
            const FieldType = @FieldType(Class, field_name);

            const arg_info: [1]classdb.PropertyInfo = .{.forType(FieldType)};
            const arg_meta: [1]classdb.MethodArgumentMetadata = .{.none};

            const Callbacks = struct {
                fn call(instance: ?*Class, args: []const *const Variant) gdzig.CallError!Variant {
                    const receiver = instance orelse return error.InstanceIsNull;
                    if (args.len < 1) return error.TooFewArguments;
                    const value = if (FieldType == Variant)
                        args[0].clone()
                    else
                        args[0].as(FieldType) orelse return error.InvalidArgument;
                    release(FieldType, &@field(receiver, field_name));
                    @field(receiver, field_name) = value;
                    return Variant.nil;
                }

                // The argument is borrowed; storing it without a copy freed it twice.
                fn ptrCall(instance: ?*Class, args: ?[*]const *const anyopaque, _: ?*anyopaque) void {
                    const receiver = instance.?;
                    release(FieldType, &@field(receiver, field_name));
                    @field(receiver, field_name) = duplicate(FieldType, ptrToArg(FieldType, args.?[0]));
                }
            };

            return .{
                .name = name,
                .argument_info = @constCast(&arg_info),
                .argument_metadata = @constCast(&arg_meta),
                .call = Callbacks.call,
                .ptr_call = Callbacks.ptrCall,
            };
        }
    };
}

/// Whether a method declaration's first parameter carries the receiver.
const ReceiverKind = enum {
    /// Parameter 0 is `*Class` or `*const Class`.
    instance,
    /// No receiver. Dispatched with a null instance.
    none,

    fn fromParams(comptime Class: type, comptime params: []const ?type) ReceiverKind {
        return if (params.len > 0 and (params[0] == *Class or params[0] == *const Class))
            .instance
        else
            .none;
    }
};

/// Decode one extension-method ptrcall argument. RefCounted values travel
/// through Godot's Ref ABI, including extension classes and nullable Refs;
/// their slot is not the raw object pointer represented by the Zig type.
fn ptrToArg(comptime ArgType: type, p_arg: *const anyopaque) ArgType {
    if (comptime class.isRefCountedPtr(ArgType)) {
        const Ptr = class.ClassPtrOf(ArgType);
        const object = gdzig.raw.refGetObject(@ptrCast(p_arg)) orelse {
            if (comptime class.isNullableClassPtr(ArgType)) return null;
            @panic("non-null RefCounted ptrcall argument contained a null Ref");
        };

        const value: Ptr = if (comptime class.isOpaqueClassPtr(Ptr))
            @ptrCast(@alignCast(object))
        else blk: {
            const Class = std.meta.Child(Ptr);
            const Base = class.BaseOf(Class);
            const base: *Base = @ptrCast(@alignCast(object));
            break :blk base.asInstance(Class) orelse @panic("Ref ptrcall argument has the wrong extension class");
        };
        return @as(ArgType, value);
    }

    if (comptime class.isOpaqueClassPtr(ArgType)) {
        return @ptrCast(@constCast(p_arg));
    }
    return ptrcall.readArg(ArgType, p_arg);
}

/// Encode one extension-method ptrcall return. Godot supplies storage for a
/// Ref wrapper when the declared type is RefCounted, so populate that wrapper
/// instead of writing the Zig object pointer directly into it.
fn writePtrReturn(comptime ReturnType: type, p_ret: *anyopaque, value: ReturnType) void {
    if (comptime class.isRefCountedPtr(ReturnType)) {
        const object: ?*gdzig.class.Object = if (comptime class.isNullableClassPtr(ReturnType))
            if (value) |object_value| .upcast(object_value) else null
        else
            .upcast(value);
        gdzig.raw.refSetObject(@ptrCast(p_ret), if (object) |obj| @ptrCast(obj) else null);
        return;
    }
    ptrcall.writeReturn(ReturnType, p_ret, value);
}

/// Whether a `T` value owns engine memory: Variant, and the builtins with a
/// destructor (String, Array, Dictionary, the packed arrays, ...). Each of
/// those also has `copy`. Class pointers are borrowed and never owned.
fn isOwned(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "deinit");
}

fn release(comptime T: type, value: *T) void {
    if (comptime isOwned(T)) value.deinit();
}

fn duplicate(comptime T: type, value: T) T {
    if (comptime T == Variant) return value.clone();
    return if (comptime isOwned(T)) T.copy(value) else value;
}

const std = @import("std");
const DeclEnum = std.meta.DeclEnum;

const casez = @import("casez");

const common = @import("common");
const godot_case = common.godot_case;

const gdzig = @import("gdzig");
const class = gdzig.class;
const classdb = gdzig.class.ClassDb;
const MethodFlags = gdzig.global.MethodFlags;
const StringName = gdzig.builtin.StringName;
const Variant = gdzig.builtin.Variant;

const ptrcall = @import("../class/ptrcall.zig");

const Registry = @import("Registry.zig");

// CloudFormation Template Generation for Home
// Generates AWS CloudFormation templates from type-safe Zig definitions
//
// Based on the ts-cloud pattern:
// 1. Define infrastructure as typed structs
// 2. Build CloudFormation resources using module helpers
// 3. Output valid CloudFormation JSON/YAML

const std = @import("std");
const Allocator = std.mem.Allocator;
const cloud = @import("cloud.zig");

// ============================================================================
// CloudFormation Template Types
// ============================================================================

/// CloudFormation intrinsic function references
pub const Ref = struct {
    ref: []const u8,

    pub fn init(logical_id: []const u8) Ref {
        return .{ .ref = logical_id };
    }
};

/// CloudFormation Fn::GetAtt
pub const GetAtt = struct {
    resource: []const u8,
    attribute: []const u8,

    pub fn init(resource: []const u8, attribute: []const u8) GetAtt {
        return .{ .resource = resource, .attribute = attribute };
    }
};

/// CloudFormation Fn::Sub
pub const Sub = struct {
    template: []const u8,
    variables: ?std.StringHashMap(CfValue) = null,
    owned_template: bool = false,

    pub fn init(template: []const u8) Sub {
        return .{ .template = template };
    }

    pub fn initOwned(template: []const u8) Sub {
        return .{ .template = template, .owned_template = true };
    }

    pub fn withVars(template: []const u8, variables: std.StringHashMap(CfValue)) Sub {
        return .{ .template = template, .variables = variables };
    }
};

/// CloudFormation Fn::Join
pub const Join = struct {
    delimiter: []const u8,
    values: []const CfValue,

    pub fn init(delimiter: []const u8, values: []const CfValue) Join {
        return .{ .delimiter = delimiter, .values = values };
    }
};

/// CloudFormation Fn::If
pub const If = struct {
    condition: []const u8,
    if_true: *const CfValue,
    if_false: *const CfValue,

    pub fn init(condition: []const u8, if_true: *const CfValue, if_false: *const CfValue) If {
        return .{ .condition = condition, .if_true = if_true, .if_false = if_false };
    }
};

/// CloudFormation value that can be a literal or intrinsic function
pub const CfValue = union(enum) {
    string: []const u8,
    owned_string: []const u8,
    integer: i64,
    float: f64,
    boolean: bool,
    array: []const CfValue,
    object: std.StringHashMap(CfValue),
    ref: Ref,
    get_att: GetAtt,
    sub: Sub,
    join: Join,
    cf_if: If,
    null_value,

    pub fn fromString(s: []const u8) CfValue {
        return .{ .string = s };
    }

    pub fn str(s: []const u8) CfValue {
        return .{ .string = s };
    }

    pub fn fromInt(i: i64) CfValue {
        return .{ .integer = i };
    }

    pub fn int(i: i64) CfValue {
        return .{ .integer = i };
    }

    pub fn fromBool(b: bool) CfValue {
        return .{ .boolean = b };
    }

    pub fn refTo(logical_id: []const u8) CfValue {
        return .{ .ref = Ref.init(logical_id) };
    }

    pub fn fromGetAtt(resource: []const u8, attribute: []const u8) CfValue {
        return .{ .get_att = GetAtt.init(resource, attribute) };
    }

    /// Recursively free all allocated memory in this CfValue
    pub fn deinit(self: *CfValue, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .owned_string => |s| allocator.free(s),
            .array => |arr| {
                for (arr) |*item| {
                    var val = item.*;
                    val.deinit(allocator);
                }
                allocator.free(arr);
            },
            .object => |*obj| {
                var iter = obj.iterator();
                while (iter.next()) |entry| {
                    var val = entry.value_ptr.*;
                    val.deinit(allocator);
                }
                obj.deinit();
            },
            .sub => |*s| {
                if (s.owned_template) allocator.free(s.template);
                if (s.variables) |*vars| {
                    var iter = vars.iterator();
                    while (iter.next()) |entry| {
                        var val = entry.value_ptr.*;
                        val.deinit(allocator);
                    }
                    vars.deinit();
                }
            },
            .join => |j| {
                for (j.values) |item| {
                    var val = item;
                    val.deinit(allocator);
                }
                allocator.free(j.values);
            },
            .cf_if => |i| {
                var t = i.if_true.*;
                t.deinit(allocator);
                allocator.destroy(i.if_true);
                var f = i.if_false.*;
                f.deinit(allocator);
                allocator.destroy(i.if_false);
            },
            else => {},
        }
    }
};

/// CloudFormation Parameter definition
pub const Parameter = struct {
    type: ParameterType = .String,
    default: ?CfValue = null,
    description: ?[]const u8 = null,
    allowed_values: ?[]const []const u8 = null,
    min_length: ?u32 = null,
    max_length: ?u32 = null,
    min_value: ?i64 = null,
    max_value: ?i64 = null,
    no_echo: bool = false,
    constraint_description: ?[]const u8 = null,

    pub const ParameterType = enum {
        String,
        Number,
        CommaDelimitedList,
        AWS_EC2_KeyPair_KeyName,
        AWS_EC2_SecurityGroup_Id,
        AWS_EC2_Subnet_Id,
        AWS_EC2_VPC_Id,
        AWS_SSM_Parameter_Value_String,

        pub fn toString(self: ParameterType) []const u8 {
            return switch (self) {
                .String => "String",
                .Number => "Number",
                .CommaDelimitedList => "CommaDelimitedList",
                .AWS_EC2_KeyPair_KeyName => "AWS::EC2::KeyPair::KeyName",
                .AWS_EC2_SecurityGroup_Id => "AWS::EC2::SecurityGroup::Id",
                .AWS_EC2_Subnet_Id => "AWS::EC2::Subnet::Id",
                .AWS_EC2_VPC_Id => "AWS::EC2::VPC::Id",
                .AWS_SSM_Parameter_Value_String => "AWS::SSM::Parameter::Value<String>",
            };
        }
    };
};

/// CloudFormation Output definition
pub const Output = struct {
    description: ?[]const u8 = null,
    value: CfValue,
    export_name: ?[]const u8 = null,
    condition: ?[]const u8 = null,
};

/// CloudFormation Condition definition
pub const Condition = union(enum) {
    equals_cond: struct { left: CfValue, right: CfValue },
    cf_and: []const *const Condition,
    cf_or: []const *const Condition,
    cf_not: *const Condition,

    pub fn equals(left: CfValue, right: CfValue) Condition {
        return .{ .equals_cond = .{ .left = left, .right = right } };
    }
};

/// CloudFormation Resource definition
pub const Resource = struct {
    type: []const u8,
    properties: std.StringHashMap(CfValue),
    depends_on: ?[]const []const u8 = null,
    condition: ?[]const u8 = null,
    deletion_policy: ?DeletionPolicy = null,
    update_replace_policy: ?DeletionPolicy = null,
    metadata: ?std.StringHashMap(CfValue) = null,

    pub const DeletionPolicy = enum {
        Delete,
        Retain,
        Snapshot,

        pub fn toString(self: DeletionPolicy) []const u8 {
            return switch (self) {
                .Delete => "Delete",
                .Retain => "Retain",
                .Snapshot => "Snapshot",
            };
        }
    };
};

/// Complete CloudFormation Template
pub const Template = struct {
    allocator: Allocator,
    aws_template_format_version: []const u8 = "2010-09-09",
    description: ?[]const u8 = null,
    parameters: std.StringHashMap(Parameter),
    mappings: std.StringHashMap(std.StringHashMap(std.StringHashMap([]const u8))),
    conditions: std.StringHashMap(Condition),
    resources: std.StringHashMap(Resource),
    outputs: std.StringHashMap(Output),

    pub fn init(allocator: Allocator) Template {
        return .{
            .allocator = allocator,
            .parameters = std.StringHashMap(Parameter).init(allocator),
            .mappings = std.StringHashMap(std.StringHashMap(std.StringHashMap([]const u8))).init(allocator),
            .conditions = std.StringHashMap(Condition).init(allocator),
            .resources = std.StringHashMap(Resource).init(allocator),
            .outputs = std.StringHashMap(Output).init(allocator),
        };
    }

    pub fn deinit(self: *Template) void {
        var param_iter = self.parameters.valueIterator();
        while (param_iter.next()) |param| {
            if (param.default) |*def| def.deinit(self.allocator);
        }
        self.parameters.deinit();

        var map_iter = self.mappings.valueIterator();
        while (map_iter.next()) |inner_map| {
            var inner_iter = inner_map.valueIterator();
            while (inner_iter.next()) |leaf_map| {
                leaf_map.deinit();
            }
            inner_map.deinit();
        }
        self.mappings.deinit();
        self.conditions.deinit();

        var res_iter = self.resources.iterator();
        while (res_iter.next()) |entry| {
            var prop_iter = entry.value_ptr.properties.valueIterator();
            while (prop_iter.next()) |val| {
                val.deinit(self.allocator);
            }
            entry.value_ptr.properties.deinit();
            if (entry.value_ptr.metadata) |*meta| {
                var meta_iter = meta.valueIterator();
                while (meta_iter.next()) |val| {
                    val.deinit(self.allocator);
                }
                meta.deinit();
            }
        }
        self.resources.deinit();

        var out_iter = self.outputs.valueIterator();
        while (out_iter.next()) |out| {
            out.value.deinit(self.allocator);
        }
        self.outputs.deinit();
    }

    fn deinitResource(allocator: Allocator, resource: *Resource) void {
        var prop_iter = resource.properties.valueIterator();
        while (prop_iter.next()) |val| {
            val.deinit(allocator);
        }
        resource.properties.deinit();
        if (resource.metadata) |*meta| {
            var meta_iter = meta.valueIterator();
            while (meta_iter.next()) |val| {
                val.deinit(allocator);
            }
            meta.deinit();
        }
    }

    pub fn addParameter(self: *Template, name: []const u8, param: Parameter) !void {
        if (try self.parameters.fetchPut(name, param)) |old| {
            var old_param = old.value;
            if (old_param.default) |*def| def.deinit(self.allocator);
        }
    }

    pub fn addCondition(self: *Template, name: []const u8, condition: Condition) !void {
        _ = try self.conditions.fetchPut(name, condition);
    }

    pub fn addResource(self: *Template, logical_id: []const u8, resource: Resource) !void {
        if (try self.resources.fetchPut(logical_id, resource)) |old| {
            var old_res = old.value;
            deinitResource(self.allocator, &old_res);
        }
    }

    pub fn addOutput(self: *Template, name: []const u8, output: Output) !void {
        if (try self.outputs.fetchPut(name, output)) |old| {
            var old_val = old.value.value;
            old_val.deinit(self.allocator);
        }
    }

    /// Generate JSON representation of the CloudFormation template
    pub fn toJson(self: *const Template) ![]u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const writer = &aw.writer;

        try writer.writeAll("{\n");
        try writer.writeAll("  \"AWSTemplateFormatVersion\": ");
        try writeJsonString(writer, self.aws_template_format_version);

        if (self.description) |desc| {
            try writer.writeAll(",\n  \"Description\": ");
            try writeJsonString(writer, desc);
        }

        // Parameters
        if (self.parameters.count() > 0) {
            try writer.writeAll(",\n  \"Parameters\": {\n");
            var first = true;
            var param_iter = self.parameters.iterator();
            while (param_iter.next()) |entry| {
                if (!first) try writer.writeAll(",\n");
                first = false;
                try self.writeParameter(writer, entry.key_ptr.*, entry.value_ptr.*);
            }
            try writer.writeAll("\n  }");
        }

        // Mappings
        if (self.mappings.count() > 0) {
            try writer.writeAll(",\n  \"Mappings\": {\n");
            var first_top = true;
            var map_iter = self.mappings.iterator();
            while (map_iter.next()) |top_entry| {
                if (!first_top) try writer.writeAll(",\n");
                first_top = false;
                try writer.writeAll("    ");
                try writeJsonString(writer, top_entry.key_ptr.*);
                try writer.writeAll(": {");
                var first_mid = true;
                var mid_iter = top_entry.value_ptr.iterator();
                while (mid_iter.next()) |mid_entry| {
                    if (!first_mid) try writer.writeAll(", ");
                    first_mid = false;
                    try writeJsonString(writer, mid_entry.key_ptr.*);
                    try writer.writeAll(": {");
                    var first_leaf = true;
                    var leaf_iter = mid_entry.value_ptr.iterator();
                    while (leaf_iter.next()) |leaf_entry| {
                        if (!first_leaf) try writer.writeAll(", ");
                        first_leaf = false;
                        try writeJsonString(writer, leaf_entry.key_ptr.*);
                        try writer.writeAll(": ");
                        try writeJsonString(writer, leaf_entry.value_ptr.*);
                    }
                    try writer.writeAll("}");
                }
                try writer.writeAll("}");
            }
            try writer.writeAll("\n  }");
        }

        // Conditions
        if (self.conditions.count() > 0) {
            try writer.writeAll(",\n  \"Conditions\": {\n");
            var first = true;
            var cond_iter = self.conditions.iterator();
            while (cond_iter.next()) |entry| {
                if (!first) try writer.writeAll(",\n");
                first = false;
                try self.writeCondition(writer, entry.key_ptr.*, entry.value_ptr.*);
            }
            try writer.writeAll("\n  }");
        }

        // Resources
        if (self.resources.count() > 0) {
            try writer.writeAll(",\n  \"Resources\": {\n");
            var first = true;
            var res_iter = self.resources.iterator();
            while (res_iter.next()) |entry| {
                if (!first) try writer.writeAll(",\n");
                first = false;
                try self.writeResource(writer, entry.key_ptr.*, entry.value_ptr.*);
            }
            try writer.writeAll("\n  }");
        }

        // Outputs
        if (self.outputs.count() > 0) {
            try writer.writeAll(",\n  \"Outputs\": {\n");
            var first = true;
            var out_iter = self.outputs.iterator();
            while (out_iter.next()) |entry| {
                if (!first) try writer.writeAll(",\n");
                first = false;
                try self.writeOutput(writer, entry.key_ptr.*, entry.value_ptr.*);
            }
            try writer.writeAll("\n  }");
        }

        try writer.writeAll("\n}\n");
        return try aw.toOwnedSlice();
    }

    fn writeParameter(self: *const Template, writer: anytype, name: []const u8, param: Parameter) !void {
        _ = self;
        try writer.writeAll("    ");
        try writeJsonString(writer, name);
        try writer.writeAll(": {\n      \"Type\": ");
        try writeJsonString(writer, param.type.toString());

        if (param.description) |desc| {
            try writer.writeAll(",\n      \"Description\": ");
            try writeJsonString(writer, desc);
        }

        if (param.default) |def| {
            try writer.writeAll(",\n      \"Default\": ");
            try writeValue(writer, def, 6);
        }

        if (param.allowed_values) |vals| {
            try writer.writeAll(",\n      \"AllowedValues\": [");
            for (vals, 0..) |v, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeJsonString(writer, v);
            }
            try writer.writeAll("]");
        }

        if (param.min_length) |ml| {
            try writer.print(",\n      \"MinLength\": {d}", .{ml});
        }

        if (param.max_length) |ml| {
            try writer.print(",\n      \"MaxLength\": {d}", .{ml});
        }

        if (param.min_value) |mv| {
            try writer.print(",\n      \"MinValue\": {d}", .{mv});
        }

        if (param.max_value) |mv| {
            try writer.print(",\n      \"MaxValue\": {d}", .{mv});
        }

        if (param.constraint_description) |cd| {
            try writer.writeAll(",\n      \"ConstraintDescription\": ");
            try writeJsonString(writer, cd);
        }

        if (param.no_echo) {
            try writer.writeAll(",\n      \"NoEcho\": true");
        }

        try writer.writeAll("\n    }");
    }

    fn writeCondition(self: *const Template, writer: anytype, name: []const u8, condition: Condition) !void {
        try writer.writeAll("    ");
        try writeJsonString(writer, name);
        try writer.writeAll(": ");
        try self.writeConditionValue(writer, condition);
    }

    fn writeConditionValue(self: *const Template, writer: anytype, condition: Condition) !void {
        switch (condition) {
            .equals_cond => |eq| {
                try writer.writeAll("{\"Fn::Equals\": [");
                try writeValue(writer, eq.left, 0);
                try writer.writeAll(", ");
                try writeValue(writer, eq.right, 0);
                try writer.writeAll("]}");
            },
            .cf_not => |cond| {
                try writer.writeAll("{\"Fn::Not\": [");
                try self.writeConditionValue(writer, cond.*);
                try writer.writeAll("]}");
            },
            .cf_and => |conds| {
                try writer.writeAll("{\"Fn::And\": [");
                for (conds, 0..) |c, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try self.writeConditionValue(writer, c.*);
                }
                try writer.writeAll("]}");
            },
            .cf_or => |conds| {
                try writer.writeAll("{\"Fn::Or\": [");
                for (conds, 0..) |c, i| {
                    if (i > 0) try writer.writeAll(", ");
                    try self.writeConditionValue(writer, c.*);
                }
                try writer.writeAll("]}");
            },
        }
    }

    fn writeResource(self: *const Template, writer: anytype, logical_id: []const u8, resource: Resource) !void {
        _ = self;
        try writer.writeAll("    ");
        try writeJsonString(writer, logical_id);
        try writer.writeAll(": {\n      \"Type\": ");
        try writeJsonString(writer, resource.type);

        if (resource.condition) |cond| {
            try writer.writeAll(",\n      \"Condition\": ");
            try writeJsonString(writer, cond);
        }

        if (resource.deletion_policy) |policy| {
            try writer.writeAll(",\n      \"DeletionPolicy\": ");
            try writeJsonString(writer, policy.toString());
        }

        if (resource.update_replace_policy) |policy| {
            try writer.writeAll(",\n      \"UpdateReplacePolicy\": ");
            try writeJsonString(writer, policy.toString());
        }

        if (resource.metadata) |meta| {
            if (meta.count() > 0) {
                try writer.writeAll(",\n      \"Metadata\": {");
                var first_m = true;
                var m_iter = meta.iterator();
                while (m_iter.next()) |entry| {
                    if (!first_m) try writer.writeAll(", ");
                    first_m = false;
                    try writeJsonString(writer, entry.key_ptr.*);
                    try writer.writeAll(": ");
                    try writeValue(writer, entry.value_ptr.*, 8);
                }
                try writer.writeAll("}");
            }
        }

        if (resource.depends_on) |deps| {
            try writer.writeAll(",\n      \"DependsOn\": [");
            for (deps, 0..) |dep, i| {
                if (i > 0) try writer.writeAll(", ");
                try writeJsonString(writer, dep);
            }
            try writer.writeAll("]");
        }

        if (resource.properties.count() > 0) {
            try writer.writeAll(",\n      \"Properties\": {\n");
            var first = true;
            var prop_iter = resource.properties.iterator();
            while (prop_iter.next()) |entry| {
                if (!first) try writer.writeAll(",\n");
                first = false;
                try writer.writeAll("        ");
                try writeJsonString(writer, entry.key_ptr.*);
                try writer.writeAll(": ");
                try writeValue(writer, entry.value_ptr.*, 8);
            }
            try writer.writeAll("\n      }");
        }

        try writer.writeAll("\n    }");
    }

    fn writeOutput(self: *const Template, writer: anytype, name: []const u8, output: Output) !void {
        _ = self;
        try writer.writeAll("    ");
        try writeJsonString(writer, name);
        try writer.writeAll(": {\n");

        if (output.description) |desc| {
            try writer.writeAll("      \"Description\": ");
            try writeJsonString(writer, desc);
            try writer.writeAll(",\n");
        }

        try writer.writeAll("      \"Value\": ");
        try writeValue(writer, output.value, 6);

        if (output.export_name) |export_name| {
            try writer.writeAll(",\n      \"Export\": {\"Name\": ");
            try writeJsonString(writer, export_name);
            try writer.writeAll("}");
        }

        if (output.condition) |cond| {
            try writer.writeAll(",\n      \"Condition\": ");
            try writeJsonString(writer, cond);
        }

        try writer.writeAll("\n    }");
    }
};

fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeAll("\"");
    for (s) |c| {
        switch (c) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            0x08 => try writer.writeAll("\\b"),
            0x0c => try writer.writeAll("\\f"),
            else => if (c < 0x20) {
                try writer.print("\\u{x:0>4}", .{c});
            } else {
                try writer.writeByte(c);
            },
        }
    }
    try writer.writeAll("\"");
}

fn writeValue(writer: anytype, value: CfValue, indent: usize) !void {
    _ = indent;
    switch (value) {
        .string, .owned_string => |s| try writeJsonString(writer, s),
        .integer => |i| {
            try writer.print("{d}", .{i});
        },
        .float => |f| {
            if (!std.math.isFinite(f)) return error.InvalidFloat;
            try writer.print("{d}", .{f});
        },
        .boolean => |b| {
            try writer.writeAll(if (b) "true" else "false");
        },
        .array => |arr| {
            try writer.writeAll("[");
            for (arr, 0..) |item, idx| {
                if (idx > 0) try writer.writeAll(", ");
                try writeValue(writer, item, 0);
            }
            try writer.writeAll("]");
        },
        .object => |obj| {
            try writer.writeAll("{");
            var first = true;
            var iter = obj.iterator();
            while (iter.next()) |entry| {
                if (!first) try writer.writeAll(", ");
                first = false;
                try writeJsonString(writer, entry.key_ptr.*);
                try writer.writeAll(": ");
                try writeValue(writer, entry.value_ptr.*, 0);
            }
            try writer.writeAll("}");
        },
        .ref => |r| {
            try writer.writeAll("{\"Ref\": ");
            try writeJsonString(writer, r.ref);
            try writer.writeAll("}");
        },
        .get_att => |ga| {
            try writer.writeAll("{\"Fn::GetAtt\": [");
            try writeJsonString(writer, ga.resource);
            try writer.writeAll(", ");
            try writeJsonString(writer, ga.attribute);
            try writer.writeAll("]}");
        },
        .sub => |s| {
            if (s.variables) |vars| {
                try writer.writeAll("{\"Fn::Sub\": [");
                try writeJsonString(writer, s.template);
                try writer.writeAll(", {");
                var first = true;
                var iter = vars.iterator();
                while (iter.next()) |entry| {
                    if (!first) try writer.writeAll(", ");
                    first = false;
                    try writeJsonString(writer, entry.key_ptr.*);
                    try writer.writeAll(": ");
                    try writeValue(writer, entry.value_ptr.*, 0);
                }
                try writer.writeAll("}]}");
            } else {
                try writer.writeAll("{\"Fn::Sub\": ");
                try writeJsonString(writer, s.template);
                try writer.writeAll("}");
            }
        },
        .join => |j| {
            try writer.writeAll("{\"Fn::Join\": [");
            try writeJsonString(writer, j.delimiter);
            try writer.writeAll(", [");
            for (j.values, 0..) |v, idx| {
                if (idx > 0) try writer.writeAll(", ");
                try writeValue(writer, v, 0);
            }
            try writer.writeAll("]]}");
        },
        .cf_if => |i| {
            try writer.writeAll("{\"Fn::If\": [");
            try writeJsonString(writer, i.condition);
            try writer.writeAll(", ");
            try writeValue(writer, i.if_true.*, 0);
            try writer.writeAll(", ");
            try writeValue(writer, i.if_false.*, 0);
            try writer.writeAll("]}");
        },
        .null_value => {
            try writer.writeAll("null");
        },
    }
}

// ============================================================================
// CloudFormation Builder
// ============================================================================

/// Builder for constructing CloudFormation templates
pub const Builder = struct {
    allocator: Allocator,
    template: Template,
    project_name: []const u8,
    environment: []const u8,
    owned_strings: std.ArrayList([]u8) = .empty,
    owned_string_slices: std.ArrayList([]const []const u8) = .empty,

    pub fn init(allocator: Allocator, project_name: []const u8, environment: []const u8) Builder {
        var template = Template.init(allocator);
        template.description = "Generated by Home CloudFormation Builder";

        return .{
            .allocator = allocator,
            .template = template,
            .project_name = project_name,
            .environment = environment,
            .owned_strings = .empty,
            .owned_string_slices = .empty,
        };
    }

    pub fn deinit(self: *Builder) void {
        self.template.deinit();
        for (self.owned_strings.items) |s| {
            self.allocator.free(s);
        }
        self.owned_strings.deinit(self.allocator);
        for (self.owned_string_slices.items) |sl| {
            self.allocator.free(sl);
        }
        self.owned_string_slices.deinit(self.allocator);
    }

    /// Heap-allocate a `DependsOn` slice owned by this Builder (avoids stack UAR).
    pub fn ownedDependsOn(self: *Builder, deps: []const []const u8) ![]const []const u8 {
        const duped = try self.allocator.dupe([]const u8, deps);
        errdefer self.allocator.free(duped);
        try self.owned_string_slices.append(self.allocator, duped);
        return duped;
    }

    pub fn withDescription(self: *Builder, description: []const u8) *Builder {
        self.template.description = description;
        return self;
    }

    /// Generate a valid CloudFormation alphanumeric logical ID from a resource name
    pub fn logicalId(self: *Builder, suffix: []const u8) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        const writer = &aw.writer;

        const parts = [_][]const u8{ self.project_name, self.environment, suffix };
        for (parts) |part| {
            var cap_next = true;
            for (part) |c| {
                if (!std.ascii.isAlphanumeric(c)) {
                    cap_next = true;
                } else if (cap_next) {
                    try writer.writeByte(std.ascii.toUpper(c));
                    cap_next = false;
                } else {
                    try writer.writeByte(c);
                }
            }
        }

        const out = aw.written();
        if (out.len == 0 or !std.ascii.isAlphabetic(out[0])) {
            const prefixed = try std.fmt.allocPrint(self.allocator, "R{s}", .{out});
            aw.deinit();
            return prefixed;
        }
        return try aw.toOwnedSlice();
    }

    /// Generate a logical ID owned by the Builder (freed in Builder.deinit)
    pub fn ownedLogicalId(self: *Builder, suffix: []const u8) ![]const u8 {
        const owned = try self.logicalId(suffix);
        errdefer self.allocator.free(owned);
        try self.owned_strings.append(self.allocator, @constCast(owned));
        return owned;
    }

    /// Generate a resource name with project/environment prefix
    pub fn resourceName(self: *Builder, suffix: []const u8) ![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(self.allocator);
        errdefer aw.deinit();
        try aw.writer.print("{s}-{s}-{s}", .{ self.project_name, self.environment, suffix });
        return try aw.toOwnedSlice();
    }

    /// Generate a resource name owned by the Builder (freed in Builder.deinit)
    pub fn ownedResourceName(self: *Builder, suffix: []const u8) ![]const u8 {
        const owned = try self.resourceName(suffix);
        errdefer self.allocator.free(owned);
        try self.owned_strings.append(self.allocator, @constCast(owned));
        return owned;
    }

    /// Format a string owned by the Builder (freed in Builder.deinit)
    pub fn ownedFmt(self: *Builder, comptime fmt: []const u8, args: anytype) ![]const u8 {
        const owned = try std.fmt.allocPrint(self.allocator, fmt, args);
        errdefer self.allocator.free(owned);
        try self.owned_strings.append(self.allocator, owned);
        return owned;
    }

    /// Add standard environment parameter
    pub fn addEnvironmentParameter(self: *Builder) !void {
        try self.template.addParameter("Environment", .{
            .type = .String,
            .default = .{ .string = self.environment },
            .description = "Deployment environment",
            .allowed_values = &[_][]const u8{ "development", "staging", "production" },
        });
    }

    /// Add IsProduction condition
    pub fn addProductionCondition(self: *Builder) !void {
        try self.template.addCondition("IsProduction", Condition.equals(
            CfValue.refTo("Environment"),
            CfValue.str("production"),
        ));
    }

    /// Build and return the template JSON
    pub fn build(self: *Builder) ![]u8 {
        return self.template.toJson();
    }

    /// Get direct access to the template for advanced modifications
    pub fn getTemplate(self: *Builder) *Template {
        return &self.template;
    }
};

// ============================================================================
// Intrinsic Function Helpers (Fn namespace like ts-cloud)
// ============================================================================

pub const Fn = struct {
    /// Create a Ref to another resource
    pub fn ref(logical_id: []const u8) CfValue {
        return CfValue.refTo(logical_id);
    }

    /// Get an attribute from a resource
    pub fn getAtt(resource: []const u8, attribute: []const u8) CfValue {
        return CfValue.fromGetAtt(resource, attribute);
    }

    /// String substitution
    pub fn sub(template: []const u8) CfValue {
        return .{ .sub = Sub.init(template) };
    }

    /// Join strings with delimiter
    pub fn join(allocator: Allocator, delimiter: []const u8, values: []const CfValue) !CfValue {
        const owned_values = try allocator.dupe(CfValue, values);
        return .{ .join = Join.init(delimiter, owned_values) };
    }

    /// Conditional value
    pub fn ifCond(allocator: Allocator, condition: []const u8, if_true: CfValue, if_false: CfValue) !CfValue {
        const true_ptr = try allocator.create(CfValue);
        errdefer allocator.destroy(true_ptr);
        true_ptr.* = if_true;
        const false_ptr = try allocator.create(CfValue);
        false_ptr.* = if_false;
        return .{ .cf_if = If.init(condition, true_ptr, false_ptr) };
    }

    /// Create equals condition
    pub fn equals(left: CfValue, right: CfValue) Condition {
        return Condition.equals(left, right);
    }
};

// ============================================================================
// Tests
// ============================================================================

test "create basic template" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator, "my-app", "production");
    defer builder.deinit();

    _ = builder.withDescription("Test template");
    try builder.addEnvironmentParameter();
    try builder.addProductionCondition();

    const json = try builder.build();
    defer allocator.free(json);

    try std.testing.expect(json.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, json, "AWSTemplateFormatVersion") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "Environment") != null);
}

test "generate logical id" {
    const allocator = std.testing.allocator;

    var builder = Builder.init(allocator, "my-app", "prod");
    defer builder.deinit();

    const id = try builder.logicalId("bucket");
    defer allocator.free(id);

    try std.testing.expectEqualStrings("MyAppProdBucket", id);
}

test "CfValue ref serialization" {
    const allocator = std.testing.allocator;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    const value = Fn.ref("MyBucket");
    try writeValue(&aw.writer, value, 0);

    try std.testing.expectEqualStrings("{\"Ref\": \"MyBucket\"}", aw.written());
}

test "CfValue getAtt serialization" {
    const allocator = std.testing.allocator;

    var aw: std.Io.Writer.Allocating = .init(allocator);
    defer aw.deinit();

    const value = Fn.getAtt("MyBucket", "Arn");
    try writeValue(&aw.writer, value, 0);

    try std.testing.expectEqualStrings("{\"Fn::GetAtt\": [\"MyBucket\", \"Arn\"]}", aw.written());
}

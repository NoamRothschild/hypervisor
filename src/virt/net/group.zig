const std = @import("std");
const kalloc = &@import("../../mem/allocator.zig").kalloc;
const VMState = @import("../vmx.zig").VMState;

pub const Group = struct {
    body: std.ArrayListUnmanaged(*VMState),

    pub const init: Group = .{ .body = .empty };

    pub fn add(self: *Group, vm: *VMState) error{OutOfMemory}!void {
        try self.body.append(kalloc.allocator(), vm);
    }

    /// TODO: bind this when deinit() for a vm becomes a thing.
    pub fn remove(self: *Group, vm: *VMState) void {
        for (self.body.items, 0..) |some_vm, i| {
            if (some_vm == vm) {
                _ = self.body.swapRemove(i);
                return;
            }
        }
    }

    pub fn find(self: *Group, id: u8) ?*VMState {
        for (self.body.items) |vm| {
            if (vm.id == id)
                return vm;
        }
        return null;
    }
};

pub const GroupPool = struct {
    groups: [256]Group,

    pub const init: GroupPool = .{ .groups = @splat(Group.init) };

    /// adds the given VM to the groups children and return the group's ptr
    pub fn add(self: *GroupPool, group_id: u8, vm: *VMState) error{OutOfMemory}!*Group {
        try self.groups[group_id].add(vm);
        return &self.groups[group_id];
    }
};

pub var pool: GroupPool = .init;

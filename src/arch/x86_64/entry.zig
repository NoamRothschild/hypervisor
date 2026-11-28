const std = @import("std");
const paging = @import("paging.zig");
const idt = @import("idt.zig");
const debug = @import("../../debug.zig");
const kmain = @import("../../main.zig").kmain;

const multiboot2_header_magic = 0xe85250d6;
const grub_multiboot_architecture_i386 = 0;

pub const MultiBootHeaderV2 = extern struct {
    magic: u32 = multiboot2_header_magic,
    arch: u32 = grub_multiboot_architecture_i386,
    len: u32 = @sizeOf(MultiBootHeaderV2),
    checksum: u32 = 0x100000000 - (multiboot2_header_magic + grub_multiboot_architecture_i386 + @sizeOf(MultiBootHeaderV2)),
    info_req_type: u16 align(8) = 1,
    info_req_flags: u16 = 0,
    info_req_size: u32 = 16,
    info_req_mmap: u32 = 6,
    info_req_padding: u32 = 0,
    end_tag: u64 = 8 << 32,
};

export const multiboot_header: MultiBootHeaderV2 align(4) linksection(".multiboot") = .{};

/// gets called at the end of entry.asm
export fn realMode64() linksection(".text.boot") callconv(.c) void {
    idt.init();

    kmain() catch |err| {
        std.log.err("kmain failed with err {s}\n", .{@errorName(err)});
        if (@errorReturnTrace()) |trace| {
            debug.printf("call stack trace:\n", .{});
            const len = @min(trace.instruction_addresses.len, trace.index);
            for (trace.instruction_addresses[0..len], 0..) |addr, i| {
                debug.printf("  #{d}: 0x{x}\n", .{ i, addr });
            }
        }
    };
}

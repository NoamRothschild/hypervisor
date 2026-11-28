///! ref: https://hv.smallkirby.com/en/vmm/io
const std = @import("std");
const debug = @import("../debug.zig");
const vmx = @import("vmx.zig");
const Vcpu = @import("vcpu.zig").Vcpu;
const Pcpu = @import("pcpu.zig").Pcpu;
const pic_hw = @import("../arch/x86_64/pic.zig");
const IoQual = vmx.ExitQualification.Io;

pub fn handleIo(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    return switch (qual.direction) {
        .in => handleIoIn(vcpu, qual),
        .out => handleIoOut(vcpu, qual),
    };
}

pub fn handleIoIn(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    return switch (qual.port) {
        0x0020...0x0021 => try handlePicIn(vcpu, qual),
        0x0040...0x0047 => {}, // PIT ports, current set to passthrough
        0x0060...0x0064 => vcpu.regs.rax = 0, // PS/2, unimplemented
        0x04D0...0x04D1 => vcpu.regs.rax = 0, // PIC ELCR, every IRQ edge-triggered
        0x0070...0x0071 => vcpu.regs.rax = 0, // RTC, unimplemented
        0x0080...0x008F => {}, // DMA, unimplemented
        0x00A0...0x00A1 => try handlePicIn(vcpu, qual),
        0x02E8...0x02EF => {}, // fourth serial port, ignore
        0x02F8...0x02FF => {}, // second serial port, ignore
        0x03B0...0x03DF => vcpu.regs.rax = 0, // VGA, unimplemented
        0x03E8...0x03EF => {}, // third serial port, ignore
        0x03F8...0x03FF => try handleSerialIn(vcpu, qual),
        0x0CF8...0x0CFF => vcpu.regs.rax = 0, // PCI, unimplemented
        0xC000...0xCFFF => {}, // Old PCI, ignore
        else => vcpu.abortMsg("Unhandled I/O-in port: 0x{X}\n", .{qual.port}),
    };
}

pub fn handleIoOut(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    return switch (qual.port) {
        0x0020...0x0021 => try handlePicOut(vcpu, qual),
        0x0040...0x0047 => {}, // PIT ports, current set to passthrough
        0x0060...0x0064 => {}, // PS/2, unimplemented
        0x0070...0x0071 => {}, // RTC, unimplemented
        0x0080...0x008F => {}, // DMA, unimplemented
        0x00A0...0x00A1 => try handlePicOut(vcpu, qual),
        0x02E8...0x02EF => {}, // fourth serial port, ignore
        0x02F8...0x02FF => {}, // second serial port, ignore
        0x03B0...0x03DF => {}, // VGA, unimplemented
        0x03F8...0x03FF => try handleSerialOut(vcpu, qual),
        0x03E8...0x03EF => {}, // third serial port, ignore
        0x0CF8...0x0CFF => {}, // PCI, unimplemented
        0xC000...0xCFFF => {}, // Old PCI, ignore
        else => vcpu.abortMsg("Unhandled I/O-out port: 0x{X}\n", .{qual.port}),
    };
}

pub const Serial = struct {
    /// Interrupt Enable Register
    ier: u8 = 0,
    /// Modem Control Register
    mcr: u8 = 0,
    /// a "transmit buffer empty" interrupt the guest has not read from the IIR yet
    thre_pending: bool = false,
    /// input from COM2 the guest has not read yet, see `receiveInput`
    rx: [256]u8 = undefined,
    rx_head: u8 = 0,
    rx_len: u16 = 0,

    const ier_rdi: u8 = 1 << 0;
    const ier_thre: u8 = 1 << 1;
    const iir_no_int: u8 = 0b001;
    const iir_thre: u8 = 0b010;
    const iir_rdi: u8 = 0b100;
    const lsr_data_ready: u8 = 1 << 0;
    /// the transmit holding register and the transmitter are always empty, COM2 takes each byte at once
    const lsr_tx_empty: u8 = 1 << 5 | 1 << 6;
    /// the guest's COM1 IRQ, every interrupt of its UART raises it
    const irq: u4 = 4;

    /// COM2 takes every byte at once, so the transmit buffer is empty again as soon as it is written to
    fn raiseThre(self: *Serial, vm: *vmx.VMState) void {
        if (self.ier & ier_thre == 0) return;
        self.thre_pending = true;
        vm.pending_irq.set(irq);
    }

    /// `byte` is dropped when the queue is full
    fn receive(self: *Serial, vm: *vmx.VMState, byte: u8) void {
        if (self.rx_len == self.rx.len) return;
        self.rx[self.rx_head +% @as(u8, @truncate(self.rx_len))] = byte;
        self.rx_len += 1;
        if (self.ier & ier_rdi != 0) vm.pending_irq.set(irq);
    }

    fn read(self: *Serial) ?u8 {
        if (self.rx_len == 0) return null;
        const byte = self.rx[self.rx_head];
        self.rx_head +%= 1;
        self.rx_len -= 1;
        return byte;
    }

    /// the highest priority interrupt pending, received data before THRE. reading a THRE clears it.
    fn readIir(self: *Serial) u8 {
        if (self.rx_len != 0 and self.ier & ier_rdi != 0) return iir_rdi;
        if (!self.thre_pending) return iir_no_int;
        self.thre_pending = false;
        return iir_thre;
    }

    fn readLsr(self: *Serial) u8 {
        return lsr_tx_empty | @as(u8, if (self.rx_len != 0) lsr_data_ready else 0);
    }
};

/// whether guest output also goes to COM1, mixed into the host's log so it shows when each
/// VM-exit happened. `zig build tui` turns it off (`main.zig`), it shows the host and the guests apart.
pub var echo_guests_on_com1 = true;

/// COM2's IRQ. guest input arrives on it, as `[guest id][byte]` pairs.
pub const input_irq: u4 = 3;
var input_guest: ?u8 = null;

/// Moves every byte COM2 received into the queue of the guest it is for (`Serial.receive`),
/// found among the vcpus `Pcpu.running` runs. called from the host's IRQ handler, which only
/// runs between VM-exit and VM-entry (`Vcpu.handleExit`), so no guest state is in use meanwhile.
pub fn receiveInput() void {
    const com2_lsr = UartReg.lsr.port(debug.COM2);
    while (debug.inb(com2_lsr) & Serial.lsr_data_ready != 0) {
        const byte = debug.inb(debug.COM2);
        const id = input_guest orelse {
            input_guest = byte;
            continue;
        };
        input_guest = null;
        deliver(findVm(id) orelse continue, byte);
    }
}

/// COM1's IRQ. what is typed into QEMU's terminal arrives on it, for `console_guest`.
pub const console_irq: u4 = 4;
/// the guest that gets COM1's input, as when COM1 was passed through
const console_guest: u8 = 0;

/// Moves every byte COM1 received into `console_guest`'s queue, like `receiveInput`.
pub fn receiveConsoleInput() void {
    const com1_lsr = UartReg.lsr.port(debug.COM1);
    const vm = findVm(console_guest) orelse return;

    while (debug.inb(com1_lsr) & Serial.lsr_data_ready != 0)
        deliver(vm, debug.inb(debug.COM1));
}

fn findVm(id: u8) ?*vmx.VMState {
    const pcpu = Pcpu.running orelse return null;
    for (pcpu.allVcpus()) |vcpu| {
        if (vcpu.vm.id != id) continue;
        return vcpu.vm;
    }
    return null;
}

fn deliver(vm: *vmx.VMState, byte: u8) void {
    vm.serial.receive(vm, byte);
}

const com1_base = 0x3F8;

/// a 16550's registers, by their offset from its base port
const UartReg = enum(u3) {
    data,
    /// the divisor latch's high byte instead while LCR.DLAB is set
    ier,
    /// IIR when read, FCR when written
    iir_fcr,
    /// the MSB is DLAB
    lcr,
    mcr,
    lsr,
    msr,
    scratch,

    fn of(com1_port: u16) UartReg {
        return @enumFromInt(@as(u3, @intCast(com1_port - com1_base)));
    }

    fn port(self: UartReg, base: u16) u16 {
        return base + @intFromEnum(self);
    }
};

pub fn handleSerialIn(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    vcpu.regs.rax = switch (UartReg.of(qual.port)) {
        .data => vcpu.vm.serial.read() orelse 0,
        .ier => vcpu.vm.serial.ier,
        .iir_fcr => vcpu.vm.serial.readIir(),
        .lcr => 0x00,
        .mcr => vcpu.vm.serial.mcr,
        .lsr => vcpu.vm.serial.readLsr(),
        .msr => debug.inb(qual.port), // pass-through
        .scratch => 0, // 8250
    };
}

fn handleSerialOut(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    switch (UartReg.of(qual.port)) {
        // tagged with the guest it came from. a single pcpu runs every vcpu,
        // so nothing can write to COM2 between the two bytes.
        .data => {
            debug.outb(debug.COM2, vcpu.vm.id);
            debug.outb(debug.COM2, @truncate(vcpu.regs.rax));
            if (echo_guests_on_com1) debug.outb(debug.COM1, @truncate(vcpu.regs.rax));
            vcpu.vm.serial.raiseThre(vcpu.vm);
        },
        .ier => {
            const serial = &vcpu.vm.serial;
            const enabled = ~serial.ier & @as(u8, @truncate(vcpu.regs.rax));
            serial.ier = @truncate(vcpu.regs.rax);
            // enabling THRE with an empty transmit buffer raises it right away
            if (enabled & Serial.ier_thre != 0) serial.raiseThre(vcpu.vm);
            // so does enabling received data with input queued
            if (enabled & Serial.ier_rdi != 0 and serial.rx_len != 0) vcpu.vm.pending_irq.set(Serial.irq);
            if (serial.ier & Serial.ier_thre == 0) serial.thre_pending = false;
        },
        .iir_fcr, .lcr, .scratch => {},
        .mcr => vcpu.vm.serial.mcr = @truncate(vcpu.regs.rax),
        .lsr, .msr => try vcpu.abortMsg("Unsupported I/O-out to the first serial port: 0x{X}\n", .{qual.port}),
    }
}

pub const Pic = struct {
    primary_mask: u8,
    secondary_mask: u8,
    primary_phase: InitPhase = .uninitialized,
    secondary_phase: InitPhase = .uninitialized,
    primary_base: u8 = 0,
    secondary_base: u8 = 0,

    const InitPhase = enum {
        uninitialized,
        awaiting_icw2,
        awaiting_icw3,
        awaiting_icw4,
        initialized,
    };

    pub const init: @This() = .{
        .primary_mask = 0xff,
        .secondary_mask = 0xff,
    };
};

fn handlePicIn(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    const pic = &vcpu.vm.pic;

    switch (qual.port) {
        // IRR or ISR, whichever OCW3 last picked. the host takes and EOIs every IRQ
        // before the guest sees it, so nothing is ever requested or in service here
        pic_hw.pic1_command, pic_hw.pic2_command => vcpu.regs.rax = 0,
        pic_hw.pic1_data => switch (pic.primary_phase) {
            .uninitialized, .initialized => vcpu.regs.rax = pic.primary_mask,
            else => try vcpu.abort(),
        },
        pic_hw.pic2_data => switch (pic.secondary_phase) {
            .uninitialized, .initialized => vcpu.regs.rax = pic.secondary_mask,
            else => try vcpu.abort(),
        },
        else => try vcpu.abort(),
    }
}

fn handlePicOut(vcpu: *Vcpu, qual: IoQual) error{Aborted}!void {
    const regs = &vcpu.regs;
    const pic = &vcpu.vm.pic;
    const dx: u8 = @truncate(regs.rax);
    const icw1 = pic_hw.icw1_init | pic_hw.icw1_icw4;

    switch (qual.port) {
        pic_hw.pic1_command => switch (dx) {
            icw1 => pic.primary_phase = .awaiting_icw2,
            // Specific-EOI
            // the host already sent the EOI, so the guest's are dropped
            0x60...0x67 => {},
            // OCW3, selects what reading this port returns, see `handlePicIn`
            0x08...0x0f => {},
            else => try vcpu.abort(),
        },
        pic_hw.pic1_data => switch (pic.primary_phase) {
            .uninitialized, .initialized => pic.primary_mask = dx,
            .awaiting_icw2 => {
                std.log.info("Primary PIC vector offset: 0x{X}\n", .{dx});
                pic.primary_base = dx;
                pic.primary_phase = .awaiting_icw3;
            },
            .awaiting_icw3 => {
                if (dx != (1 << pic_hw.cascade_irq))
                    try vcpu.abort();
                pic.primary_phase = .awaiting_icw4;
            },
            .awaiting_icw4 => pic.primary_phase = .initialized,
        },

        pic_hw.pic2_command => switch (dx) {
            icw1 => pic.secondary_phase = .awaiting_icw2,
            // Specific-EOI
            // the host already sent the EOI, so the guest's are dropped
            0x60...0x67 => {},
            // OCW3, selects what reading this port returns, see `handlePicIn`
            0x08...0x0f => {},
            else => try vcpu.abort(),
        },
        pic_hw.pic2_data => switch (pic.secondary_phase) {
            .uninitialized, .initialized => pic.secondary_mask = dx,
            .awaiting_icw2 => {
                std.log.info("Secondary PIC vector offset: 0x{X}\n", .{dx});
                pic.secondary_base = dx;
                pic.secondary_phase = .awaiting_icw3;
            },
            .awaiting_icw3 => {
                if (dx != pic_hw.cascade_irq)
                    try vcpu.abort();
                pic.secondary_phase = .awaiting_icw4;
            },
            .awaiting_icw4 => pic.secondary_phase = .initialized,
        },
        else => try vcpu.abort(),
    }
}

const std = @import("std");
const KAlloc = @import("../mem/allocator.zig").KAlloc;
const HostPhys = @import("../mem/address.zig").HostPhys;
const bits = @import("bits.zig");

pub inline fn rdmsr(msr_id: All) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;

    asm volatile ("rdmsr"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [msr] "{ecx}" (@intFromEnum(msr_id)),
    );
    return (@as(u64, high) << 32) | low;
}

pub inline fn rdmsrAs(comptime T: type, msr_id: All) T {
    return bits.fromU64(T, rdmsr(msr_id));
}

/// writes the bits of `value`, whatever its type
pub inline fn wrmsr(msr_id: All, value: anytype) void {
    const raw = bits.toU64(value);
    const low: u32 = @truncate(raw);
    const high: u32 = @truncate(raw >> 32);

    asm volatile ("wrmsr"
        :
        : [low] "{eax}" (low),
          [high] "{edx}" (high),
          [msr] "{ecx}" (@intFromEnum(msr_id)),
        : .{ .memory = true });
}

/// MSRs the guest's CPU doesn't have. accessing one raises #GP, as on hardware.
pub fn isAbsent(id: All) bool {
    const AbsetValue = enum(u32) {
        AMD64_DE_CFG = 0xc0011029, // AMD only
        IA32_PPERF = 0x0000064e,
        SMI_COUNT = 0x00000034,
        _,
    };
    return switch (@as(AbsetValue, @enumFromInt(@intFromEnum(id)))) {
        // Linux probes it with rdmsr_safe even on Intel (LFENCE_RDTSC is set there too)
        .AMD64_DE_CFG => true,
        // probed with rdmsr_safe by the perf "msr" PMU once the guest has a TSC
        .IA32_PPERF, .SMI_COUNT => true,
        _ => false,
    };
}

/// Intel defined MSRs.
/// source: https://elixir.bootlin.com/linux/v4.2/source/arch/x86/include/asm/msr-index.h#L375
pub const All = enum(u32) {
    IA32_P5_MC_ADDR = 0x00000000,
    IA32_P5_MC_TYPE = 0x00000001,
    IA32_TSC = 0x00000010,
    IA32_PLATFORM_ID = 0x00000017,
    IA32_EBL_CR_POWERON = 0x0000002a,
    EBC_FREQUENCY_ID = 0x0000002c,
    SMI_COUNT = 0x00000034,
    IA32_FEATURE_CONTROL = 0x0000003a,
    IA32_TSC_ADJUST = 0x0000003b,
    IA32_MISC_ENABLE = 0x000001a0,
    IA32_BNDCFGS = 0x00000d90,
    IA32_DEBUGCTLMSR = 0x000001d9,
    IA32_LASTBRANCHFROMIP = 0x000001db,
    IA32_LASTBRANCHTOIP = 0x000001dc,
    IA32_LASTINTFROMIP = 0x000001dd,
    IA32_LASTINTTOIP = 0x000001de,
    IA32_VMX_BASIC = 0x00000480,
    IA32_VMX_PINBASED_CTLS = 0x00000481,
    IA32_VMX_PROCBASED_CTLS = 0x00000482,
    IA32_VMX_EXIT_CTLS = 0x00000483,
    IA32_VMX_ENTRY_CTLS = 0x00000484,
    IA32_VMX_MISC = 0x00000485,
    IA32_VMX_CR0_FIXED0 = 0x00000486,
    IA32_VMX_CR0_FIXED1 = 0x00000487,
    IA32_VMX_CR4_FIXED0 = 0x00000488,
    IA32_VMX_CR4_FIXED1 = 0x00000489,
    IA32_VMX_VMCS_ENUM = 0x0000048a,
    IA32_VMX_PROCBASED_CTLS2 = 0x0000048b,
    IA32_VMX_EPT_VPID_CAP = 0x0000048c,
    IA32_VMX_TRUE_PINBASED_CTLS = 0x0000048d,
    IA32_VMX_TRUE_PROCBASED_CTLS = 0x0000048e,
    IA32_VMX_TRUE_EXIT_CTLS = 0x0000048f,
    IA32_VMX_TRUE_ENTRY_CTLS = 0x00000490,
    IA32_VMX_VMFUNC = 0x00000491,
    EFER = 0xc0000080, // extended feature register
    STAR = 0xc0000081, // legacy mode SYSCALL target
    LSTAR = 0xc0000082, // long mode SYSCALL target
    CSTAR = 0xc0000083, // compat mode SYSCALL target
    SYSCALL_MASK = 0xc0000084, // EFLAGS mask for syscall
    FS_BASE = 0xc0000100, // 64bit FS base
    GS_BASE = 0xc0000101, // 64bit GS base
    KERNEL_GS_BASE = 0xc0000102, // SwapGS GS shadow
    TSC_AUX = 0xc0000103, // Auxiliary TSC
    IA32_SYSENTER_CS = 0x00000174,
    IA32_SYSENTER_ESP = 0x00000175,
    IA32_SYSENTER_EIP = 0x00000176,
    IA32_UCODE_REV = 0x0000008b,
    IA32_ARCH_CAPABILITIES = 0x0000010a,
    MISC_FEATURES_ENABLES = 0x00000140,
    MSR_PLATFORM_ENERGY_COUNTER = 0x0000064d,
    MSR_PP1_ENERGY_STATUS = 0x00000641,
    MSR_DRAM_ENERGY_STATUS = 0x00000619,
    MSR_PKG_ENERGY_STATUS = 0x00000611,
    MSR_PP0_ENERGY_STATUS = 0x00000639,
    MSR_RAPL_POWER_UNIT = 0x00000606,
    MSR_PLATFORM_INFO = 0x000000ce,
    IA32_MCG_CAP = 0x00000179,
    IA32_APIC_BASE = 0x0000001b,
    _,

    pub fn read(self: @This()) u64 {
        return rdmsr(self);
    }
};

/// machine check error banks reported in IA32_MCG_CAP, their MSRs are RAZ/WI
pub const mc_bank_count = 4;

/// MCi_CTL/STATUS/ADDR/MISC of each bank live at 0x400 + 4 * bank + {0..3}
pub fn isMcBankMsr(id: u32) bool {
    return id >= 0x400 and id < 0x400 + 4 * mc_bank_count;
}

pub const MsrArea = struct {
    const max_entries = 4096 / @sizeOf(Entry);

    pub const Entry = packed struct(u128) {
        index: u32,
        _rsvd: u32 = 0,
        data: u64,
    };

    entries: []Entry,
    registered_entries: usize = 0,

    pub fn init(alloc: *KAlloc) error{OutOfMemory}!MsrArea {
        const entries: *[max_entries]Entry = @ptrCast(try alloc.allocPage());
        @memset(entries.*[0..], std.mem.zeroes(Entry));
        return .{ .entries = entries };
    }

    pub fn set(self: *MsrArea, index: All, data: u64) void {
        return self.setByIndex(@intFromEnum(index), data);
    }

    pub fn setByIndex(self: *MsrArea, index: u32, data: u64) void {
        for (self.entries[0..self.registered_entries]) |*e| {
            if (e.index == index) {
                e.data = data;
                return;
            }
        }
        if (self.registered_entries + 1 > max_entries)
            @panic("Too many MSR entries registered");

        defer self.registered_entries += 1;
        self.entries[self.registered_entries] = .{
            .index = index,
            .data = data,
        };
    }

    pub fn savedMsrs(self: *MsrArea) []Entry {
        return self.entries[0..self.registered_entries];
    }

    pub fn find(self: *MsrArea, index: All) ?*Entry {
        for (self.entries[0..self.registered_entries]) |*e| {
            if (e.index == @intFromEnum(index))
                return e;
        }
        return null;
    }

    pub fn phys(self: *MsrArea) HostPhys {
        return @import("../mem/hhdm.zig").physOf(self.entries.ptr);
    }
};

/// Model specific feature switches. Mostly read-only from our point of view:
/// the guest gets a shadow copy, nothing here is written to real hardware.
pub const IA32_MISC_ENABLE = packed struct(u64) {
    /// Fast-strings (REP MOVS/STOS) enable.
    fast_strings: u1,
    _rsvd1: u2 = 0,
    /// Automatic thermal control circuit enable.
    automatic_thermal_control: u1,
    _rsvd2: u3 = 0,
    /// Performance monitoring is available. (read-only)
    perfmon_available: u1,
    _rsvd3: u3 = 0,
    /// Branch trace storage is *not* available. (read-only)
    bts_unavailable: u1,
    /// Precise event based sampling is *not* available. (read-only)
    pebs_unavailable: u1,
    _rsvd4: u3 = 0,
    /// Enhanced Intel SpeedStep technology enable.
    enhanced_speedstep: u1,
    _rsvd5: u1 = 0,
    /// MONITOR/MWAIT enable. Mirrored by CPUID.01H:ECX[3].
    enable_monitor_fsm: u1,
    _rsvd6: u3 = 0,
    /// Report only leaves up to 2 from CPUID's basic leaves.
    limit_cpuid_maxval: u1,
    /// xTPR messages disable.
    xtpr_message_disable: u1,
    _rsvd7: u10 = 0,
    /// Execute disable bit (`EFER.NXE`) unavailable.
    xd_bit_disable: u1,
    _rsvd8: u29 = 0,
};

pub const IA32_FEATURE_CONTROL = packed struct(u64) {
    /// Once set, the register is read-only until power cycle.
    lock: u1,
    /// Enables VMXON in SMX operation.
    enable_smx: u1,
    /// Enables VMXON outside SMX operation (Standard VT-x).
    enable_vmxon: u1,
    _rsvd1: u5,
    /// Bits 8-14: SENTER local function parameter control options.
    senter_parameter_controls: u7,
    /// SENTER global enable bit.
    senter_global_enable: u1,
    _rsvd2: u1,
    /// SGX Launch Control Enable.
    sgx_launch_control: u1,
    _rsvd3: u2,
    /// Local Machine Check Exception (LMCE) Enable.
    lmce_on: u1,
    _rsvd4: u43,
};

/// IA32_EFER MSR.
pub const Efer = packed struct(u64) {
    /// System call extensions.
    sce: bool,
    _rsvd1: u7 = 0,
    /// Long mode enable.
    lme: bool,
    ignored: bool,
    /// Long mode active.
    lma: bool,
    /// No execute enable.
    nxe: bool,
    /// Secure virtual machine enable.
    svme: bool,
    /// Long mode segment limit enable.
    lmsle: bool,
    /// Fast FXSAVE/FXRSTOR.
    ffxsr: bool,
    /// Translation cache extension.
    tce: bool,
    _rsvd2: u48 = 0,
};

/// Reports which EPT and VPID capabilities the processor supports.
/// Only meaningful when the secondary controls allow EPT or VPID.
pub const IA32_VMX_EPT_VPID_CAP = packed struct(u64) {
    execute_only: u1,
    _rsvd1: u5,
    page_walk_length_4: u1,
    page_walk_length_5: u1,
    /// EPT paging structures may be Uncacheable (EPTP memory type 0).
    memory_type_uc: u1,
    _rsvd2: u5,
    memory_type_wb: u1,
    _rsvd3: u1,
    /// EPT PDEs may map a 2MB page (page_size bit set).
    pages_2mb: u1,
    /// EPT PDPTEs may map a 1GB page (page_size bit set).
    pages_1gb: u1,
    _rsvd4: u2,
    /// The INVEPT instruction is supported.
    invept: u1,
    dirty_access_flags: u1,
    /// Advanced VM-exit information is reported for EPT violations.
    advanced_ept_violation_info: u1,
    /// Supervisor shadow-stack control is supported.
    supervisor_shadow_stack: u1,
    _rsvd5: u1,
    /// INVEPT type 1 (single-context) is supported.
    invept_single_context: u1,
    /// INVEPT type 2 (all-context) is supported.
    invept_all_context: u1,
    _rsvd6: u5,
    /// The INVVPID instruction is supported.
    invvpid: u1,
    _rsvd7: u7,
    /// INVVPID type 0 (individual-address) is supported.
    invvpid_individual_addr: u1,
    /// INVVPID type 1 (single-context) is supported.
    invvpid_single_context: u1,
    /// INVVPID type 2 (all-context) is supported.
    invvpid_all_context: u1,
    /// INVVPID type 3 (single-context-retaining-globals) is supported.
    invvpid_single_context_retaining_globals: u1,
    _rsvd8: u4,
    /// Maximum HLAT prefix size, in paging-structure entries.
    max_hlat_prefix_size: u6,
    _rsvd9: u10,
};

pub const IA32_APIC_BASE = packed struct(u64) {
    _rsvd0: u8 = 0,
    /// bootstrap processor
    bsp: bool,
    _rsvd1: u1 = 0,
    /// EXTD
    x2apic_enable: bool,
    /// EN
    apic_global_enable: bool,
    /// APIC base address >> 12; width = MAXPHYADDR-12, upper bits reserved
    base_page: u24,
    _rsvd2: u28 = 0,
};

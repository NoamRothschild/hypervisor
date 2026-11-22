//! A fake gateway at 10.0.2.2 that answers ARP requests and pings, to test RX
//! before there is a switch and a NIC to deliver real frames.
//!
//! every check and read goes to the request in `in`, which is never written.
//! the reply is only written, into `out`, so the order of the writes doesn't matter
const std = @import("std");
const VMState = @import("../vmx.zig").VMState;
const eth = @import("ethernet.zig");
const dhcp = @import("ether/dhcp.zig");
const Frame = eth.Frame;
const Mac = eth.Mac;
const Ip = eth.Ip;

/// FIXME: will be a dynamically allocated hashmap in the future
pub var net_group: [256]?*VMState = @splat(null);

const gw_mac: Mac = .{ 0x52, 0x55, 0x0a, 0x00, 0x02, 0x02 }; // what QEMU's slirp uses

fn gw_ip(vm: *const VMState) [4]u8 {
    var ip: [4]u8 = vm.ip;
    ip[ip.len - 1] = 254;
    return ip;
}

/// writes a reply to `in` into `out`. returns its length, or null if `in` is not for us
pub fn respond(vm: *VMState, in: []const u8, out: []u8) ?usize {
    if (in.len < eth.header_len or in.len > out.len) return null;
    const req: *const Frame = @ptrCast(in.ptr);

    const len = switch (req.ethertype.get()) {
        .arp => arpReply(vm, in, out),
        .ipv4 => ipv4: {
            if (!eth.fits(in, eth.Ipv4)) break :ipv4 null;
            const ip = &req.payload.ipv4;
            if (ip.headerLen() < @sizeOf(eth.Ipv4)) break :ipv4 null;

            // send to another guest in the same net group
            const octet4 = ip.dst[ip.dst.len - 1];
            if (octet4 != vm.ip[vm.ip.len - 1] and octet4 < 254) {
                const dst_vm = net_group[octet4] orelse return null;
                const req_mut: *Frame = @constCast(req);
                req_mut.dst = dst_vm.mac;
                std.log.info("forwarded pkt from .{d} to .{d}\n", .{ vm.ip[vm.ip.len - 1], octet4 });
                dst_vm.virtio_net.receive(dst_vm, in);
                return null;
            }

            break :ipv4 switch (ip.proto) {
                .icmp => echoReply(vm, in, out),
                .udp => if (eth.fitsL4(in, eth.Udp) and ip.l4().udp.isDhcp())
                    dhcpReply(vm, in, out)
                else
                    null,
                else => null,
            };
        },
        else => null,
    } orelse return null;

    // back to whoever sent it, from us
    const reply: *Frame = @ptrCast(out.ptr);
    reply.dst = req.src;
    reply.src = gw_mac;
    reply.ethertype = req.ethertype;
    return len;
}

/// answers "who has 10.0.2.2" with `gw_mac`
fn arpReply(vm: *VMState, in: []const u8, out: []u8) ?usize {
    if (!eth.fits(in, eth.Arp)) return null;
    const ask = &@as(*const Frame, @ptrCast(in.ptr)).payload.arp;
    if (ask.oper.get() != .request or !std.mem.eql(u8, &ask.tpa, &gw_ip(vm))) return null;

    const reply: *Frame = @ptrCast(out.ptr);
    reply.payload.arp = .{
        .htype = ask.htype,
        .ptype = ask.ptype,
        .hlen = ask.hlen,
        .plen = ask.plen,
        .oper = .of(.reply),
        .sha = gw_mac, // from us
        .spa = gw_ip(vm),
        .tha = ask.sha, // to the asker
        .tpa = ask.spa,
    };
    return eth.header_len + @sizeOf(eth.Arp);
}

/// turns an ICMP echo request to 10.0.2.2 into an echo reply.
fn echoReply(vm: *VMState, in: []const u8, out: []u8) ?usize {
    const ip = &@as(*const Frame, @ptrCast(in.ptr)).payload.ipv4;
    if (!std.mem.eql(u8, &ip.dst, &gw_ip(vm)) or !eth.fitsL4(in, eth.Icmp)) return null;

    // `in` may carry Ethernet padding after the IP packet
    const icmp_start = eth.header_len + ip.headerLen();
    const end = eth.header_len + @as(usize, ip.total_len.get());
    if (end > in.len or end < icmp_start + @sizeOf(eth.Icmp)) return null;
    if (ip.l4().icmp.type != .echo_request) return null;

    // the reply carries the request's IP options and ICMP payload back unchanged
    @memcpy(out[0..end], in[0..end]);
    const rep_ip = &@as(*Frame, @ptrCast(out.ptr)).payload.ipv4;
    rep_ip.src = ip.dst; // the IP checksum sums 16-bit words, swapping two keeps it valid
    rep_ip.dst = ip.src;

    const rep_icmp = &@constCast(rep_ip.l4()).icmp;
    rep_icmp.type = .echo_reply;
    rep_icmp.checksum.set(0);
    rep_icmp.checksum.set(eth.checksum(out[icmp_start..end]));
    return end;
}

fn dhcpReply(vm: *VMState, in: []const u8, out: []u8) ?usize {
    const req: *const Frame = @ptrCast(in.ptr);
    const req_ip = &req.payload.ipv4;
    const req_udp = &req_ip.l4().udp;

    const reply: *Frame = @ptrCast(out.ptr);
    const reply_ip: *eth.Ipv4 = @constCast(&reply.payload.ipv4);
    @memset(out, 0);
    reply_ip.ver_ihl = 0x45; // IPv4, 20 byte header
    const reply_udp: *eth.Udp = @constCast(&reply_ip.l4().udp);
    const reply_dhcp: *eth.Dhcp = @constCast(reply_udp.dhcp());

    std.log.info("DHCP MSG\n", .{});

    if (!(std.mem.eql(u8, &vm.mac, &req.src) and std.mem.eql(u8, &req.dst, &[6]u8{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff }) and
        std.mem.eql(u8, &req_ip.src, &[4]u8{ 0, 0, 0, 0 }) and std.mem.eql(u8, &req_ip.dst, &[4]u8{ 255, 255, 255, 255 }) and
        req_udp.src_port.get() == 68 and req_udp.dst_port.get() == 67)) return null;
    var req_opts: dhcp.Options = .of(in);

    std.log.info("DHCP MSG TO US\n", .{});

    const start = eth.header_len + req_ip.headerLen() + @sizeOf(eth.Udp) + @sizeOf(eth.Dhcp);
    var writer: dhcp.OptionWriter = .{
        .buf = out[start..],
    };

    reply.src = gw_mac;
    reply.dst = req.src;
    reply_ip.src = gw_ip(vm);
    reply_ip.dst = .{ 255, 255, 255, 255 };
    reply_udp.src_port = .of(67);
    reply_udp.dst_port = .of(68);

    reply_dhcp.yiaddr = vm.ip;
    reply_dhcp.op = .reply;
    reply_dhcp.htype = 1;
    reply_dhcp.hlen = 6;
    reply_dhcp.xid = req_udp.dhcp().xid;
    reply_dhcp.chaddr = req_udp.dhcp().chaddr;
    reply_dhcp.cookie = .of(dhcp.Dhcp.magic);

    switch (req_opts.msgType() orelse return null) {
        .discover => {
            std.log.info("DHCP MSG DISCOVER\n", .{});
            _ = writer.putInt(.msg_type, dhcp.MsgType, .offer);
        },
        .request => {
            std.log.info("DHCP MSG REQ\n", .{});
            reply_ip.dst = vm.ip;
            _ = writer.putInt(.msg_type, dhcp.MsgType, .ack);
            // NOTE: might also need to supply `.dns` Option with dns servers in this path
        },

        else => return null,
    }

    _ = writer.put(.server_id, &reply_ip.src);
    _ = writer.putInt(.lease_time, u32, 86400);
    _ = writer.put(.classless_static_route, &[_]u8{
        // the gateway itself is on-link (router 0.0.0.0)
        32,
        reply_ip.src[0],
        reply_ip.src[1],
        reply_ip.src[2],
        reply_ip.src[3],
        0,
        0,
        0,
        0,
        // default route (0 destination bytes) via the gateway
        0,
        reply_ip.src[0],
        reply_ip.src[1],
        reply_ip.src[2],
        reply_ip.src[3],
    });
    _ = writer.put(.subnet_mask, &[4]u8{ 255, 255, 255, 255 });

    const opts_len = writer.end();
    reply_udp.len = .of(@intCast(@sizeOf(eth.Udp) + @sizeOf(eth.Dhcp) + opts_len));
    reply_ip.total_len = .of(@intCast(@sizeOf(eth.Ipv4) + reply_udp.len.get()));
    reply_ip.ttl = 64;
    reply_ip.proto = .udp;

    reply_ip.checksum.set(eth.checksum(out[eth.header_len..][0..@sizeOf(eth.Ipv4)]));
    return start + opts_len;
}

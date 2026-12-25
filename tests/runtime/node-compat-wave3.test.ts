import { describe, expect, test } from 'bun:test';
import * as net from 'node:net';

describe('Node.js compatibility wave 3', () => {
  test('net.BlockList supports IPv4/IPv6 addresses, ranges, CIDR subnets, IPv4-mapped IPv6, and JSON serialization', () => {
    const bl = new net.BlockList();
    expect(net.BlockList.isBlockList(bl)).toBe(true);
    expect(net.BlockList.isBlockList({})).toBe(false);

    bl.addAddress('127.0.0.1');
    bl.addRange('10.0.0.1', '10.0.0.10');
    bl.addSubnet('192.168.1.42', 24);
    bl.addAddress('::1', 'ipv6');
    bl.addSubnet('2001:db8::', 32, 'ipv6');

    expect(bl.check('127.0.0.1')).toBe(true);
    expect(bl.check('127.0.0.2')).toBe(false);
    expect(bl.check('10.0.0.5')).toBe(true);
    expect(bl.check('10.0.0.11')).toBe(false);
    expect(bl.check('192.168.1.99')).toBe(true);
    expect(bl.check('192.168.2.1')).toBe(false);
    expect(bl.check('::1', 'ipv6')).toBe(true);
    expect(bl.check('::2', 'ipv6')).toBe(false);
    expect(bl.check('2001:db8:abcd::1', 'ipv6')).toBe(true);
    expect(bl.check('2001:db9::1', 'ipv6')).toBe(false);

    // IPv4-mapped IPv6 checks against IPv4 rules
    expect(bl.check('::ffff:127.0.0.1', 'ipv6')).toBe(true);
    expect(bl.check('::ffff:192.168.1.5', 'ipv6')).toBe(true);
    expect(bl.check('::ffff:192.168.2.5', 'ipv6')).toBe(false);

    // SocketAddress interop
    const sa = new net.SocketAddress({ address: '127.0.0.1', port: 80 });
    expect(net.SocketAddress.isSocketAddress(sa)).toBe(true);
    expect(bl.check(sa)).toBe(true);

    // Rules and JSON round-trip
    const rules = bl.rules;
    expect(rules).toContain('Address: IPv4 127.0.0.1');
    expect(rules).toContain('Range: IPv4 10.0.0.1-10.0.0.10');
    expect(rules).toContain('Subnet: IPv4 192.168.1.0/24');
    expect(rules).toContain('Address: IPv6 ::1');
    expect(rules).toContain('Subnet: IPv6 2001:db8::/32');

    const bl2 = new net.BlockList();
    bl2.fromJSON(bl.toJSON());
    expect(bl2.check('192.168.1.200')).toBe(true);
    expect(bl2.check('2001:db8::99', 'ipv6')).toBe(true);

    // Error codes
    expect(() => bl.addRange('10.0.0.10', '10.0.0.1')).toThrow();
    expect(() => bl.addSubnet('192.168.0.1', 33)).toThrow();
    expect(() => bl.addAddress('not-an-ip')).toThrow();
  });
});

//! V1 wire format: "VMSR", version byte, 24-byte nonce, 16-byte tag, ciphertext.
//! The key belongs in the credential vault. Only the envelope belongs on disk.
const std = @import("std");
const credentials = @import("credentials.zig");
const Allocator = std.mem.Allocator;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const Key = [Aead.key_length]u8;
const key_prefix = "vela:microsoft-refresh-key:v1:";
const header = "VMSR\x01";
const aad_prefix = "VelaLauncher/microsoft-refresh-token\x00" ++ header;
const tag_offset = header.len + Aead.nonce_length;
const ciphertext_offset = tag_offset + Aead.tag_length;

pub const EncodedKey = [key_prefix.len + 2 * Aead.key_length]u8;
pub const max_envelope_bytes = ciphertext_offset + credentials.max_secret_bytes;

/// On success the caller owns a printable vault secret and must wipe it after use.
pub fn generateKey(io: std.Io, out: *EncodedKey) credentials.Error!void {
    var key: Key = undefined;
    defer std.crypto.secureZero(u8, &key);
    try randomBytes(io, &key);
    @memcpy(out[0..key_prefix.len], key_prefix);
    var writer = std.Io.Writer.fixed(out[key_prefix.len..]);
    writer.printHex(&key, .lower) catch unreachable; // EncodedKey reserves two bytes per key byte.
}

fn randomBytes(io: std.Io, out: []u8) credentials.Error!void {
    io.randomSecure(out) catch return error.StorageFailure;
}

fn decodeKey(encoded: []const u8, out: *Key) credentials.Error!void {
    if (encoded.len != @sizeOf(EncodedKey) or !std.mem.startsWith(u8, encoded, key_prefix)) return error.InvalidSecret;
    _ = std.fmt.hexToBytes(out, encoded[key_prefix.len..]) catch return error.InvalidSecret;
}

fn associatedData(reference: []const u8) credentials.Error![aad_prefix.len + @sizeOf(credentials.Reference)]u8 {
    if (!credentials.validateReference(reference)) return error.InvalidReference;
    return aad_prefix.* ++ reference[0..@sizeOf(credentials.Reference)].*;
}

/// Borrows the key and plaintext. The caller frees the returned ciphertext with allocator.free.
pub fn seal(allocator: Allocator, io: std.Io, reference: []const u8, encoded_key: []const u8, token: []const u8) credentials.Error![]u8 {
    const ad = try associatedData(reference);
    if (token.len == 0) return error.InvalidSecret;
    if (token.len > credentials.max_secret_bytes) return error.TooLarge;
    var key: Key = undefined;
    defer std.crypto.secureZero(u8, &key);
    try decodeKey(encoded_key, &key);

    const envelope = try allocator.alloc(u8, ciphertext_offset + token.len);
    errdefer allocator.free(envelope);
    @memcpy(envelope[0..header.len], header);
    const nonce = envelope[header.len..tag_offset];
    try randomBytes(io, nonce);
    Aead.encrypt(envelope[ciphertext_offset..], envelope[tag_offset..ciphertext_offset], token, &ad, nonce.*, key);
    return envelope;
}

/// Returns authenticated plaintext owned by the caller. Secret.deinit wipes it before freeing.
pub fn open(allocator: Allocator, reference: []const u8, encoded_key: []const u8, envelope: []const u8) credentials.Error!credentials.Secret {
    const ad = try associatedData(reference);
    if (envelope.len > max_envelope_bytes) return error.TooLarge;
    if (envelope.len <= ciphertext_offset or !std.mem.startsWith(u8, envelope, header)) return error.InvalidSecret;
    var key: Key = undefined;
    defer std.crypto.secureZero(u8, &key);
    try decodeKey(encoded_key, &key);

    const ciphertext = envelope[ciphertext_offset..];
    const tag = envelope[tag_offset..ciphertext_offset].*;
    const nonce = envelope[header.len..tag_offset].*;
    var token: credentials.Secret = .{ .allocator = allocator, .bytes = try allocator.alloc(u8, ciphertext.len) };
    errdefer token.deinit();
    Aead.decrypt(token.bytes, ciphertext, tag, &ad, nonce, key) catch return error.InvalidSecret;
    return token;
}

const testing = std.testing;
const test_reference = "0123456789abcdef0123456789abcdef";
const test_key = "vela:microsoft-refresh-key:v1:000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f";

test "Microsoft envelope generates printable independent vault keys and fresh nonces" {
    var first_key: EncodedKey = undefined;
    defer std.crypto.secureZero(u8, &first_key);
    try generateKey(testing.io, &first_key);
    var second_key: EncodedKey = undefined;
    defer std.crypto.secureZero(u8, &second_key);
    try generateKey(testing.io, &second_key);
    try testing.expect(!std.mem.eql(u8, &first_key, &second_key));
    try testing.expect(std.mem.startsWith(u8, &first_key, key_prefix));
    for (first_key[key_prefix.len..]) |c| try testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));

    const token = "refresh-token-fixture";
    const first = try seal(testing.allocator, testing.io, test_reference, &first_key, token);
    defer testing.allocator.free(first);
    const second = try seal(testing.allocator, testing.io, test_reference, &first_key, token);
    defer testing.allocator.free(second);
    try testing.expect(!std.mem.eql(u8, first[header.len..tag_offset], second[header.len..tag_offset]));
    var opened = try open(testing.allocator, test_reference, &first_key, first);
    defer opened.deinit();
    try testing.expectEqualStrings(token, opened.bytes);
    try testing.expectError(error.InvalidSecret, open(testing.allocator, test_reference, &second_key, first));
}

test "Microsoft envelope authenticates the reference and all wire bytes" {
    const envelope = try seal(testing.allocator, testing.io, test_reference, test_key, "refresh-token-fixture");
    defer testing.allocator.free(envelope);
    try testing.expectError(error.InvalidSecret, open(testing.allocator, "1123456789abcdef0123456789abcdef", test_key, envelope));
    for (envelope) |*byte| {
        byte.* ^= 1;
        try testing.expectError(error.InvalidSecret, open(testing.allocator, test_reference, test_key, envelope));
        byte.* ^= 1;
    }
    for (0..envelope.len) |len| try testing.expectError(error.InvalidSecret, open(testing.allocator, test_reference, test_key, envelope[0..len]));
}

test "Microsoft envelope rejects legacy tokens and malformed vault keys" {
    const invalid_keys = [_][]const u8{
        "refresh-token-fixture",
        test_key[key_prefix.len..],
        "x" ++ test_key[1..],
        test_key[0 .. test_key.len - 1],
        test_key ++ "0",
        test_key[0 .. test_key.len - 1] ++ "!",
    };
    for (invalid_keys) |invalid| {
        try testing.expectError(error.InvalidSecret, seal(testing.allocator, testing.io, test_reference, invalid, "token"));
    }
    try testing.expectError(error.InvalidReference, seal(testing.allocator, testing.io, "", test_key, "token"));
    try testing.expectError(error.InvalidReference, open(testing.allocator, "", test_key, ""));
}

test "Microsoft envelope bounds plaintext and ciphertext before allocation" {
    const maximum: [credentials.max_secret_bytes]u8 = @splat('x');
    const envelope = try seal(testing.allocator, testing.io, test_reference, test_key, &maximum);
    defer testing.allocator.free(envelope);
    try testing.expectEqual(max_envelope_bytes, envelope.len);
    var token = try open(testing.allocator, test_reference, test_key, envelope);
    defer token.deinit();
    try testing.expectEqualSlices(u8, &maximum, token.bytes);

    const oversized: [max_envelope_bytes + 1]u8 = @splat('x');
    try testing.expectError(error.TooLarge, open(testing.failing_allocator, test_reference, test_key, &oversized));
    try testing.expectError(error.TooLarge, seal(testing.failing_allocator, testing.io, test_reference, test_key, oversized[0 .. maximum.len + 1]));
    try testing.expectError(error.InvalidSecret, seal(testing.failing_allocator, testing.io, test_reference, test_key, ""));
}

test "Microsoft envelope fails closed when entropy is unavailable" {
    var encoded: EncodedKey = @splat(0);
    try testing.expectError(error.StorageFailure, generateKey(std.Io.failing, &encoded));
    try testing.expectEqual(@as(EncodedKey, @splat(0)), encoded);
    try testing.expectError(error.StorageFailure, seal(testing.allocator, std.Io.failing, test_reference, test_key, "token"));
}

test "Microsoft envelope v1 opens a libsodium fixture and wipes decrypted storage" {
    // Independent XChaCha20-Poly1305-IETF vector with key bytes 0..31 and nonce bytes 0..23.
    const hex = "564d535201" ++ "000102030405060708090a0b0c0d0e0f1011121314151617" ++
        "aa3e79688b994a97018f4c6f02af85c7" ++ "eca7690df5a1e583472b4daba57fce8133335dd798";
    var envelope: [hex.len / 2]u8 = undefined;
    _ = try std.fmt.hexToBytes(&envelope, hex);
    const expected = "refresh-token-fixture";
    var scratch: [expected.len]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&scratch);
    {
        var token = try open(fixed.allocator(), test_reference, test_key, &envelope);
        defer token.deinit();
        try testing.expectEqualStrings(expected, token.bytes);
    }
    try testing.expect(std.mem.allEqual(u8, &scratch, 0));

    @memset(&scratch, 0xa5);
    envelope[tag_offset] ^= 1;
    try testing.expectError(error.InvalidSecret, open(fixed.allocator(), test_reference, test_key, &envelope));
    try testing.expect(std.mem.allEqual(u8, &scratch, 0));
}

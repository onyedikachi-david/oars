const std = @import("std");
const native_sdk = @import("native_sdk");

const mbedtls_sources = [_][]const u8{
    // src_crypto (library/CMakeLists.txt)
    "aes.c",                        "aesni.c",              "aesce.c",                       "aria.c",                "asn1parse.c",                            "asn1write.c",
    "base64.c",                     "bignum.c",             "bignum_core.c",                 "bignum_mod.c",          "bignum_mod_raw.c",                       "block_cipher.c",
    "camellia.c",                   "ccm.c",                "chacha20.c",                    "chachapoly.c",          "cipher.c",                               "cipher_wrap.c",
    "constant_time.c",              "cmac.c",               "ctr_drbg.c",                    "des.c",                 "dhm.c",                                  "ecdh.c",
    "ecdsa.c",                      "ecjpake.c",            "ecp.c",                         "ecp_curves.c",          "ecp_curves_new.c",                       "entropy.c",
    "entropy_poll.c",               "error.c",              "gcm.c",                         "hkdf.c",                "hmac_drbg.c",                            "lmots.c",
    "lms.c",                        "md.c",                 "md5.c",                         "memory_buffer_alloc.c", "nist_kw.c",                              "oid.c",
    "padlock.c",                    "pem.c",                "pk.c",                          "pk_ecc.c",              "pk_wrap.c",                              "pkcs12.c",
    "pkcs5.c",                      "pkparse.c",            "pkwrite.c",                     "platform.c",            "platform_util.c",                        "poly1305.c",
    "psa_crypto.c",                 "psa_crypto_aead.c",    "psa_crypto_cipher.c",           "psa_crypto_client.c",   "psa_crypto_driver_wrappers_no_static.c", "psa_crypto_ecp.c",
    "psa_crypto_ffdh.c",            "psa_crypto_hash.c",    "psa_crypto_mac.c",              "psa_crypto_pake.c",     "psa_crypto_rsa.c",                       "psa_crypto_se.c",
    "psa_crypto_slot_management.c", "psa_crypto_storage.c", "psa_its_file.c",                "psa_util.c",            "ripemd160.c",                            "rsa.c",
    "rsa_alt_helpers.c",            "sha1.c",               "sha256.c",                      "sha512.c",              "sha3.c",                                 "threading.c",
    "timing.c",                     "version.c",            "version_features.c",
    // src_x509
               "pkcs7.c",               "x509.c",                                 "x509_create.c",
    "x509_crl.c",                   "x509_crt.c",           "x509_csr.c",                    "x509write.c",           "x509write_crt.c",                        "x509write_csr.c",
    // src_tls
    "debug.c",                      "mps_reader.c",         "mps_trace.c",                   "net_sockets.c",         "ssl_cache.c",                            "ssl_ciphersuites.c",
    "ssl_client.c",                 "ssl_cookie.c",         "ssl_debug_helpers_generated.c", "ssl_msg.c",             "ssl_ticket.c",                           "ssl_tls.c",
    "ssl_tls12_client.c",           "ssl_tls12_server.c",   "ssl_tls13_keys.c",              "ssl_tls13_server.c",    "ssl_tls13_client.c",                     "ssl_tls13_generic.c",
};

const libssh2_sources = [_][]const u8{
    // src/Makefile.inc CSOURCES, plus the mbedTLS crypto backend
    "agent.c",               "bcrypt_pbkdf.c", "channel.c",   "comp.c",      "chacha.c",
    "cipher-chachapoly.c",   "crypt.c",        "crypto.c",    "global.c",    "hostkey.c",
    "keepalive.c",           "kex.c",          "knownhost.c", "mac.c",       "mbedtls.c",
    "misc.c",                "packet.c",       "pem.c",       "poly1305.c",  "publickey.c",
    "scp.c",                 "session.c",      "sftp.c",      "transport.c", "userauth.c",
    "userauth_kbd_packet.c", "version.c",
};

fn iosSdkPath(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (target.result.os.tag != .ios) return null;
    if (b.sysroot) |sdk| return sdk;
    const sdk_name = if (target.result.abi == .simulator) "iphonesimulator" else "iphoneos";
    const result = std.process.run(b.allocator, b.graph.io, .{
        .argv = &.{ "xcrun", "--sdk", sdk_name, "--show-sdk-path" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    }) catch return null;
    defer b.allocator.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        b.allocator.free(result.stdout);
        return null;
    }
    return std.mem.trimEnd(u8, result.stdout, "\r\n");
}

/// The one version source for the native app. Release automation updates it, and
/// the packager reads the same field.
fn appVersion(b: *std.Build) []const u8 {
    const source = b.build_root.handle.readFileAlloc(b.graph.io, "app.json", b.allocator, .limited(1024 * 1024)) catch
        @panic("cannot read app.json");
    const Manifest = struct { version: []const u8 };
    const manifest = std.json.parseFromSliceLeaky(Manifest, b.allocator, source, .{ .ignore_unknown_fields = true }) catch
        @panic("app.json needs a version");
    return manifest.version;
}

fn versionOptions(b: *std.Build) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", appVersion(b));
    return options.createModule();
}

fn coreModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const c_flags = [_][]const u8{ "-w", "-fno-sanitize=undefined" };
    const mod = b.createModule(.{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = if (target.result.abi.isAndroid()) true else null,
    });
    mod.addImport("build_options", versionOptions(b));
    mod.link_libc = true;
    mod.addIncludePath(b.path("../../src/c"));
    mod.addIncludePath(b.path("../../third_party/libssh2/include"));
    mod.addIncludePath(b.path("../../third_party/libssh2/src"));
    mod.addIncludePath(b.path("../../third_party/mbedtls/include"));
    if (iosSdkPath(b, target)) |sdk| {
        mod.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/include" }) });
    }
    if (target.result.os.tag == .windows) {
        mod.linkSystemLibrary("ws2_32", .{});
        mod.linkSystemLibrary("bcrypt", .{});
        mod.addCMacro("_WIN32", "1");
    }
    mod.addCMacro("LIBSSH2_MBEDTLS", "1");
    // Ed25519 host keys, verified by ed25519Verify in src/core/ssh.zig.
    mod.addCMacro("OARS_ED25519_HOSTKEY", "1");
    mod.addCMacro("HAVE_CONFIG_H", "1");
    mod.addCSourceFiles(.{
        .root = b.path("../../third_party/mbedtls/library"),
        .files = &mbedtls_sources,
        .flags = &c_flags,
    });
    mod.addCSourceFiles(.{
        .root = b.path("../../third_party/libssh2/src"),
        .files = &libssh2_sources,
        .flags = &c_flags,
    });
    return mod;
}

fn makeMobileImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) []const native_sdk.MobileImport {
    const imports = b.allocator.alloc(native_sdk.MobileImport, 1) catch @panic("OOM");
    imports[0] = .{ .name = "oars_core", .module = coreModule(b, target, optimize) };
    return imports;
}

pub fn build(b: *std.Build) void {
    const dep = b.dependency("native_sdk", .{});
    const artifacts = native_sdk.addAppArtifacts(b, dep, .{
        .name = "oars-native",
        .manifest = "app.json",
        .terminal_sessions = true,
        .mobile_main = "src/app.zig",
        .mobile_imports_fn = makeMobileImports,
    });

    // The app opts into real terminal sessions (ghostty), so its test build
    // is the one place the SDK's terminal-session store suite runs enabled
    // instead of skipping on the stub.
    const sdk_mod = artifacts.tests.root_module.import_table.get("native_sdk").?;
    const session_tests = b.addTest(.{
        .filters = &.{"terminal_session_tests"},
        .root_module = b.createModule(.{
            .root_source_file = dep.path("src/terminal_session_tests_root.zig"),
            .target = sdk_mod.resolved_target,
            .optimize = sdk_mod.optimize orelse .Debug,
        }),
    });
    var imports = sdk_mod.import_table.iterator();
    while (imports.next()) |entry| {
        session_tests.root_module.addImport(entry.key_ptr.*, entry.value_ptr.*);
    }
    const session_run = b.addRunArtifact(session_tests);
    const session_step = b.step("test-terminal-session-store", "Run the terminal-session store suite with ghostty enabled");
    session_step.dependOn(&session_run.step);
    // The updater is a separate module, so the app tests do not reach its tests.
    const updater_mod = b.createModule(.{
        .root_source_file = b.path("src/core/updater.zig"),
        .target = sdk_mod.resolved_target,
        .optimize = sdk_mod.optimize orelse .Debug,
        .link_libc = true,
    });
    updater_mod.addImport("build_options", versionOptions(b));
    const updater_run = b.addRunArtifact(b.addTest(.{ .root_module = updater_mod }));
    b.step("test-updater", "Run the updater tests").dependOn(&updater_run.step);
    if (b.top_level_steps.get("test")) |test_step| {
        test_step.step.dependOn(&updater_run.step);
        test_step.step.dependOn(&session_run.step);
    }
}

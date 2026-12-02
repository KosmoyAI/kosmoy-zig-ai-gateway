// `kosmoy-gateway-security` module facade.
//
// Gateway JWT verification and downstream request authentication. Control-plane
// authentication and encryption-at-rest belong to the Python backend.
const std = @import("std");

pub const jwt = @import("jwt.zig");
pub const auth = @import("auth.zig");

pub const Authenticator = auth.Authenticator;
pub const CredentialHeaders = auth.CredentialHeaders;
pub const Service = jwt.Service;

test {
    _ = @import("jwt.zig");
    _ = @import("auth.zig");
}

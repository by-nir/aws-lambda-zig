const hdl = @import("runtime/handle.zig");
pub const Stream = hdl.Stream;
pub const Options = hdl.Options;
pub const Context = hdl.Context;
pub const ResponseWriter = hdl.ResponseWriter;
pub const handle = hdl.handleSync;
pub const handleAsync = hdl.handleAsync;
pub const handleWriter = hdl.handleWriter;
pub const handleStream = hdl.handleStreaming;

// Events
pub const url = @import("event/url.zig");

// Utils
pub const KeyVal = @import("utils/KeyVal.zig");
pub const log = @import("utils/log.zig").handler;

test {
    _ = @import("utils/KeyVal.zig");
    _ = @import("utils/json.zig");
    _ = @import("utils/Http.zig");

    _ = @import("runtime/api.zig");
    _ = @import("runtime/api-metadata.zig");
    _ = @import("runtime/context.zig");
    _ = @import("runtime/serve.zig");
    _ = @import("runtime/shutdown.zig");
    _ = @import("runtime/handle.zig");

    _ = @import("event/url.zig");

    _ = @import("debug/Tester.zig");
    _ = @import("debug/runtime_test.zig");
}

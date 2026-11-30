//! The C ABI between an in-process SPA plugin and its host: handle factories,
//! the log and loop support interfaces, and the device interface. Declared
//! explicitly; tests compare them with the installed SPA headers.
// Plugins log printf-style with a C va_list, which only the C library formats.
// It goes with the in-process plugins.
pub extern fn vsnprintf(buffer: [*]u8, size: usize, format: [*:0]const u8, arguments: ?*anyopaque) c_int;
pub const spa_dict_item = extern struct { key: [*:0]const u8, value: ?[*:0]const u8 };
pub const spa_dict = extern struct { flags: u32, n_items: u32, items: ?[*]const spa_dict_item };
pub const spa_support = extern struct { type: [*:0]const u8, data: ?*anyopaque };
pub const spa_callbacks = extern struct { funcs: ?*const anyopaque, data: ?*anyopaque };
pub const spa_interface = extern struct { type: [*:0]const u8, version: u32, cb: spa_callbacks };
pub const spa_list = extern struct { next: ?*spa_list, prev: ?*spa_list };
pub const spa_hook = extern struct {
    link: spa_list,
    cb: spa_callbacks,
    removed: ?*const fn (*spa_hook) callconv(.c) void,
    priv: ?*anyopaque,
};
pub const spa_pod = extern struct { size: u32, type: u32 };

pub const spa_handle = extern struct {
    version: u32,
    get_interface: ?*const fn (*spa_handle, [*:0]const u8, *?*anyopaque) callconv(.c) c_int,
    clear: ?*const fn (*spa_handle) callconv(.c) c_int,
};
pub const spa_interface_info = extern struct { type: [*:0]const u8 };
pub const spa_handle_factory = extern struct {
    version: u32,
    name: [*:0]const u8,
    info: ?*const spa_dict,
    get_size: ?*const fn (*const spa_handle_factory, ?*const spa_dict) callconv(.c) usize,
    init: ?*const fn (*const spa_handle_factory, *spa_handle, ?*const spa_dict, ?[*]const spa_support, u32) callconv(.c) c_int,
    enum_interface_info: ?*const fn (*const spa_handle_factory, *?*const spa_interface_info, *u32) callconv(.c) c_int,
};
pub const spa_handle_factory_enum_func_t = ?*const fn (*?*const spa_handle_factory, *u32) callconv(.c) c_int;

pub const SPA_LOG_LEVEL_ERROR = 1;
pub const SPA_LOG_LEVEL_WARN = 2;
pub const SPA_LOG_LEVEL_INFO = 3;
pub const SPA_LOG_LEVEL_DEBUG = 4;
pub const spa_log = extern struct { iface: spa_interface, level: c_uint };
pub const spa_log_topic = extern struct { version: u32, topic: [*:0]const u8, level: c_uint, has_custom_level: bool };
/// On x86_64 a va_list argument is passed as a pointer to its register save area.
pub const spa_log_methods = extern struct {
    version: u32,
    log: ?*const fn (?*anyopaque, c_uint, ?[*:0]const u8, c_int, ?[*:0]const u8, [*:0]const u8, ...) callconv(.c) void,
    logv: ?*const fn (?*anyopaque, c_uint, ?[*:0]const u8, c_int, ?[*:0]const u8, [*:0]const u8, ?*anyopaque) callconv(.c) void,
    logt: ?*const fn (?*anyopaque, c_uint, ?*const spa_log_topic, ?[*:0]const u8, c_int, ?[*:0]const u8, [*:0]const u8, ...) callconv(.c) void,
    logtv: ?*const fn (?*anyopaque, c_uint, ?*const spa_log_topic, ?[*:0]const u8, c_int, ?[*:0]const u8, [*:0]const u8, ?*anyopaque) callconv(.c) void,
    topic_init: ?*const fn (?*anyopaque, *spa_log_topic) callconv(.c) void,
};

pub const spa_loop = extern struct { iface: spa_interface };
pub const spa_source = extern struct {
    loop: ?*spa_loop,
    func: ?*const fn (*spa_source) callconv(.c) void,
    data: ?*anyopaque,
    fd: c_int,
    mask: u32,
    rmask: u32,
    priv: ?*anyopaque,
};
pub const spa_invoke_func_t = ?*const fn (?*spa_loop, bool, u32, ?*const anyopaque, usize, ?*anyopaque) callconv(.c) c_int;
pub const spa_loop_methods = extern struct {
    version: u32,
    add_source: ?*const fn (?*anyopaque, *spa_source) callconv(.c) c_int,
    update_source: ?*const fn (?*anyopaque, *spa_source) callconv(.c) c_int,
    remove_source: ?*const fn (?*anyopaque, *spa_source) callconv(.c) c_int,
    invoke: ?*const fn (?*anyopaque, spa_invoke_func_t, u32, ?*const anyopaque, usize, bool, ?*anyopaque) callconv(.c) c_int,
    locked: ?*const fn (?*anyopaque, spa_invoke_func_t, u32, ?*const anyopaque, usize, ?*anyopaque) callconv(.c) c_int,
};

pub const spa_param_info = extern struct { id: u32, flags: u32, user: u32, seq: i32, padding: [4]u32 };
pub const spa_device = extern struct { iface: spa_interface };
pub const spa_device_info = extern struct {
    version: u32,
    change_mask: u64,
    flags: u64,
    props: ?*const spa_dict,
    params: ?[*]spa_param_info,
    n_params: u32,
};
pub const spa_device_object_info = extern struct {
    version: u32,
    type: [*:0]const u8,
    factory_name: ?[*:0]const u8,
    change_mask: u64,
    flags: u64,
    props: ?*const spa_dict,
};
pub const spa_result_device_params = extern struct { id: u32, index: u32, next: u32, param: ?*spa_pod };
pub const spa_device_events = extern struct {
    version: u32,
    info: ?*const fn (?*anyopaque, *const spa_device_info) callconv(.c) void,
    result: ?*const fn (?*anyopaque, c_int, c_int, u32, ?*const anyopaque) callconv(.c) void,
    event: ?*const fn (?*anyopaque, *const spa_pod) callconv(.c) void,
    object_info: ?*const fn (?*anyopaque, u32, ?*const spa_device_object_info) callconv(.c) void,
};
pub const spa_device_methods = extern struct {
    version: u32,
    add_listener: ?*const fn (?*anyopaque, *spa_hook, *const spa_device_events, ?*anyopaque) callconv(.c) c_int,
    sync: ?*const fn (?*anyopaque, c_int) callconv(.c) c_int,
    enum_params: ?*const fn (?*anyopaque, c_int, u32, u32, u32, ?*const spa_pod) callconv(.c) c_int,
    set_param: ?*const fn (?*anyopaque, u32, u32, ?*const spa_pod) callconv(.c) c_int,
};
pub const SPA_VERSION_HANDLE_FACTORY = 1;
pub const SPA_VERSION_LOG = 0;
pub const SPA_VERSION_LOG_METHODS = 1;
pub const SPA_VERSION_LOOP = 0;
pub const SPA_VERSION_LOOP_METHODS = 0;
pub const SPA_VERSION_DEVICE = 0;
pub const SPA_VERSION_DEVICE_EVENTS = 0;
pub const SPA_DEVICE_CHANGE_MASK_FLAGS = 1 << 0;
pub const SPA_DEVICE_CHANGE_MASK_PROPS = 1 << 1;
pub const SPA_DEVICE_CHANGE_MASK_PARAMS = 1 << 2;
pub const SPA_RESULT_TYPE_DEVICE_PARAMS = 1;
pub const SPA_TYPE_EVENT_Device = 0x20001;
pub const SPA_DEVICE_EVENT_ObjectConfig = 0;
pub const SPA_EVENT_DEVICE_Object = 1;
pub const SPA_EVENT_DEVICE_Props = 2;

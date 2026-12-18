use std::ffi::{CStr, c_void};
use std::io;
use std::net::SocketAddr;
use std::os::fd::AsRawFd;
use std::sync::{Arc, LazyLock, Once};

use mahoro_dns::{SystemDnsProvider, set_system_dns_provider};
use mahoro_net::dialer::set_socket_protector;
use mahoro_outbound::tailscale_network::{InterfaceAddr, set_tailscale_network_provider};

use crate::dns::physical_servers;
use crate::network::DefaultNetwork;
use crate::tailscale::{Hub, Platform, physical_addresses};

// API 26 network/netmanager/net_connection_type.h。回调参数只作失效信号，不读取系统持有的属性。
#[repr(C)]
struct NetHandle {
    net_id: i32,
}

#[derive(Default)]
#[repr(C)]
struct NetCapabilities {
    up_kbps: u32,
    down_kbps: u32,
    caps: [i32; 32],
    caps_len: i32,
    bearers: [i32; 32],
    bearers_len: i32,
}

// Network Kit 写入整个 NetConn_ConnectionProperties，不能只声明到 dnsListSize。
type NetText = [u8; 256];

#[repr(C)]
struct NetAddr {
    family: u8,
    prefix_len: u8,
    port: u8,
    address: NetText,
}

#[repr(C)]
struct Route {
    iface: NetText,
    destination: NetAddr,
    gateway: NetAddr,
    has_gateway: i32,
    is_default: i32,
}

#[repr(C)]
struct HttpProxy {
    host: NetText,
    exclusions: [NetText; 256],
    exclusions_len: i32,
    port: u16,
}

#[repr(C)]
struct ConnectionProperties {
    iface: NetText,
    domain: NetText,
    tcp_buffers: NetText,
    mtu: u16,
    addresses: [NetAddr; 32],
    addresses_len: i32,
    dns: [NetAddr; 32],
    dns_len: i32,
    routes: [Route; 64],
    routes_len: i32,
    proxy: HttpProxy,
}

// API 26 的 arm64-v8a 与 x86_64 布局一致，升级 NDK 时用 Clang 的 record layout 复核。
const _: () = {
    assert!(size_of::<NetCapabilities>() == 272);
    assert!(size_of::<ConnectionProperties>() == 133336);
    assert!(align_of::<ConnectionProperties>() == 4);
    assert!(std::mem::offset_of!(ConnectionProperties, dns) == 9064);
    assert!(std::mem::offset_of!(ConnectionProperties, dns_len) == 17352);
};

#[repr(C)]
struct NetCallbacks {
    available: extern "C" fn(*mut NetHandle),
    capabilities: extern "C" fn(*mut NetHandle, *mut c_void),
    properties: extern "C" fn(*mut NetHandle, *mut c_void),
    lost: extern "C" fn(*mut NetHandle),
    unavailable: extern "C" fn(),
    block: extern "C" fn(*mut NetHandle, bool),
}

// SAFETY: 声明遵循 API 26 network/netmanager/net_connection.h，布局由上面的断言约束。
#[link(name = "net_connection")]
unsafe extern "C" {
    fn OH_NetConn_GetDefaultNet(handle: *mut NetHandle) -> i32;
    fn OH_NetConn_HasDefaultNet(available: *mut i32) -> i32;
    fn OH_NetConn_GetNetCapabilities(handle: *mut NetHandle, caps: *mut NetCapabilities) -> i32;
    fn OH_NetConn_UnregisterNetConnCallback(id: u32) -> i32;
    fn OH_NetConn_GetConnectionProperties(
        handle: *mut NetHandle,
        properties: *mut ConnectionProperties,
    ) -> i32;
    fn OH_NetConn_BindSocket(fd: i32, handle: *mut NetHandle) -> i32;
    fn OH_NetConn_RegisterDefaultNetConnCallback(callbacks: *mut NetCallbacks, id: *mut u32)
    -> i32;
}

static NETWORK: DefaultNetwork = DefaultNetwork::new();
static DNS: LazyLock<Arc<SystemDnsProvider>> =
    LazyLock::new(|| Arc::new(SystemDnsProvider::new(read_system_dns)));
static INSTALL: Once = Once::new();

fn invalidate() {
    NETWORK.invalidate();
    DNS.invalidate();
}

extern "C" fn changed(_: *mut NetHandle) {
    invalidate();
}

extern "C" fn properties_changed(_: *mut NetHandle, _: *mut c_void) {
    invalidate();
}

extern "C" fn unavailable() {
    invalidate();
}

extern "C" fn capabilities_changed(_: *mut NetHandle, _: *mut c_void) {}
extern "C" fn block_changed(_: *mut NetHandle, _: bool) {}

// Network Kit 要求全部回调非空，注册后随 VPN 宿主进程存活，不能借用某次核心启动的栈。
static mut CALLBACKS: NetCallbacks = NetCallbacks {
    available: changed,
    capabilities: capabilities_changed,
    properties: properties_changed,
    lost: changed,
    unavailable,
    block: block_changed,
};

fn network_error(api: &str, code: i32) -> io::Error {
    let kind = match code {
        201 | 2100208 => io::ErrorKind::PermissionDenied,
        _ => io::ErrorKind::Other,
    };
    io::Error::new(kind, format!("{api}: {code}"))
}

fn current_network() -> io::Result<i32> {
    let mut net = NetHandle { net_id: 0 };
    // SAFETY: 栈上提供完整的 NetConn_NetHandle，系统只在同步调用期间写入。
    let code = unsafe { OH_NetConn_GetDefaultNet(&mut net) };
    if code != 0 {
        return Err(network_error("OH_NetConn_GetDefaultNet", code));
    }
    Ok(net.net_id)
}

fn default_handle() -> io::Result<NetHandle> {
    let net_id = current_network()?;
    if net_id <= 0 {
        return Err(io::ErrorKind::NetworkUnreachable.into());
    }
    Ok(NetHandle { net_id })
}

fn properties(mut net: NetHandle) -> io::Result<Box<ConnectionProperties>> {
    // SAFETY: 结构只含整数与定长数组，全零有效。超过 128 KiB，直接在堆上分配。
    let mut link = unsafe { Box::<ConnectionProperties>::new_zeroed().assume_init() };
    // SAFETY: 同步写入完整的 API 26 结构，系统不保留入参和出参指针。
    let code = unsafe { OH_NetConn_GetConnectionProperties(&mut net, &mut *link) };
    if code != 0 {
        return Err(network_error("OH_NetConn_GetConnectionProperties", code));
    }
    Ok(link)
}

fn text(value: &NetText) -> Option<&str> {
    CStr::from_bytes_until_nul(value).ok()?.to_str().ok()
}

fn read_system_dns() -> io::Result<Vec<SocketAddr>> {
    let link = properties(default_handle()?)?;
    let addresses = link
        .dns
        .iter()
        .take(link.dns_len.max(0) as usize)
        .filter_map(|entry| text(&entry.address));
    Ok(physical_servers(addresses, || {
        let Ok(iface) = CStr::from_bytes_until_nul(&link.iface) else {
            return 0;
        };
        // SAFETY: iface 以 NUL 结束，调用期间由 link 持有。
        unsafe { libc::if_nametoindex(iface.as_ptr()) }
    }))
}

struct NetworkKit;

static TAILSCALE: LazyLock<Arc<Hub<NetworkKit>>> = LazyLock::new(|| Arc::new(Hub::new(NetworkKit)));

extern "C" fn link_changed(_: *mut NetHandle) {
    TAILSCALE.changed();
}

extern "C" fn link_properties_changed(_: *mut NetHandle, _: *mut c_void) {
    TAILSCALE.changed();
}

extern "C" fn link_unavailable() {
    TAILSCALE.changed();
}

// 仅在使用 Tailscale 时订阅。即使注销失败或系统延迟投递，回调表和入口仍有效。
static mut LINK_CALLBACKS: NetCallbacks = NetCallbacks {
    available: link_changed,
    capabilities: link_properties_changed,
    properties: link_properties_changed,
    lost: link_changed,
    unavailable: link_unavailable,
    block: block_changed,
};

fn read_link() -> io::Result<Vec<InterfaceAddr>> {
    let mut net = default_handle()?;
    let mut caps = NetCapabilities::default();
    // SAFETY: 两个结构都符合 API 26 的布局，指针仅用于本次同步调用。
    let code = unsafe { OH_NetConn_GetNetCapabilities(&mut net, &mut caps) };
    if code != 0 {
        return Err(network_error("OH_NetConn_GetNetCapabilities", code));
    }
    let bearers = caps
        .bearers
        .get(..caps.bearers_len as usize)
        .unwrap_or_default();
    if !crate::tailscale::physical_bearers(bearers) {
        return Ok(Vec::new());
    }
    let link = properties(net)?;
    let addresses = link
        .addresses
        .iter()
        .take(link.addresses_len.max(0) as usize)
        .filter_map(|entry| Some((text(&entry.address)?, entry.prefix_len)));
    Ok(physical_addresses(
        text(&link.iface).unwrap_or_default(),
        addresses,
    ))
}

impl Platform for NetworkKit {
    fn register(&self) -> io::Result<u32> {
        let mut id = 0;
        // SAFETY: Hub 串行管理注册，系统持有静态回调表；id 为同步出参。
        let code =
            unsafe { OH_NetConn_RegisterDefaultNetConnCallback(&raw mut LINK_CALLBACKS, &mut id) };
        match code {
            0 => Ok(id),
            _ => Err(network_error(
                "OH_NetConn_RegisterDefaultNetConnCallback",
                code,
            )),
        }
    }

    fn unregister(&self, id: u32) -> io::Result<()> {
        // SAFETY: 只用本次注册成功取得的系统回调编号，不传指针。
        match unsafe { OH_NetConn_UnregisterNetConnCallback(id) } {
            0 | 2101007 => Ok(()), // 已不存在也视为注销完成。
            code => Err(network_error("OH_NetConn_UnregisterNetConnCallback", code)),
        }
    }

    fn addresses(&self) -> io::Result<Vec<InterfaceAddr>> {
        read_link().or_else(|error| {
            if error.kind() == io::ErrorKind::PermissionDenied {
                return Err(error);
            }
            let mut available = 0;
            // SAFETY: 同步写入一个 int32_t，系统不会留存指针。
            let code = unsafe { OH_NetConn_HasDefaultNet(&mut available) };
            if code == 0 && available == 0 {
                Ok(Vec::new())
            } else {
                Err(error)
            }
        })
    }
}

/// VPN 宿主进程在首次预下载和构造 Tunnel 前调用。断开与热切换均不得撤掉保护。
pub fn install_network_hooks() {
    INSTALL.call_once(|| {
        // 先完成惰性初始化，注册时同步触发的系统回调只执行原子失效。
        set_system_dns_provider(Some(DNS.clone()));
        set_tailscale_network_provider(Some(Arc::new(|| Ok(TAILSCALE.network()))));
        let mut id = 0;
        // SAFETY: Once 保证回调表只交付一次，注册后 Rust 不再访问它；id 是同步出参。
        let watched =
            unsafe { OH_NetConn_RegisterDefaultNetConnCallback(&raw mut CALLBACKS, &mut id) } == 0;
        set_socket_protector(Some(Arc::new(move |fd| {
            NETWORK.protect(watched, current_network, |net_id| {
                let mut net = NetHandle { net_id };
                // SAFETY: 借用的 fd 在回调返回前有效，绑定不接管其所有权，也不保留句柄指针。
                let code = unsafe { OH_NetConn_BindSocket(fd.as_raw_fd(), &mut net) };
                if code != 0 {
                    return Err(network_error("OH_NetConn_BindSocket", code));
                }
                Ok(())
            })
        })));
    });
}

use std::ffi::{CStr, c_void};
use std::io;
use std::net::SocketAddr;
use std::os::fd::AsRawFd;
use std::sync::{Arc, LazyLock, Once};

use mahoro_dns::{SystemDnsProvider, set_system_dns_provider};
use mahoro_net::dialer::set_socket_protector;

use crate::dns::physical_servers;
use crate::network::DefaultNetwork;

// API 26 network/netmanager/net_connection_type.h。回调参数只作失效信号，不读取系统持有的属性。
#[repr(C)]
struct NetHandle {
    net_id: i32,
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

#[link(name = "net_connection")]
unsafe extern "C" {
    fn OH_NetConn_GetDefaultNet(handle: *mut NetHandle) -> i32;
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

fn current_network() -> io::Result<i32> {
    let mut net = NetHandle { net_id: 0 };
    // SAFETY: 栈上提供完整的 NetConn_NetHandle，系统只在同步调用期间写入。
    let code = unsafe { OH_NetConn_GetDefaultNet(&mut net) };
    if code != 0 {
        return Err(io::Error::other(format!(
            "OH_NetConn_GetDefaultNet: {code}"
        )));
    }
    Ok(net.net_id)
}

fn read_system_dns() -> io::Result<Vec<SocketAddr>> {
    let mut net = NetHandle {
        net_id: current_network()?,
    };
    if net.net_id <= 0 {
        return Err(io::ErrorKind::NetworkUnreachable.into());
    }
    // SAFETY: 结构只含整数与定长数组，全零有效。超过 128 KiB，直接在堆上分配。
    let mut link = unsafe { Box::<ConnectionProperties>::new_zeroed().assume_init() };
    // SAFETY: 同步写入完整的 API 26 结构，系统不保留入参和出参指针。
    let code = unsafe { OH_NetConn_GetConnectionProperties(&mut net, &mut *link) };
    if code != 0 {
        return Err(io::Error::other(format!(
            "OH_NetConn_GetConnectionProperties: {code}"
        )));
    }
    let addresses = link
        .dns
        .iter()
        .take(link.dns_len.max(0) as usize)
        .filter_map(|entry| {
            CStr::from_bytes_until_nul(&entry.address)
                .ok()?
                .to_str()
                .ok()
        });
    Ok(physical_servers(addresses, || {
        let Ok(iface) = CStr::from_bytes_until_nul(&link.iface) else {
            return 0;
        };
        // SAFETY: iface 以 NUL 结束，调用期间由 link 持有。
        unsafe { libc::if_nametoindex(iface.as_ptr()) }
    }))
}

/// VPN 宿主进程在首次预下载和构造 Tunnel 前调用。断开与热切换均不得撤掉保护。
pub fn install_network_hooks() {
    INSTALL.call_once(|| {
        // 先完成惰性初始化，注册时同步触发的系统回调只执行原子失效。
        set_system_dns_provider(Some(DNS.clone()));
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
                    return Err(io::Error::other(format!("OH_NetConn_BindSocket: {code}")));
                }
                Ok(())
            })
        })));
    });
}

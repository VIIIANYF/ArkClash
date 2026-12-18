use std::ffi::c_void;
use std::io;
use std::os::fd::AsRawFd;
use std::sync::{Arc, Once};

use mahoro_net::dialer::set_socket_protector;

use crate::network::DefaultNetwork;

// API 26 network/netmanager/net_connection_type.h。回调参数只作失效信号，不读取系统持有的属性。
#[repr(C)]
struct NetHandle {
    net_id: i32,
}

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
    fn OH_NetConn_BindSocket(fd: i32, handle: *mut NetHandle) -> i32;
    fn OH_NetConn_RegisterDefaultNetConnCallback(callbacks: *mut NetCallbacks, id: *mut u32)
    -> i32;
}

static NETWORK: DefaultNetwork = DefaultNetwork::new();
static INSTALL: Once = Once::new();

extern "C" fn changed(_: *mut NetHandle) {
    NETWORK.invalidate();
}

extern "C" fn properties_changed(_: *mut NetHandle, _: *mut c_void) {
    NETWORK.invalidate();
}

extern "C" fn unavailable() {
    NETWORK.invalidate();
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

/// VPN 宿主进程启动时、构造首个 Tunnel 前调用。断开与热切换均不得撤掉出站保护。
pub fn install_socket_protector() {
    INSTALL.call_once(|| {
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

#[cfg(any(target_env = "ohos", test))]
mod dns;
#[cfg(any(target_env = "ohos", test))]
mod hilog;
#[cfg(any(target_env = "ohos", test))]
mod memory;
#[cfg(any(target_env = "ohos", test))]
mod network;
#[cfg(target_env = "ohos")]
mod ohos;
#[cfg(any(target_env = "ohos", test))]
mod tailscale;

#[cfg(target_env = "ohos")]
pub use hilog::{HilogLevel, write_hilog};
#[cfg(target_env = "ohos")]
pub use memory::{ProcessMemory, read_process_memory, release_memory};

#[cfg(target_env = "ohos")]
pub use ohos::install_network_hooks;

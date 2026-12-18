#[cfg(any(target_env = "ohos", test))]
mod dns;
#[cfg(any(target_env = "ohos", test))]
mod network;
#[cfg(target_env = "ohos")]
mod ohos;

#[cfg(target_env = "ohos")]
pub use ohos::install_network_hooks;

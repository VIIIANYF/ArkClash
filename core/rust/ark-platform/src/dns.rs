use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV6};

// 与 shared/VpnNetwork.ets 的系统 TUN DNS 保持一致，包含映射地址和带 scope 的写法。
const TUN_V4: IpAddr = IpAddr::V4(Ipv4Addr::new(172, 19, 0, 2));
const TUN_V6: IpAddr = IpAddr::V6(Ipv6Addr::new(0xfdfe, 0xdcba, 0x9876, 0, 0, 0, 0, 2));

pub(crate) fn physical_servers<'a>(
    addresses: impl Iterator<Item = &'a str>,
    interface_index: impl Fn() -> u32,
) -> Vec<SocketAddr> {
    let mut servers = Vec::new();
    let mut scope = None;
    for address in addresses {
        let (host, zone) = address.split_once('%').unwrap_or((address, ""));
        let Ok(ip) = host.parse::<IpAddr>() else {
            continue;
        };
        let ip = ip.to_canonical();
        if ip.is_loopback()
            || ip.is_unspecified()
            || ip.is_multicast()
            || matches!(ip, TUN_V4 | TUN_V6)
        {
            continue;
        }
        let server = match ip {
            IpAddr::V6(ip) if ip.is_unicast_link_local() => {
                // 数字 scope 直接交给 socket，避免 Mahoro 经 netlink 查接口名。
                let index = zone
                    .parse::<u32>()
                    .ok()
                    .filter(|index| *index != 0)
                    .unwrap_or_else(|| *scope.get_or_insert_with(&interface_index));
                if index == 0 {
                    continue;
                }
                SocketAddr::V6(SocketAddrV6::new(ip, 53, 0, index))
            }
            IpAddr::V4(ip) if ip.is_broadcast() || !zone.is_empty() => continue,
            ip => SocketAddr::new(ip, 53),
        };
        if !servers.contains(&server) {
            servers.push(server);
        }
    }
    servers
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn filters_virtual_dns_and_canonicalizes_mapped_addresses_in_network_order() {
        let servers = physical_servers(
            [
                "",
                "bad",
                "::",
                "::1",
                "127.0.0.7",
                "::ffff:127.0.0.1",
                "0.0.0.0",
                "224.0.0.1",
                "ff02::1",
                "255.255.255.255",
                "172.19.0.2",
                "::ffff:172.19.0.2",
                "fdfe:dcba:9876::2%3",
                "::ffff:192.0.2.1",
                "2001:db8::2",
                "192.0.2.1",
                "192.0.2.3",
            ]
            .into_iter(),
            || panic!("unscoped DNS must not enumerate interfaces"),
        );
        assert_eq!(
            servers,
            ["192.0.2.1:53", "[2001:db8::2]:53", "192.0.2.3:53"]
                .map(|s| s.parse::<SocketAddr>().unwrap())
        );
    }

    #[test]
    fn preserves_numeric_scope_and_looks_up_the_default_interface_at_most_once() {
        let calls = Cell::new(0);
        let servers = physical_servers(
            ["fe80::1%6", "fe80::1", "fe80::2%wlan0", "fe80::1%3"].into_iter(),
            || {
                calls.set(calls.get() + 1);
                3
            },
        );
        assert_eq!(calls.get(), 1);
        assert_eq!(
            servers,
            ["[fe80::1%6]:53", "[fe80::1%3]:53", "[fe80::2%3]:53"]
                .map(|s| s.parse::<SocketAddr>().unwrap())
        );
        assert!(physical_servers(["fe80::1", "fe80::1%0"].into_iter(), || 0).is_empty());
    }
}

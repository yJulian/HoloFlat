//! Addresses under which the headset can reach this PC.

use std::net::IpAddr;

#[derive(Clone, Default)]
pub struct Lan {
    pub main: Vec<IpAddr>,
    /// Virtual adapters, VPNs and networks without a router.
    pub other: Vec<IpAddr>,
}

/// All addresses if the server listens everywhere, otherwise only the chosen one.
pub fn reachable(bind: IpAddr) -> Lan {
    if bind.is_unspecified() {
        lan()
    } else {
        Lan { main: vec![bind], other: vec![] }
    }
}

#[cfg(windows)]
fn lan() -> Lan {
    use ipconfig::{IfType, OperStatus};
    let mut adapters = ipconfig::get_adapters().unwrap_or_default();
    adapters.sort_by_key(|a| a.ipv4_metric());
    let mut lan = Lan::default();
    for a in adapters.iter().filter(|a| a.oper_status() == OperStatus::IfOperStatusUp) {
        let name = format!("{} {}", a.friendly_name(), a.description()).to_lowercase();
        let home = matches!(a.if_type(), IfType::EthernetCsmacd | IfType::Ieee80211)
            && a.gateways().iter().any(IpAddr::is_ipv4)
            && !["vpn", "tap-", "wireguard", "tailscale"].iter().any(|w| name.contains(w));
        for ip in a.ip_addresses() {
            match ip {
                IpAddr::V4(v) if v.is_loopback() || v.is_link_local() => {}
                IpAddr::V4(_) if home => lan.main.push(*ip),
                IpAddr::V4(_) => lan.other.push(*ip),
                IpAddr::V6(_) => {}
            }
        }
    }
    lan
}

#[cfg(not(windows))]
fn lan() -> Lan {
    // Connecting a UDP socket sends nothing, it only picks the interface of the default route.
    let ip = std::net::UdpSocket::bind("0.0.0.0:0")
        .and_then(|s| s.connect("192.0.2.1:9").and_then(|_| s.local_addr()))
        .map(|a| a.ip());
    Lan { main: ip.into_iter().collect(), other: vec![] }
}


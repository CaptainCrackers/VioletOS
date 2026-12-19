//! Owner-provisioned, single-peer WireGuard client configuration.
use std::{
    io::{self, Read},
    net::{IpAddr, Ipv4Addr, SocketAddr},
    str::FromStr,
};

use base64::{Engine as _, engine::general_purpose::STANDARD};
use boringtun::x25519::{PublicKey, StaticSecret};
use zeroize::Zeroizing;

pub const MAX_MTU: usize = 1420;
pub const MIN_MTU: usize = 1280;
const MAX_CONFIG: u64 = 16 * 1024;

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct Cidr {
    pub address: IpAddr,
    prefix: u8,
}

impl Cidr {
    pub fn contains(&self, ip: IpAddr) -> bool {
        match (self.address, ip) {
            (IpAddr::V4(a), IpAddr::V4(b)) => {
                let mask = u32::MAX.checked_shl(32 - u32::from(self.prefix)).unwrap_or(0);
                u32::from(a) & mask == u32::from(b) & mask
            }
            (IpAddr::V6(a), IpAddr::V6(b)) => {
                let mask = u128::MAX.checked_shl(128 - u32::from(self.prefix)).unwrap_or(0);
                u128::from(a) & mask == u128::from(b) & mask
            }
            _ => false,
        }
    }
}

impl FromStr for Cidr {
    type Err = &'static str;

    fn from_str(value: &str) -> Result<Self, Self::Err> {
        let (address, prefix) = value.split_once('/').ok_or("address requires a CIDR prefix")?;
        let address: IpAddr = address.parse().map_err(|_| "invalid IP address")?;
        let prefix: u8 = prefix.parse().map_err(|_| "invalid CIDR prefix")?;
        if prefix > if address.is_ipv4() { 32 } else { 128 } {
            return Err("CIDR prefix out of range");
        }
        Ok(Self { address, prefix })
    }
}

#[derive(Clone)]
pub struct Policy {
    pub endpoint: SocketAddr,
    pub listen_port: u16,
    pub addresses: Vec<Cidr>,
    pub allowed_ips: Vec<Cidr>,
    pub dns: Vec<IpAddr>,
    pub mtu: usize,
}

impl Policy {
    pub fn local_contains(&self, address: IpAddr) -> bool {
        self.addresses.iter().any(|item| item.address == address)
    }

    pub fn peer_contains(&self, address: IpAddr) -> bool {
        self.allowed_ips.iter().any(|item| item.contains(address))
    }

    pub fn device_header(&self) -> [u8; 20] {
        let local = validated_ipv4(self.addresses[0].address);
        let endpoint = validated_ipv4(self.endpoint.ip());
        let dns = validated_ipv4(self.dns[0]);
        let mut header = [0u8; 20];
        header[..4].copy_from_slice(b"VPN1");
        header[4..8].copy_from_slice(&local.octets());
        header[8..12].copy_from_slice(&endpoint.octets());
        header[12..16].copy_from_slice(&dns.octets());
        header[16..18].copy_from_slice(&self.endpoint.port().to_be_bytes());
        header[18..20].copy_from_slice(&(self.mtu as u16).to_be_bytes());
        header
    }

    /// The image's Radio interface cannot use loopback, multicast or reserved
    /// first-octet addresses for its local address, endpoint or DNS. Keep this
    /// check separate from parsing so independent loopback engine tests work.
    pub fn validate_device(&self) -> io::Result<()> {
        let header = self.device_header();
        let unicast = |ip: &[u8]| ip[0] != 0 && ip[0] != 127 && ip[0] < 224;
        if !unicast(&header[4..8]) || !unicast(&header[8..12]) || !unicast(&header[12..16])
            || header[4..8] == header[8..12] {
            return Err(invalid("VPN addresses must be non-loopback IPv4 unicast addresses"));
        }
        Ok(())
    }
}

fn validated_ipv4(ip: IpAddr) -> Ipv4Addr {
    match ip { IpAddr::V4(ip) => ip, IpAddr::V6(_) => unreachable!("validated IPv4-only policy") }
}

// Secrets never implement Debug and are never included in a parser error.
pub struct Config {
    pub(crate) policy: Policy,
    pub(crate) private: StaticSecret,
    pub(crate) peer_public: PublicKey,
    pub(crate) psk: Option<Zeroizing<[u8; 32]>>,
    pub(crate) keepalive: Option<u16>,
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.into())
}

fn key(value: &str) -> Result<Zeroizing<[u8; 32]>, &'static str> {
    let mut decoded = Zeroizing::new([0u8; 32]);
    if value.len() != 44 || STANDARD.decode_slice(value, decoded.as_mut()).ok() != Some(32) {
        return Err("invalid base64 WireGuard key");
    }
    if decoded.iter().all(|byte| *byte == 0) {
        return Err("zero WireGuard key");
    }
    Ok(decoded)
}

fn list<T: FromStr>(value: &str, cap: usize) -> Result<Vec<T>, &'static str> {
    let items: Vec<_> = value.split(',').map(|v| v.trim().parse()).collect::<Result<_, _>>()
        .map_err(|_| "invalid address or prefix list")?;
    if items.is_empty() || items.len() > cap {
        return Err("address list size out of range");
    }
    Ok(items)
}

fn set<T>(field: &mut Option<T>, value: T) -> Result<(), &'static str> {
    if field.is_some() {
        return Err("duplicate field");
    }
    *field = Some(value);
    Ok(())
}

fn usable(ip: IpAddr) -> bool {
    !ip.is_unspecified() && !ip.is_multicast() && ip != IpAddr::V4(Ipv4Addr::BROADCAST)
}

impl Config {
    pub fn policy(&self) -> &Policy { &self.policy }

    /// Read a bounded config from an already owner-authorized input. The
    /// temporary plaintext buffer is erased on both success and error.
    pub fn read(reader: impl Read) -> io::Result<Self> {
        let mut input = Zeroizing::new(Vec::with_capacity(MAX_CONFIG as usize));
        reader.take(MAX_CONFIG + 1).read_to_end(&mut input)?;
        if input.len() > MAX_CONFIG as usize {
            return Err(invalid("configuration exceeds 16 KiB"));
        }
        let text = std::str::from_utf8(&input).map_err(|_| invalid("configuration is not UTF-8"))?;
        Self::parse(text)
    }

    pub fn parse(text: &str) -> io::Result<Self> {
        let (mut interface, mut peer) = (false, false);
        let (mut private, mut public, mut psk, mut keepalive) = (None, None, None, None);
        let (mut addresses, mut allowed_ips, mut endpoint, mut listen_port, mut dns, mut mtu) =
            (None, None, None, None, None, None);

        for (line_no, raw) in text.lines().enumerate() {
            let line = raw.split('#').next().unwrap_or("").trim();
            if line.is_empty() { continue; }
            let result: Result<(), &'static str> = (|| {
                if line == "[Interface]" && !interface && !peer {
                    interface = true;
                    return Ok(());
                }
                if line == "[Peer]" && interface && !peer {
                    peer = true;
                    return Ok(());
                }
                if !interface || line.starts_with('[') { return Err("unexpected or repeated section"); }
                let (name, value) = line.split_once('=').ok_or("field must use name=value")?;
                let value = value.trim();
                match (peer, name.trim()) {
                    (false, "PrivateKey") => set(&mut private, key(value)?),
                    (false, "Address") => set(&mut addresses, list::<Cidr>(value, 8)?),
                    (false, "DNS") => set(&mut dns, list::<IpAddr>(value, 4)?),
                    (false, "MTU") => set(&mut mtu, value.parse::<usize>().map_err(|_| "invalid MTU")?),
                    (false, "ListenPort") => set(&mut listen_port, value.parse::<u16>().map_err(|_| "invalid listen port")?),
                    (true, "PublicKey") => set(&mut public, key(value)?),
                    (true, "PresharedKey") => set(&mut psk, key(value)?),
                    (true, "Endpoint") => set(&mut endpoint, value.parse::<SocketAddr>().map_err(|_| "endpoint must be a numeric IP and UDP port")?),
                    (true, "AllowedIPs") => set(&mut allowed_ips, list::<Cidr>(value, 64)?),
                    (true, "PersistentKeepalive") => set(&mut keepalive, value.parse::<u16>().map_err(|_| "invalid persistent keepalive")?),
                    _ => Err("unsupported or misplaced field"),
                }
            })();
            result.map_err(|reason| invalid(format!("configuration line {}: {reason}", line_no + 1)))?;
        }
        let private = StaticSecret::from(*private.ok_or_else(|| invalid("PrivateKey is required"))?);
        let peer_public = PublicKey::from(*public.ok_or_else(|| invalid("PublicKey is required"))?);
        if !private.diffie_hellman(&peer_public).was_contributory()
            || PublicKey::from(&private) == peer_public {
            return Err(invalid("invalid or self-referential peer public key"));
        }
        let policy = Policy {
            endpoint: endpoint.ok_or_else(|| invalid("Endpoint is required"))?,
            addresses: addresses.ok_or_else(|| invalid("Address is required"))?,
            allowed_ips: allowed_ips.ok_or_else(|| invalid("AllowedIPs is required"))?,
            listen_port: listen_port.unwrap_or(0),
            dns: dns.unwrap_or_default(),
            mtu: mtu.unwrap_or(MAX_MTU),
        };
        if !policy.endpoint.is_ipv4() || !usable(policy.endpoint.ip()) || policy.endpoint.port() == 0 {
            return Err(invalid("invalid peer endpoint"));
        }
        if !(MIN_MTU..=MAX_MTU).contains(&policy.mtu) || policy.addresses.len() != 1
            || policy.addresses.iter().any(|n| !n.address.is_ipv4() || !usable(n.address)) {
            return Err(invalid("invalid tunnel address or MTU"));
        }
        if policy.allowed_ips.len() != 1 || policy.allowed_ips[0] != "0.0.0.0/0".parse().unwrap() {
            return Err(invalid("Violet system VPN requires AllowedIPs = 0.0.0.0/0"));
        }
        if policy.dns.len() != 1 || policy.dns.iter().any(|&ip| !ip.is_ipv4() || !usable(ip) || !policy.peer_contains(ip)) {
            return Err(invalid("exactly one IPv4 DNS address inside AllowedIPs is required"));
        }
        if policy.listen_port != 0 { return Err(invalid("the Radio service assigns the outer UDP source port")); }
        Ok(Self { policy, private, peer_public, psk, keepalive: keepalive.filter(|value| *value != 0) })
    }
}

//! ldprobe 免回环传输。
//!
//! 参考 zhosix/ldprobe 的 poc/LDProbe/ProbeApp.swift（AGPL-3.0）：
//! 在沙箱内用 `AF_INET6` 双栈 socket + `IPV6_V6ONLY=0` + `IPV6_BOUND_IF=lo0`，
//! 绑定 `::ffff:<本机 IPv4>` 作为源、连接 `::ffff:<本机 IPv4 或 0.0.0.0>`，
//! 就能绕过 iOS 26.4+ 对本地调试端口（如 lockdownd 62078）的直连限制，
//! 也不需要回环 VPN / 隧道扩展。
//!
//! 前提是本机存在「非回环、非点对点、可本地投递」的 IPv4 接口：
//! Wi‑Fi（en0）或个人热点（bridge100，172.20.10.1/28）。
//! 纯蜂窝（pdp_ip0 为点对点）或飞行模式下没有可用接口，会返回明确错误。

use std::ffi::{CStr, CString};
use std::io;
use std::net::{IpAddr, Ipv4Addr};
use std::os::unix::io::FromRawFd;
use std::time::{Duration, Instant};

use tokio::net::TcpStream;

/// 按优先级收集可用于 ldprobe 回环投递的本机 IPv4 地址：
/// en0（Wi‑Fi）优先，其次 bridge100（个人热点），再到其他符合条件的接口。
pub fn local_ipv4_candidates() -> Vec<Ipv4Addr> {
    let mut en0: Option<Ipv4Addr> = None;
    let mut bridge: Option<Ipv4Addr> = None;
    let mut others: Vec<Ipv4Addr> = Vec::new();

    unsafe {
        let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut ifap) != 0 || ifap.is_null() {
            return Vec::new();
        }

        let mut cursor = ifap;
        while !cursor.is_null() {
            let ifa = &*cursor;
            cursor = ifa.ifa_next;
            if ifa.ifa_addr.is_null() || ifa.ifa_name.is_null() {
                continue;
            }
            let sa = ifa.ifa_addr as *const libc::sockaddr;
            if (*sa).sa_family as i32 != libc::AF_INET {
                continue;
            }
            let flags = ifa.ifa_flags as u32;
            if flags & (libc::IFF_UP as u32) == 0 {
                continue;
            }
            if flags & (libc::IFF_LOOPBACK as u32) != 0 {
                continue;
            }
            if flags & (libc::IFF_POINTOPOINT as u32) != 0 {
                continue;
            }

            let name = CStr::from_ptr(ifa.ifa_name).to_string_lossy();
            if name.starts_with("pdp_ip")
                || name.starts_with("lo")
                || name.starts_with("utun")
                || name.starts_with("ipsec")
            {
                continue;
            }

            let sin = &*(ifa.ifa_addr as *const libc::sockaddr_in);
            let addr = Ipv4Addr::from(u32::from_be(sin.sin_addr.s_addr));
            if addr.is_loopback() || addr.is_link_local() || addr.is_unspecified() {
                continue;
            }

            if name == "en0" {
                if en0.is_none() {
                    en0 = Some(addr);
                }
            } else if name == "bridge100" {
                if bridge.is_none() {
                    bridge = Some(addr);
                }
            } else if !others.contains(&addr) {
                others.push(addr);
            }
        }

        libc::freeifaddrs(ifap);
    }

    let mut result = Vec::new();
    if let Some(ip) = en0 {
        result.push(ip);
    }
    if let Some(ip) = bridge {
        if !result.contains(&ip) {
            result.push(ip);
        }
    }
    for ip in others {
        if !result.contains(&ip) {
            result.push(ip);
        }
    }
    result
}

pub fn preferred_local_ipv4() -> Option<Ipv4Addr> {
    local_ipv4_candidates().into_iter().next()
}

fn v4_mapped(addr: Ipv4Addr) -> [u8; 16] {
    let octets = addr.octets();
    [
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff, octets[0], octets[1], octets[2], octets[3],
    ]
}

/// 用 ldprobe 的双栈 lo0 socket 连接（阻塞版，供 spawn_blocking 调用）。
///
/// 依次尝试：
/// 1. 绑定源 `::ffff:<local>`，连接 `::ffff:<target>`
/// 2. 不绑定源，连接 `::ffff:<target>`
///
/// 刻意不做「连接 `::ffff:0.0.0.0`（落到 127.0.0.1）」的回退：RemotePairing 的
/// `remoted` 会拒绝从回环地址发起的配对握手，多次失败还会被限流约 30 分钟，
/// 甚至把守护进程状态机卡死（需开关开发者模式才能恢复）。
fn connect_blocking(
    local: Ipv4Addr,
    target: Ipv4Addr,
    port: u16,
    timeout: Duration,
) -> io::Result<std::net::TcpStream> {
    let attempts: [(Option<Ipv4Addr>, Ipv4Addr); 2] = [
        (Some(local), target),
        (None, target),
    ];
    let mut last_err: Option<io::Error> = None;
    for (source, destination) in attempts {
        match connect_once(source, destination, port, timeout) {
            Ok(stream) => return Ok(stream),
            Err(err) => last_err = Some(err),
        }
    }
    Err(last_err.unwrap_or_else(|| io::Error::new(io::ErrorKind::Other, "ldprobe connect failed")))
}

fn connect_once(
    source: Option<Ipv4Addr>,
    destination: Ipv4Addr,
    port: u16,
    timeout: Duration,
) -> io::Result<std::net::TcpStream> {
    unsafe {
        let fd = libc::socket(libc::AF_INET6, libc::SOCK_STREAM, 0);
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }

        let fail = |fd: libc::c_int, err: io::Error| -> io::Result<std::net::TcpStream> {
            libc::close(fd);
            Err(err)
        };

        let one: libc::c_int = 1;
        let _ = libc::setsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_NOSIGPIPE,
            &one as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );

        let zero: libc::c_int = 0;
        if libc::setsockopt(
            fd,
            libc::IPPROTO_IPV6,
            libc::IPV6_V6ONLY,
            &zero as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        ) != 0
        {
            return fail(fd, io::Error::last_os_error());
        }

        let lo0_name = CString::new("lo0").unwrap();
        let lo0_index = libc::if_nametoindex(lo0_name.as_ptr());
        if lo0_index == 0 {
            return fail(
                fd,
                io::Error::new(io::ErrorKind::NotFound, "if_nametoindex(lo0) returned 0"),
            );
        }
        if libc::setsockopt(
            fd,
            libc::IPPROTO_IPV6,
            libc::IPV6_BOUND_IF,
            &lo0_index as *const _ as *const libc::c_void,
            std::mem::size_of::<libc::c_uint>() as libc::socklen_t,
        ) != 0
        {
            return fail(fd, io::Error::last_os_error());
        }

        if let Some(src) = source {
            let mut src_addr: libc::sockaddr_in6 = std::mem::zeroed();
            src_addr.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
            src_addr.sin6_family = libc::AF_INET6 as libc::sa_family_t;
            src_addr.sin6_port = 0;
            src_addr.sin6_addr = libc::in6_addr {
                s6_addr: v4_mapped(src),
            };
            if libc::bind(
                fd,
                &src_addr as *const _ as *const libc::sockaddr,
                std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
            ) != 0
            {
                return fail(fd, io::Error::last_os_error());
            }
        }

        let mut dst_addr: libc::sockaddr_in6 = std::mem::zeroed();
        dst_addr.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
        dst_addr.sin6_family = libc::AF_INET6 as libc::sa_family_t;
        dst_addr.sin6_port = port.to_be();
        dst_addr.sin6_addr = libc::in6_addr {
            s6_addr: v4_mapped(destination),
        };

        let flags = libc::fcntl(fd, libc::F_GETFL, 0);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }

        let rc = libc::connect(
            fd,
            &dst_addr as *const _ as *const libc::sockaddr,
            std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
        );
        if rc != 0 {
            let err = io::Error::last_os_error();
            if err.raw_os_error() != Some(libc::EINPROGRESS) {
                return fail(fd, err);
            }
            let start = Instant::now();
            loop {
                let elapsed = start.elapsed();
                if elapsed >= timeout {
                    return fail(fd, io::Error::new(io::ErrorKind::TimedOut, "connect timed out"));
                }
                let remaining_ms = (timeout - elapsed).as_millis().min(1000) as libc::c_int;
                let mut pfd = libc::pollfd {
                    fd,
                    events: libc::POLLOUT,
                    revents: 0,
                };
                let polled = libc::poll(&mut pfd, 1, remaining_ms.max(1));
                if polled > 0 {
                    break;
                }
                if polled < 0 {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return fail(fd, err);
                }
            }
            let mut so_error: libc::c_int = 0;
            let mut length = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
            if libc::getsockopt(
                fd,
                libc::SOL_SOCKET,
                libc::SO_ERROR,
                &mut so_error as *mut _ as *mut libc::c_void,
                &mut length,
            ) != 0
            {
                return fail(fd, io::Error::last_os_error());
            }
            if so_error != 0 {
                return fail(fd, io::Error::from_raw_os_error(so_error));
            }
        }

        Ok(std::net::TcpStream::from_raw_fd(fd))
    }
}

/// 异步连接本机服务（ldprobe 免回环路径）。
///
/// `peer` 是 Swift 侧传下来的对端地址：本机 IPv4 时直接用它作为映射目标；
/// 回环 / 未指定 / 旧的隧道地址（10.7.0.1）则替换成本机首选 IPv4。
pub async fn connect_local(peer: IpAddr, port: u16, timeout: Duration) -> io::Result<TcpStream> {
    let local = preferred_local_ipv4().ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::AddrNotAvailable,
            "未找到可用的本地 IPv4 接口：请连接 Wi‑Fi，或在蜂窝网络下开启个人热点",
        )
    })?;

    let target = match peer {
        IpAddr::V4(v4)
            if v4.is_loopback()
                || v4.is_unspecified()
                || v4 == local
                || v4 == Ipv4Addr::new(10, 7, 0, 1) =>
        {
            local
        }
        IpAddr::V4(v4) => v4,
        IpAddr::V6(_) => local,
    };

    let std_stream = tokio::task::spawn_blocking(move || {
        connect_blocking(local, target, port, timeout)
    })
    .await
    .map_err(|err| io::Error::new(io::ErrorKind::Other, format!("ldprobe task failed: {err}")))??;

    std_stream.set_nonblocking(true)?;
    let _ = std_stream.set_nodelay(true);
    TcpStream::from_std(std_stream)
}

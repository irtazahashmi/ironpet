//! `ironpet-front`: the TLS front without the desktop app's windows, for a machine with no display and for CI.
//!
//! ```text
//! ironpet-front [--tls-folder DIR] [--host-port N] [--listen ADDR:PORT]
//! ironpet-front link <loopback pairing link> [--tls-folder DIR] [--lan-host HOST] [--port N]
//! ```
//!
//! ```text
//! ironpet-front serve --tls DIR --listen ADDR:PORT --upstream PORT
//! ```
//! The form the desktop app starts, detached. It binds exactly the address it is given and forwards to `127.0.0.1:<upstream>`. It
//! exits when nothing has listened on the upstream port for a minute, so it stops with the server.
//!
//! `--host-port` is the host's `remote.port`. The front forwards to the port after it, where the host serves the front.
//! The first form runs the front until the process is killed and prints one line to wait for:
//! `front listening addr=<ADDR:PORT> fingerprint=<hex>`. The second prints the link a phone scans.

use std::net::SocketAddr;
use std::path::PathBuf;
use std::process::exit;

use ironpet_front::{
    default_tls_folder, lan_address, phone_link, Front, FrontConfig, Identity, DEFAULT_FRONT_PORT, DEFAULT_HOST_PORT,
};

fn main() {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    if args.first().is_some_and(|a| a == "serve") {
        args.remove(0);
        return serve(args);
    }
    let link = args.first().is_some_and(|a| a == "link");
    if link {
        args.remove(0);
    }
    let mut tls_folder = None;
    let mut host_port = DEFAULT_HOST_PORT;
    let mut listen: SocketAddr = ([0, 0, 0, 0], DEFAULT_FRONT_PORT).into();
    let mut lan_host = None;
    let mut loopback_link = None;
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        let mut value = |name: &str| iter.next().unwrap_or_else(|| fail(&format!("{name} needs a value")));
        match arg.as_str() {
            "--tls-folder" => tls_folder = Some(PathBuf::from(value("--tls-folder"))),
            "--host-port" => host_port = value("--host-port").parse().unwrap_or_else(|_| fail("--host-port needs a port number")),
            "--listen" => listen = value("--listen").parse().unwrap_or_else(|_| fail("--listen needs ADDR:PORT, for example 0.0.0.0:47382")),
            "--port" => listen.set_port(value("--port").parse().unwrap_or_else(|_| fail("--port needs a port number"))),
            "--lan-host" => lan_host = Some(value("--lan-host")),
            other if link && loopback_link.is_none() && !other.starts_with("--") => loopback_link = Some(other.to_string()),
            _ => fail("usage: ironpet-front [--tls-folder DIR] [--host-port N] [--listen ADDR:PORT] | ironpet-front link <link> [--lan-host H] [--port N]"),
        }
    }
    let folder = tls_folder.or_else(default_tls_folder).unwrap_or_else(|| fail("cannot find the data folder, set IRONPET_ROOT or --tls-folder"));
    let identity = Identity::load(&folder).unwrap_or_else(|e| fail(&e.to_string()));

    if link {
        let loopback = loopback_link.unwrap_or_else(|| fail("link needs the pairing link the host printed"));
        let host = lan_host
            .or_else(|| lan_address().map(|ip| ip.to_string()))
            .unwrap_or_else(|| fail("cannot find this machine's LAN address, pass --lan-host"));
        match phone_link(&loopback, &host, listen.port(), &identity.fingerprint()) {
            Ok(text) => println!("{text}"),
            Err(e) => fail(&format!("not a pairing link from the host: {e:?}")),
        }
        return;
    }

    let fingerprint = identity.fingerprint();
    let front_port = host_port.checked_add(1).unwrap_or_else(|| fail("--host-port leaves no port after it for the front"));
    let config = FrontConfig { listen, upstream: ([127, 0, 0, 1], front_port).into(), identity };
    let front = Front::start(config).unwrap_or_else(|e| fail(&format!("cannot start: {e}")));
    println!("front listening addr={} fingerprint={fingerprint}", front.local_addr());
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    loop {
        std::thread::park();
    }
}

fn fail(message: &str) -> ! {
    eprintln!("ironpet-front: {message}");
    exit(2)
}

/// `ironpet-front serve`: runs until the process is killed or the upstream has been gone for a minute.
fn serve(args: Vec<String>) {
    let (mut tls, mut listen, mut upstream) = (None, None::<SocketAddr>, None::<u16>);
    let mut iter = args.into_iter();
    while let Some(arg) = iter.next() {
        let mut value = |name: &str| iter.next().unwrap_or_else(|| fail(&format!("{name} needs a value")));
        match arg.as_str() {
            "--tls" => tls = Some(PathBuf::from(value("--tls"))),
            "--listen" => listen = Some(value("--listen").parse().unwrap_or_else(|_| fail("--listen needs ADDR:PORT"))),
            "--upstream" => upstream = Some(value("--upstream").parse().unwrap_or_else(|_| fail("--upstream needs a port number"))),
            _ => fail("usage: ironpet-front serve --tls DIR --listen ADDR:PORT --upstream PORT"),
        }
    }
    let tls = tls.unwrap_or_else(|| fail("serve needs --tls"));
    let listen = listen.unwrap_or_else(|| fail("serve needs --listen"));
    let upstream = upstream.unwrap_or_else(|| fail("serve needs --upstream"));
    let identity = Identity::load(&tls).unwrap_or_else(|e| fail(&e.to_string()));
    let fingerprint = identity.fingerprint();
    let upstream_addr: SocketAddr = ([127, 0, 0, 1], upstream).into();
    let front = Front::start(FrontConfig { listen, upstream: upstream_addr, identity }).unwrap_or_else(|e| fail(&format!("cannot start: {e}")));
    println!("front listening addr={} fingerprint={fingerprint}", front.local_addr());
    use std::io::Write as _;
    let _ = std::io::stdout().flush();
    let mut gone = 0;
    loop {
        std::thread::sleep(std::time::Duration::from_secs(5));
        let up = std::net::TcpStream::connect_timeout(&upstream_addr, std::time::Duration::from_millis(500)).is_ok();
        gone = if up { 0 } else { gone + 1 };
        if gone >= 12 {
            exit(0);
        }
    }
}

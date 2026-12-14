use std::env;
use std::io::{Read, Write};
use std::net::TcpListener;

const RESPONSE: &[u8] = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\nConnection: close\r\n\r\n{\"ok\":true}";

fn main() {
    let port: u16 = env::var("PORT")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(0);
    let listener = TcpListener::bind(("127.0.0.1", port)).expect("bind failed");
    let actual_port = listener.local_addr().expect("local_addr failed").port();
    println!("READY {}", actual_port);

    let mut buf = [0u8; 1024];
    for stream in listener.incoming() {
        if let Ok(mut s) = stream {
            let _ = s.read(&mut buf);
            let _ = s.write_all(RESPONSE);
        }
    }
}

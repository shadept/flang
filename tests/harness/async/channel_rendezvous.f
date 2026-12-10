//! TEST: channel_rendezvous
//! EXIT: 0

// Values sent on a zero-capacity channel arrive in order, and a receive fails once the channel is
// closed.

import std.channel
import std.result
import std.task

fn produce(ch: &Channel(i32)) i32 {
    for i in 1..6 {
        ch.send(i).await() ?? return -1
    }
    ch.close()
    return 0
}

fn consume(ch: &Channel(i32)) i32 {
    let total = 0
    loop {
        const v = ch.recv().await() ?? break
        total = total * 10 + v
    }
    return total
}

pub fn main() i32 {
    let ch = channel()
    const total = concurrent {
        const p = scope.spawn { produce(&ch) }
        const c = scope.spawn { consume(&ch) }
        p.await().unwrap() + c.await().unwrap()
    }
    ch.deinit()
    if total != 12345 {
        return 1
    }
    return 0
}

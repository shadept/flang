//! TEST: scope_waits_forever
//! EXIT: 1
//! STDOUT: concurrent: the scope waits on something nothing will ever finish

// A scope whose only task waits on a channel nothing sends to can never finish: with no task
// runnable and nothing registered with the reactor, the runtime panics instead of blocking.

import std.channel
import std.result
import std.task

pub fn main() i32 {
    let ch: Channel(i32) = channel()
    concurrent {
        let _r: Result(i32, RecvError) = ch.recv().await()
    }
    ch.deinit()
    return 0
}

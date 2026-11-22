//! TEST: select_handler_reads_body_local
//! EXIT: 42

import std.channel
import std.result
import std.task

// The winning handler runs once the body has returned, and reads the body's locals.
pub fn main() i32 {
    let ch: Channel(i32) = channel(1)
    let _seed: Result((), TrySendError(i32)) = ch.try_send(40i32)
    const v: i32 = select {
        const bonus: i32 = 2i32
        on(ch.recv()) { (it ?? 0i32) + bonus }
    }
    return v
}

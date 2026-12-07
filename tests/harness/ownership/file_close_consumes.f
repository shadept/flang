//! TEST: file_close_consumes
//! COMPILE-ERROR: E2123
//! EXIT: 1

import std.io.file
import std.io.stream
import std.result

// `close` takes the stream: a write after it would reach a descriptor the OS may have reused.
pub fn main() i32 {
    let f: FileStream = open("flang_close_consumes.tmp", FileMode.Write).unwrap()
    const _c = f.close()
    const _w = f.try_write("late".as_raw_bytes()) // error E2123
    return 0
}

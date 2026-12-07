//! TEST: remove_file
//! EXIT: 0
//! STDOUT: created gone missing_is_not_found

import std.io.file
import std.io.print
import std.io.stream
import std.io.types
import std.result

// `File.remove` unlinks the file, and a second removal reports NotFound.
fn write_fixture(path: String) bool {
    let f: FileStream = open(path, FileMode.Write) match {
        Ok(v) => move v
        Err(_) => return false
    }
    const w = f.write_all("doomed".as_raw_bytes()).await()
    const c = f.close()
    return w.is_ok() and c.is_ok()
}

fn is_not_found(e: IoError) bool {
    return e match {
        NotFound => true
        _ => false
    }
}

pub fn main() i32 {
    const f: File = file("flang_remove_file_test.tmp")

    if !write_fixture(f.path) {
        println("write_failed")
        return 1
    }
    if !f.exists() {
        println("missing_after_write")
        return 2
    }
    print("created ")

    if f.remove().is_err() {
        println("remove_failed")
        return 3
    }
    if f.exists() {
        println("still_there")
        return 4
    }
    print("gone ")

    const again = f.remove()
    if again.is_ok() {
        println("unexpected_ok")
        return 5
    }
    if !is_not_found(again.unwrap_err()) {
        println("wrong_error")
        return 6
    }

    println("missing_is_not_found")
    return 0
}

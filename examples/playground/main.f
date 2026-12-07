import std.allocator
import std.char
import std.derive
import std.io.file
import std.io.print
import std.io.stream
import std.iter
import std.rc
import std.result
import std.string_builder

type Vector2 = struct {
    x: f32
    y: f32
}

#derive(Vector2, eq, clone, debug, hash)

pub fn main() i32 {
    let file = open("test.f", FileMode.Read, Encoding.Utf8).except("Failed to open file")
    defer file.close()

    const content = file.read_all(1 << 20, context.allocator).await().except("Failed to read file")
    defer content.deinit()

    print("File size: ")

    let sb = string_builder(content.len)
    let writer = sb.buffered_writer() // example using writer
    for c in content.chars().map({ it.upper() }) {
        writer.write(c as u8)
    }

    println("Uppercase content:")
    println(sb.as_view())

    const some_point = rc(Vector2 { x = 1f32, y = 2 })
    defer some_point.deinit()

    print("ref_count: ")
    println(some_point.ref_count())

    const p = some_point.*
    print("value: ")
    println(p) // from derive(debug)
    print("hash: ")
    println(p.hash()) // from derive(hash)

    return 0
}

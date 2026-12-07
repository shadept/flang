import std.encoding.json
import std.encoding.value
import std.env
import std.io.file
import std.io.print
import std.io.stream

fn print_usage() {
    println("Usage: fq [file] <query>")
    println("")
    println("Queries:")
    println("  .foo")
    println("  .foo.bar")
    println("  foo.bar   (leading dot is optional)")
    println("")
    println("If [file] is omitted, fq reads JSON from stdin.")
}

fn apply_query(root: &Value, query: String) &Value? {
    if query.len == 0 or query == "." {
        return Some(root)
    }

    let current = root

    let i = 0
    if query[0] == '.' {
        i = 1
    }

    if i >= query.len {
        return Some(current)
    }

    let segment_start = i
    loop {
        const at_end = i >= query.len
        if !at_end and query[i] != '.' {
            i = i + 1
            continue
        }

        if i == segment_start {
            return null
        }

        const key = query[segment_start..i]
        current = current.get(key)?

        if at_end {
            break
        }

        i = i + 1
        segment_start = i
    }

    return Some(current)
}

fn print_selected(root: &Value, query: String) {
    const selected = apply_query(root, query)
    if selected.is_none() {
        println("null")
        return
    }

    const written = to_json(selected.unwrap(), stdout.writer(), true)
    if written.is_err() {
        print("fq: cannot write JSON: ")
        println(written.unwrap_err().to_string())
        return
    }
    println("")
}

pub fn main() i32 {
    const argc = args_count()
    if argc < 2 or argc > 3 {
        print_usage()
        return 2
    }

    let file_path = ""
    let query = ""

    if argc == 2 {
        query = arg(1).unwrap()
    } else {
        file_path = arg(1).unwrap()
        query = arg(2).unwrap()
    }

    if file_path.len == 0 {
        const parsed = parse_json(stdin.reader())
        if parsed.is_err() {
            print("fq: failed to parse JSON: ")
            println(parsed.unwrap_err().to_string())
            return 1
        }

        let root = parsed.unwrap()
        defer root.deinit()
        print_selected(&root, query)
        return 0
    }

    let file = open(file_path, FileMode.Read) match {
        Ok(f) => move f
        Err(_) => {
            print("fq: cannot open ")
            println(file_path)
            return 1
        }
    }
    const parsed = parse_json(file.reader())
    file.close()

    if parsed.is_err() {
        print("fq: failed to parse JSON: ")
        println(parsed.unwrap_err().to_string())
        return 1
    }

    let root = parsed.unwrap()
    defer root.deinit()
    print_selected(&root, query)

    return 0
}

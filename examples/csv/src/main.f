// fcsv - CSV column/row selector
//
// Usage:
//   fcsv data.csv name,age 0..10
//   cat data.csv | fcsv name,age 0..10
//   fcsv --count data.csv      # SIMD-accelerated newline count

import std.allocator
import std.conv
import std.encoding.csv
import std.env
import std.io.file
import std.io.print
import std.io.reader
import std.io.stream
import std.simd

fn print_usage() {
    println("Usage: fcsv [file] [columns] [range]")
    println("")
    println("Arguments (positional, inferred):")
    println("  file       CSV file path (reads stdin if omitted)")
    println("  columns    Comma-separated column names (e.g. name,age)")
    println("  start..end Row range (e.g. 0..10, 5..)")
    println("  ..end      First N rows (e.g. ..5)")
    println("  -N         Last N rows (e.g. -5)")
    println("")
    println("Modes:")
    println("  --count    Print number of newlines via SIMD and exit")
}

const MAX_ROWS: usize = 0xFFFF_FFFF_FFFF_FFFF

// SIMD-accelerated count of `target` bytes in `data`. Processes 16 bytes per iteration via 128-bit
// vectors, then a scalar tail.
fn simd_count_byte(data: String, target: u8) usize {
    let count = 0
    let i = 0
    const splat = v128_splat_u8(target)
    while i + 16 <= data.len {
        const chunk = v128_load(data.ptr + i)
        const eq = v128_cmpeq_u8(chunk, splat)
        count = count + v128_count_true(eq) as usize
        i = i + 16
    }
    while i < data.len {
        if data[i] == target {
            count = count + 1
        }
        i = i + 1
    }
    return count
}

fn parse_range(s: String) (usize, usize)? {
    const dp = s.find("..")?
    const start_str = s[0..dp]
    const end_str = s[dp + 2..s.len]

    let start_val: usize = 0
    let end_val: usize = MAX_ROWS

    if start_str.len > 0 {
        const parsed = parse_usize(start_str)
        if parsed.is_err() {
            return null
        }
        start_val = parsed.unwrap().0 as usize
    }

    if end_str.len > 0 {
        const parsed = parse_usize(end_str)
        if parsed.is_err() {
            return null
        }
        end_val = parsed.unwrap().0 as usize
    }

    return Some((start_val, end_val))
}

fn parse_tail(s: String) usize? {
    if s.len < 2 {
        return null
    }
    if s[0] != '-' {
        return null
    }
    const num_str = s[1..s.len]
    const parsed = parse_usize(num_str)
    if parsed.is_err() {
        return null
    }
    return Some(parsed.unwrap().0 as usize)
}

fn split_columns(s: String, cols: &List(String)) {
    let start: usize = 0
    for i in 0..s.len {
        if s[i] == ',' {
            if i > start {
                cols.push(s[start..i])
            }
            start = i + 1
        }
    }
    if start < s.len {
        cols.push(s[start..s.len])
    }
}

fn print_record(
    sb: &StringBuilder,
    record: &CsvRecord,
    indices: &List(usize),
    has_columns: bool,
    delimiter: u8,
) {
    sb.clear()
    if has_columns {
        for i in 0..indices.len {
            if i > 0 {
                sb.append_byte(delimiter)
            }
            record.get(indices[i]) match {
                Some(f) => sb.append(f)
                None => {}
            }
        }
    } else {
        for i in 0..record.field_count() {
            if i > 0 {
                sb.append_byte(delimiter)
            }
            record.get(i) match {
                Some(f) => sb.append(f)
                None => {}
            }
        }
    }
    println(sb.as_view())
}

fn run(
    reader: &CsvReader,
    columns_arg: String,
    range_start: usize,
    range_end: usize,
    has_range: bool,
    tail_count: usize,
    has_tail: bool,
) i32 {
    const hdrs = reader.get_headers()
    const rows = reader.get_rows()
    if rows.len == 0 {
        return 0
    }

    // Resolve column indices
    let col_indices = list(16)
    defer col_indices.deinit()
    let has_columns = false

    if columns_arg.len > 0 {
        let col_names = list(16)
        defer col_names.deinit()
        split_columns(columns_arg, &col_names)

        for c in 0..col_names.len {
            let found = false
            for h in 0..hdrs.len {
                if hdrs[h] == col_names[c] {
                    col_indices.push(h)
                    found = true
                    break
                }
            }
            if !found {
                print("fcsv: unknown column: ")
                println(col_names[c])
                return 1
            }
        }
        has_columns = true
    }

    let sb = string_builder(256)
    defer sb.deinit()
    const delimiter = reader.options.delimiter

    // Print header row
    sb.clear()
    if has_columns {
        for i in 0..col_indices.len {
            if i > 0 {
                sb.append_byte(delimiter)
            }
            sb.append(hdrs[col_indices[i]])
        }
    } else {
        for i in 0..hdrs.len {
            if i > 0 {
                sb.append_byte(delimiter)
            }
            sb.append(hdrs[i])
        }
    }
    println(sb.as_view())

    // Determine row range
    let start: usize = 0
    let end: usize = rows.len

    if has_tail {
        start = if rows.len > tail_count { rows.len - tail_count } else { 0usize }
    } else if has_range {
        start = range_start
        end = if range_end < rows.len { range_end } else { rows.len }
    }

    // Print rows
    for i in start..end {
        print_record(&sb, &rows[i], &col_indices, has_columns, delimiter)
    }

    return 0
}

fn run_count(file_path: String) i32 {
    let file = open(file_path, FileMode.Read, Encoding.Utf8) match {
        Ok(f) => move f
        Err(_) => {
            print("fcsv: cannot open ")
            println(file_path)
            return 1
        }
    }
    const data = file.read_all(1 << 30, context.allocator).await()
    file.close()
    let owned = data match {
        Ok(text) => move text
        Err(_) => {
            println("fcsv: read failed")
            return 1
        }
    }
    const n = simd_count_byte(owned.view(), '\n')
    let sb = string_builder(32)
    sb.append(n)
    println(sb.as_view())
    sb.deinit()
    owned.deinit()
    return 0
}

pub fn main() i32 {
    const argc = args_count()

    let file_path: String = ""
    let columns_arg: String = ""
    let range_start: usize = 0
    let range_end: usize = 0
    let has_range = false
    let tail_count: usize = 0
    let has_tail = false
    let count_mode = false

    for i in 1..argc {
        const argv = arg(i) match {
            Some(v) => v
            None => continue
        }

        if argv == "--help" or argv == "-h" {
            print_usage()
            return 0
        }

        if argv == "--count" {
            count_mode = true
            continue
        }

        parse_tail(argv) match {
            Some(t) => {
                tail_count = t
                has_tail = true
                continue
            }
            None => {}
        }

        parse_range(argv) match {
            Some(r) => {
                range_start = r.0
                range_end = r.1
                has_range = true
                continue
            }
            None => {}
        }

        // First non-range arg: try as file, fall back to columns
        if file_path.len == 0 and columns_arg.len == 0 {
            open(argv, FileMode.Read) match {
                Ok(f) => {
                    f.close()
                    file_path = argv
                }
                Err(_) => columns_arg = argv
            }
        } else if columns_arg.len == 0 {
            columns_arg = argv
        }
    }

    if count_mode {
        if file_path.len == 0 {
            println("fcsv: --count requires a file argument")
            return 1
        }
        return run_count(file_path)
    }

    if file_path.len > 0 {
        let file = open(file_path, FileMode.Read) match {
            Ok(f) => move f
            Err(_) => {
                print("fcsv: cannot open ")
                println(file_path)
                return 1
            }
        }
        let reader: CsvReader
        csv_reader_init(&reader, file.reader())
        const code = run(
            &reader,
            columns_arg,
            range_start,
            range_end,
            has_range,
            tail_count,
            has_tail,
        )
        reader.deinit()
        file.close()
        return code
    } else {
        let reader: CsvReader
        csv_reader_init(&reader, stdin.reader())
        const code = run(
            &reader,
            columns_arg,
            range_start,
            range_end,
            has_range,
            tail_count,
            has_tail,
        )
        reader.deinit()
        return code
    }
}

//! TEST: owned_result_before_release
//! EXIT: 9

// An owned closure's result that borrows its frame is usable until the release.
fn run(body: move $F) i32 where F: owned fn() fn() i32 {
    const g: fn() i32 = body()
    const r: i32 = g()
    body.deinit()
    return r
}

pub fn main() i32 {
    return run {
        let n: i32 = 9i32
        const k: fn() i32 = { => n }
        k
    }
}

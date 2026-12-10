//! TEST: enum_naked_basic
//! EXIT: 5

type Ord = enum {
    Less = -1
    Equal = 0
    Greater = 1
}

type Status = enum {
    A
    B
    C = 6
    D
}

pub fn main() i32 {
    let o = Ord.Greater
    let val = o match {
        Less => -1,
        Equal => 0,
        Greater => 1
    }

    let s = Status.D
    let sval = s match {
        A => 0,
        B => 1,
        C => 6,
        D => 7
    }

    // val (1) + sval (7) - 3 = 5
    return val + sval - 3
}

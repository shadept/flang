//! TEST: guard_basic
//! STDOUT: PASS

import std.io.print

type Temp = enum {
    Reading(i32)
    Sensor
}

fn classify(t: Temp) i32 {
    return t match {
        Reading(v) if v < 0 => -1
        Reading(0) => 0
        Reading(v) if v > 0 and v < 100 => 1
        Reading(_) => 2
        Sensor => 99
    }
}

fn sign(n: i32) i32 {
    return n match {
        0 => 0
        _ => if n < 0 { -1 } else { 1 }
    }
}

pub fn main() i32 {
    let pass = true

    if classify(Temp.Reading(-5)) != -1 {
        println("FAIL: Reading(-5)")
        pass = false
    }
    if classify(Temp.Reading(0)) != 0 {
        println("FAIL: Reading(0)")
        pass = false
    }
    if classify(Temp.Reading(42)) != 1 {
        println("FAIL: Reading(42)")
        pass = false
    }
    if classify(Temp.Reading(200)) != 2 {
        println("FAIL: Reading(200)")
        pass = false
    }
    if classify(Temp.Sensor) != 99 {
        println("FAIL: Sensor")
        pass = false
    }

    if sign(-7) != -1 {
        println("FAIL: sign(-7)")
        pass = false
    }
    if sign(0) != 0 {
        println("FAIL: sign(0)")
        pass = false
    }
    if sign(7) != 1 {
        println("FAIL: sign(7)")
        pass = false
    }

    if pass {
        println("PASS")
    }
    return 0
}

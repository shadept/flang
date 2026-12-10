//! TEST: block_expression_test
//! EXIT: 42
pub fn main() i32 {
    let x = {
        let temp = 40
        temp + 2
    }
    return x
}

// Releasing a value whose type is still open.
//
// There is no blanket `deinit`: a type that owns memory declares its own, and a generic container
// reaches its elements through `release` rather than through a call every type would answer. A
// blanket is what made a container free its buffer and leak everything the elements held, picked
// per binary and reported nowhere (docs/known-issues.md).

pub fn release(value: move $T) {
    #if !type_info(T).copyable {
        value.deinit()
    }
}

// A zero-size field that makes the type holding it non-copyable: for a value that carries a release
// obligation but owns no storage to mark `owned`, such as a drain.
pub type NoCopy = struct {
    owned __marker: ()
}

pub fn no_copy() NoCopy {
    return .{ __marker = () }
}

// Nothing to release: the holder's own `deinit` meets the obligation, and the marker ends here.
pub fn deinit(self: move NoCopy) {
    leak(self)
}

// Release an owned closure (RFC-045): run the defers its body's top scope reached, last first, and
// end its frame. One declaration per arity; the compiler supplies the body.
#intrinsic
pub fn deinit(self: move $F) where F: owned fn() $R {}

#intrinsic
pub fn deinit(self: move $F) where F: owned fn($A) $R {}

#intrinsic
pub fn deinit(self: move $F) where F: owned fn($A, $B) $R {}

#intrinsic
pub fn deinit(self: move $F) where F: owned fn($A, $B, $C) $R {}

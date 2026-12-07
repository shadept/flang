// std.io.types - the vocabulary the io modules share.
//
// A leaf module with no dependencies and no syscalls. It exists because `FileKind`, `FileInfo`,
// `FsError` and `IoError` are named by the io modules and by the internal ones beneath them, which
// cannot import the others without a cycle. Putting the shared types below everything breaks the
// knot.
//
// It is also the module a *caller* imports when it needs to NAME one of these types - a signature,
// an annotation, a struct literal, or a qualified variant (`FileKind.Dir`). Imports are flat, so
// naming a type means importing the module that declares it; the io modules do not re-export it,
// because the same argument would make every module returning `Result` re-export std.result.
// Matching (`kind match { Dir => ... }`) needs no import at all, and inference covers a value that
// only passes through.

pub type FileKind = enum {
    File
    Dir
    Symlink
    Other
}

pub type FileInfo = struct {
    kind: FileKind
    size: u64
}

// The one error enum the OS speaks. `std.io.file` and `std.io.dir` translate it into their own
// narrower types; nothing else re-derives it from errno.
//
// Order matters: these tag values are wired into internal/fs.c (FS_* constants). Appending is safe;
// inserting or reordering is not.
pub type FsError = enum {
    NotFound
    PermissionDenied
    NotADirectory
    NameTooLong
    NotSupported
    InvalidArgument
    IOError
    AlreadyExists
    NotEmpty
}

// Why a stream operation failed: one tag per failure a caller can act on, and `Other` with the OS
// error number for the rest. Every stream reports it, so code written over any stream matches one
// set of tags.
//
// Order matters: these tag values are wired into internal/stream.c. Appending before `Other` needs
// the same change there.
pub type IoError = enum {
    // The task's scope was cancelled while the operation waited.
    Cancelled
    NotFound
    PermissionDenied
    AlreadyExists
    NameTooLong
    AddrInUse
    AddrNotAvailable
    InvalidAddress
    ConnectionRefused
    ConnectionReset
    // The other end of the stream is closed and takes no more bytes.
    BrokenPipe
    InvalidArgument
    // The bytes read are not valid in the stream's text encoding.
    InvalidText
    // The data passed the limit the caller set.
    TooLarge
    // The stream ended before the operation had what it needed.
    UnexpectedEnd
    // Any other OS failure, carrying its error number.
    Other(i32)
}

pub fn is_kind_dir(k: FileKind) bool {
    return k match {
        Dir => true
        _ => false
    }
}

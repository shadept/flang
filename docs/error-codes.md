# FLang Compiler Error Codes

This document provides a comprehensive reference for all compiler error codes used in FLang. Error codes follow the
pattern `EXXXX` where `XXXX` is a four-digit number indicating the compiler phase and error type.

## Error Code Numbering Scheme

FLang uses a custom sequential numbering system organized by compiler phase:

- **E0XXX**: CLI and infrastructure errors (module loading, C compiler invocation)
- **E1XXX**: Frontend errors (lexing, parsing, syntax)
- **E2XXX**: Semantic analysis errors (type checking, name resolution, control flow)
- **E3XXX**: Code generation errors (FIR lowering, C code generation)
- **W1XXX**: Code quality warnings (unused variables, dead code)
- **W2XXX**: Semantic analysis warnings (deprecation, suspicious patterns)
- **I2XXX**: Semantic analysis notes (valid source with a redundant part)

Within each category, error codes are assigned sequentially starting from E0001, E1001, E2001, E3001, etc. This ensures
no gaps and no bias in numbering.

---

## E0XXX: CLI and Infrastructure Errors

### E0000: Internal CLI Error

**Category**: CLI
**Severity**: Error

#### Description

A catch-all error code for CLI and infrastructure failures that don't fit other categories. This includes:

- No functions found in any module
- C compiler configuration missing
- C compiler invocation failure

#### Example

```
error[E0000]: No functions found in any module
error[E0000]: C compiler (gcc) failed: ...
```

#### Solution

Check that your source files contain at least one function and that a C compiler is available on your system.

---

### E0001: Module Not Found

**Category**: Module Loading
**Severity**: Error

#### Description

An `import` statement referenced a module that could not be found in the standard library or project directory.

#### Example

```flang
import nonexistent.module  // ERROR: cannot find module `nonexistent.module`
```

#### Solution

Check that the module path is correct and that the file exists under stdlib or the project directory.

---

### E0002: Circular Import

**Category**: Module Loading
**Severity**: Error

#### Description

A module attempted to import itself, creating a circular dependency.

#### Example

```flang
// In file mymodule.f
import mymodule  // ERROR: module imports itself
```

#### Solution

Remove the self-import or restructure your module dependencies.

---

## E1XXX: Frontend Errors (Lexing & Parsing)

### E1001: Unexpected Token

**Category**: Parsing
**Severity**: Error

#### Description

An unexpected token was encountered in the current parsing context. The diagnostic includes the found token and the context when available.

#### Example

```flang
pub fn main() i32 {
    let x: i32 = 42;  // ERROR: unexpected token `;` (semicolons not required)
    return x
}
```

#### Solution

Remove the unexpected token or check the syntax:

```flang
pub fn main() i32 {
    let x: i32 = 42  // OK: no semicolon
    return x
}
```

---

### E1002: Expected Token Mismatch

**Category**: Parsing
**Severity**: Error

#### Description

The parser expected a specific token but found a different one. This commonly occurs with missing delimiters or keywords.

#### Example

```flang
pub fn main() i32 {
    let x: i32 = 42  // ERROR: expected `}`, found end of file
    return x
// Missing closing brace
```

#### Solution

Add the expected token:

```flang
pub fn main() i32 {
    let x: i32 = 42
    return x
}  // OK: closing brace present
```

---

### E1004: Invalid Array Length

**Category**: Parsing / Types
**Severity**: Error

#### Description

An array type like `[T; N]` used a non-integer length `N`.

#### Example

```flang
pub fn main() i32 {
    let arr: [i32; "five"] = [1, 2, 3, 4, 5]  // ERROR: array length must be an integer
    return 0
}
```

#### Solution

Use an integer literal for the array length:

```flang
pub fn main() i32 {
    let arr: [i32; 5] = [1, 2, 3, 4, 5]  // OK: integer length
    return 0
}
```

---

### E1005: Invalid Array Repeat Count

**Category**: Parsing / Literals
**Severity**: Error

#### Description

An array repeat literal like `[value; count]` used a non-integer repeat `count`.

#### Example

```flang
pub fn main() i32 {
    let arr: [i32; 5] = [0; "five"]  // ERROR: repeat count must be an integer
    return 0
}
```

#### Solution

Use an integer literal for the repeat count:

```flang
pub fn main() i32 {
    let arr: [i32; 5] = [0; 5]  // OK: integer repeat count
    return 0
}
```

---

### E1006: Break Outside Loop

`break` can only appear inside a `loop`, `for` or `while` body. A lambda body is outside every enclosing loop.

```flang
pub fn main() i32 {
    break  // E1006: break can only be used inside loop/for
    return 0
}
```

---

### E1007: Continue Outside Loop

`continue` can only appear inside a `loop`, `for` or `while` body. A lambda body is outside every enclosing loop.

```flang
pub fn main() i32 {
    continue  // E1007: continue can only be used inside loop/for
    return 0
}
```

---

### E1010: Parentheses Around `for` Header

The `for` header takes no parentheses. `for x in xs { ... }` is the only form (RFC-006).

```flang
pub fn main() i32 {
    for (i in 0..5) {       // E1010: parentheses around the `for` header are not allowed
        return i
    }
    return 0
}
```

#### Solution

Drop the parens: `for i in 0..5 { ... }`. Parens around `if` and `while` headers remain valid because they parenthesize the condition expression itself, not the keyword form.

---

### E1020: Invalid Interpolation Prefix

`$` in expression position must be immediately followed by `"`, `(`, or an identifier to form a string interpolation (RFC-004). Anything else is a syntax error.

```flang
pub fn main() i32 {
    let bad = $123"bad"  // E1020: expected `"`, `(`, or identifier after `$`
    return 0
}
```

#### Solution

Write one of the valid forms: `$"..."`, `$(args)"..."`, or `$ident"..."`. No whitespace is allowed between `$` and its suffix.

---

### E1021: Missing Opening Quote in Interpolation

After `$ident` or `$(args)`, the next token must be `"` with no intervening whitespace. This diagnoses cases where the interpolation prefix is not followed by a string.

```flang
pub fn main() i32 {
    let sb = string_builder()
    $sb 42            // E1021: expected `"` to begin interpolated string
    return 0
}
```

---

### E1022: Unterminated Interpolation Hole

A `{expr...` inside an interpolated string was not closed with `}`.

```flang
pub fn main() i32 {
    let name = "x"
    let bad = $"{name"   // E1022: expected `}` to close interpolation hole
    return 0
}
```

---

### E1023: Unexpected Token in Interpolated String

The lexer produced a token that isn't a segment, hole-start, or string-end inside an interpolation. Usually caused by a bare `}` in a segment (use `}}` to emit a literal `}`).

---

### E1024: Unterminated Interpolated String

An interpolated string ran to EOF without a closing `"`.

```flang
pub fn main() i32 {
    let bad = $"hello   // E1024: unterminated interpolated string
    return 0
}
```

---

## E2XXX: Semantic Analysis Errors

### E2001: Cannot Infer Type

**Category**: Type Inference
**Severity**: Error

#### Description

The compiler cannot infer the type of a variable because it has a compile-time type (`comptime_int` or `comptime_float`)
that must be resolved to a concrete type. Type annotations are required.

#### Example

```flang
pub fn main() i32 {
    let x = 42  // ERROR: cannot infer type, variable has comptime type `comptime_int`
    return x
}
```

#### Solution

Add an explicit type annotation:

```flang
pub fn main() i32 {
    let x: i32 = 42  // OK: explicit type annotation
    return x
}
```

#### Also emitted for

- An unsuffixed numeric literal that no context ever pins (both compilers; the self-hosted checker reports it in a post-inference sweep).
- A generic call site whose type arguments cannot be inferred — the self-hosted checker reports `cannot infer the type arguments of generic function ...` at the call span (the reference instead skips the specialization silently and fails later at symbol validation).
- A generic instantiation chain deeper than 64 (infinitely recursive polymorphism), self-hosted checker only.

---

### E2002: Mismatched Types

**Category**: Type Checking
**Severity**: Error

#### Description

A value of one type was provided where a different type was expected. This is the most common type error and can occur
in many contexts:

- Variable initialization
- Function return values
- Binary operations
- Comparisons
- If/else branches
- Assignments

#### Examples

**Variable Initialization:**

```flang
let x: i32 = "hello"  // ERROR: expected `i32`, found `String`
```

**Function Return:**

```flang
pub fn getNumber() i32 {
    return "not a number"  // ERROR: expected `i32`, found `String`
}
```

**Binary Operations:**

```flang
let result: i32 = 10 + "hello"  // ERROR: cannot apply operator to `i32` and `String`
```

**If Conditions:**

```flang
if (42) {  // ERROR: expected `bool`, found `comptime_int`
    // ...
}
```

**If/Else Branches:**

```flang
let x: i32 = if (true) 10 else "hello"  // ERROR: branches have incompatible types
```

**Range Bounds:**

```flang
for (i in "start".."end") {  // ERROR: range bounds must be integers
    // ...
}
```

#### Solution

Ensure types match:

```flang
let x: i32 = 42  // OK: types match
let s: String = "hello"  // OK: types match
if (true) { ... }  // OK: boolean condition
```

---

### E2003: Cannot Find Type in Scope

**Category**: Name Resolution
**Severity**: Error

#### Description

A type name was used but no type with that name exists in the current scope. This typically occurs when:

- The type name is misspelled
- The type hasn't been imported. Imports are not transitive: a type from a module that only an imported
  module imports is not visible, and the message names the module to import
- The type doesn't exist

#### Example

```flang
pub fn main() MyCustomType {  // ERROR: cannot find type `MyCustomType` in this scope
    return 0
}
```

#### Solution

Use a valid type name:

```flang
pub fn main() i32 {  // OK: i32 is a built-in type
    return 0
}
```

Or import the type if it's in another module:

```flang
import mylib.types

pub fn main() MyCustomType {
    // ...
}
```

---

### E2004: Cannot Find Value in Scope

**Category**: Name Resolution
**Severity**: Error

#### Description

A variable, function, or value name was used but no value with that name exists in the current scope. This occurs when:

- The name is misspelled
- The variable hasn't been declared
- The function hasn't been defined or imported
- A `$"..."` literal is used in a module that does not see `std.string_builder` (a stdlib module, which has no prelude, imports it itself)
- The name is out of scope
- A UFCS method call uses a function name that doesn't exist
- `_` is read as a value: a `_` lambda parameter has no name to read it by (`` `_` discards a value and cannot be read ``)

#### Examples

**Undefined Variable:**

```flang
pub fn main() i32 {
    return x  // ERROR: cannot find value `x` in this scope
}
```

**Undefined Function:**

```flang
pub fn main() i32 {
    return getNumber()  // ERROR: cannot find function `getNumber` in this scope
}
```

**UFCS Method Not Found:**

```flang
struct Fba {
    data: i32
}

pub fn main() i32 {
    const fba: Fba = .{ data = 42 }
    return fba.nonexistent()  // ERROR: function `nonexistent` does not exist
}
```

#### Solution

**For variables**, declare them first:

```flang
pub fn main() i32 {
    let x: i32 = 42
    return x  // OK: x is declared
}
```

**For functions**, define or import them:

```flang
pub fn getNumber() i32 {
    return 42
}

pub fn main() i32 {
    return getNumber()  // OK: getNumber is defined
}
```

**For UFCS methods**, define a function with the receiver type as the first parameter:

```flang
struct Fba {
    data: i32
}

fn getData(self: &Fba) i32 {
    return self.data
}

pub fn main() i32 {
    const fba: Fba = .{ data = 42 }
    return fba.getData()  // OK: getData(&Fba) is defined
}
```

---

### E2005: Variable Already Declared

**Category**: Name Resolution
**Severity**: Error

#### Description

A variable was declared twice in the same scope with the same name. Each variable name can only be declared once per
scope.

The same code reports two type declarations of one name in one module, one block, or one struct or
enum body (RFC-046). An inner scope may shadow an outer declaration; only the same scope is an error.

#### Example

```flang
pub fn main() i32 {
    let x: i32 = 10
    let x: i32 = 20  // ERROR: variable `x` is already declared
    return x
}
```

#### Solution

Use different names or use assignment instead of re-declaration:

```flang
pub fn main() i32 {
    let x: i32 = 10
    x = 20  // OK: assignment, not declaration
    return x
}
```

Or use different names:

```flang
pub fn main() i32 {
    let x: i32 = 10
    let y: i32 = 20  // OK: different name
    return x + y
}
```

---

### E2006: Reference to a Function Type (retired)

Retired by RFC-037. A `&fn(...)` or `&#foreign fn(...)` is an ordinary reference to storage holding
a function value, such as one slot of an array of callbacks. `break` outside a loop is E1006.

---

### E2007: Continue Statement Outside Loop

**Category**: Control Flow
**Severity**: Error

#### Description

A `continue` statement was used outside of a loop context. The `continue` statement can only be used inside `for` loops
to skip to the next iteration.

#### Example

```flang
pub fn main() i32 {
    continue  // ERROR: `continue` statement outside of loop
    return 0
}
```

#### Solution

Remove the `continue` statement or move it inside a loop:

```flang
pub fn main() i32 {
    for (i in 0..10) {
        if (i == 2) {
            continue  // OK: inside loop
        }
        // ...
    }
    return 0
}
```

---

### E2008: Range Expression Outside Loop

**Category**: Control Flow
**Severity**: Error

#### Description

A range expression (`a..b`) was used outside of a `for` loop context. Range expressions are currently only supported as
the iterable in `for` loops.

#### Example

```flang
pub fn main() i32 {
    let x: i32 = 0..10  // ERROR: range expressions can only be used in for loops
    return x
}
```

#### Solution

Use range expressions only in `for` loops:

```flang
pub fn main() i32 {
    for (i in 0..10) {  // OK: range in for loop
        // ...
    }
    return 0
}
```

---

### E2009: For Loop Only Supports Ranges

**Category**: Control Flow / Iterators
**Severity**: Error

#### Description

A `for` loop attempted to iterate over a non-range expression. Currently, FLang only supports range expressions (`a..b`)
as the iterable in `for` loops. Support for iterating over other types (arrays, slices, custom iterators) will be added
in future milestones.

#### Example

```flang
pub fn main() i32 {
    let list: i32 = 42
    for (x in list) {  // ERROR: for loops currently only support range expressions
        // ...
    }
    return 0
}
```

#### Solution

Use a range expression:

```flang
pub fn main() i32 {
    for (i in 0..10) {  // OK: range expression
        // ...
    }
    return 0
}
```

---

### E2010: Assignment to Undeclared Variable

**Category**: Name Resolution
**Severity**: Error

#### Description

An assignment was attempted to a variable that has not been declared with `let`. In FLang, variables must be declared
before they can be assigned to.

#### Example

```flang
pub fn main() i32 {
    x = 42  // ERROR: cannot assign to `x` because it is not declared
    return x
}
```

#### Solution

Declare the variable first with `let`:

```flang
pub fn main() i32 {
    let x: i32 = 0
    x = 42  // OK: x was declared above
    return x
}
```

---

### E2011: No Matching Function Signature

**Category**: Type Checking
**Severity**: Error

#### Description

A function call could not be resolved because no function with the given name accepts the provided argument types. This
can happen for several reasons:

- **Argument count mismatch**: The function exists but expects a different number of arguments
- **Argument type mismatch**: The function exists with the right number of parameters, but one or more argument types
  don't match the expected parameter types
- **UFCS receiver type mismatch**: A method call syntax `obj.method()` was used, but no function `method` exists that
  accepts `obj`'s type (or a reference to it) as its first parameter
- **Field is not callable**: A method call syntax `obj.method()` was used, but `method` is a field of the struct, not
  a function type

When a function exists with the correct argument count but type mismatch, the error highlights the specific mismatched
argument with the expected and actual types.

#### Examples

**Argument count mismatch:**

```flang
pub fn add(a: i32, b: i32) i32 {
    return a + b
}

pub fn main() i32 {
    return add(10)  // ERROR: no function `add` found for arguments `(comptime_int)`
}
```

**Argument type mismatch:**

```flang
fn takes_i32(x: i32) i32 {
    return x
}

fn apply(f: fn(i64) i64, x: i64) i64 {
    return f(x)
}

pub fn main() i32 {
    let result = apply(takes_i32, 10)  // ERROR: mismatched types
                    // ^^^^^^^^^ expected `fn(i64) i64`, found `fn(i32) i32`
    return 0
}
```

**UFCS receiver type mismatch:**

```flang
struct Fba {
    data: i32
}

fn allocator(x: &i32) i32 {
    return x.*
}

pub fn main() i32 {
    const fba: Fba = .{ data = 42 }
    return fba.allocator()  // ERROR: mismatched types
        // ^^^ expected `&i32`, found `Fba`
}
```

**Field is not callable:**

```flang
struct Fba {
    allocator: i32
}

pub fn main() i32 {
    const fba: Fba = .{ allocator = 42 }
    return fba.allocator()  // ERROR: `allocator` is a field of `Fba`, not a method
                            // ^^^^^^^^^^^^^^^ has type `i32` which is not callable
}
```

#### Solution

For argument count mismatch, provide the correct number of arguments:

```flang
pub fn add(a: i32, b: i32) i32 {
    return a + b
}

pub fn main() i32 {
    return add(10, 5)  // OK: correct number of arguments
}
```

For type mismatch, ensure the argument types match the function signature:

```flang
fn takes_i64(x: i64) i64 {
    return x
}

fn apply(f: fn(i64) i64, x: i64) i64 {
    return f(x)
}

pub fn main() i32 {
    let result = apply(takes_i64, 10)  // OK: function type matches
    return 0
}
```

For UFCS receiver mismatch, define a function with the correct receiver type:

```flang
struct Fba {
    data: i32
}

fn allocator(self: &Fba) i32 {
    return self.data
}

pub fn main() i32 {
    const fba: Fba = .{ data = 42 }
    return fba.allocator()  // OK: allocator(&Fba) is defined
}
```

For non-callable fields, access the field directly or use a function type:

```flang
struct Fba {
    allocator: i32
}

pub fn main() i32 {
    const fba: Fba = .{ allocator = 42 }
    return fba.allocator  // OK: accessing field value directly
}
```

---

### E2012: Cannot Dereference Non-Reference Type

**Category**: Type Checking / Pointers
**Severity**: Error

#### Description

An attempt was made to dereference a value that is not a reference type. The dereference operator (`.*`) can only be
applied to reference types (`&T` or `&T?`).

#### Example

```flang
pub fn main() i32 {
    let x: i32 = 42
    return x.*  // ERROR: cannot dereference non-reference type, expected `&T` or `&T?`, found `i32`
}
```

#### Solution

Only dereference reference types:

```flang
pub fn main() i32 {
    let x: i32 = 42
    let ptr: &i32 = &x
    return ptr.*  // OK: ptr is a reference type
}
```

---

### E2013: Type Not Found

**Category**: Type Checking
**Severity**: Error

#### Description

This error occurs when the compiler expects a specific type to be present, but it cannot be found in the current scope. This is most common when using string literals, which require the `String` type from `core.string`.

#### Example

```flang
pub fn main() i32 {
    let s: String = "hello"  // ERROR: String type not found, make sure to import core/string
    return 0
}
```

#### Solution

Import the missing type:

```flang
import core.string

pub fn main() i32 {
    let s: String = "hello"  // OK: String type is imported
    return s.len
}
```

---

### E2014: Field Access Error

**Category**: Type Checking / Structs
**Severity**: Error

#### Description

This error occurs when attempting to access a field that doesn't exist on a type, or when attempting to access a field on a non-struct type.

#### Examples

**Non-existent Field:**

```flang
struct Point {
    x: i32,
    y: i32
}

pub fn main() i32 {
    let p: Point = Point { x: 10, y: 20 }
    return p.z  // ERROR: no field `z` on type `Point`
}
```

**Access on Non-struct Type:**

```flang
pub fn main() i32 {
    let x: i32 = 42
    return x.field  // ERROR: cannot access field on non-struct type `i32`
}
```

#### Solution

Ensure the field exists on the type being accessed, or that the type is a struct.

---

### E2015: Intrinsic Requires Exactly One Type Argument

**Category**: Compiler Intrinsics
**Severity**: Error

#### Description

The `size_of` or `align_of` intrinsic was called with an incorrect number of arguments. These intrinsics require exactly one type argument.

#### Example

```flang
#foreign fn size_of(t: Type($T)) usize

pub fn main() i32 {
    let size: usize = size_of()  // ERROR: `size_of` requires exactly one type argument
    return size as i32
}
```

#### Solution

Pass exactly one type argument:

```flang
#foreign fn size_of(t: Type($T)) usize

pub fn main() i32 {
    let size: usize = size_of(i32)  // OK: one type argument
    return size as i32
}
```

---

### E2016: Intrinsic Argument Must Be Type Name

**Category**: Compiler Intrinsics
**Severity**: Error

#### Description

The `size_of` or `align_of` intrinsic requires a type name as its argument, not an expression or variable.

#### Example

```flang
#foreign fn size_of(t: Type($T)) usize

pub fn main() i32 {
    let x: i32 = 42
    let size: usize = size_of(x)  // ERROR: `size_of` argument must be a type name
    return size as i32
}
```

#### Solution

Pass a type name, not a variable or expression:

```flang
#foreign fn size_of(t: Type($T)) usize

pub fn main() i32 {
    let size: usize = size_of(i32)  // OK: i32 is a type name
    return size as i32
}
```

---

### E2017: No Operator Implementation

**Category**: Type Checking / Operators
**Severity**: Error

#### Description

A binary operator was used on types that do not have an operator function implementation. In FLang, operators like `+`, `-`, `*`, etc. are desugared to function calls (`op_add`, `op_sub`, `op_mul`, etc.). This error occurs when:

- Using an operator on custom struct types without defining the corresponding `op_*` function
- The operator function exists but doesn't match the operand types

#### Example

```flang
struct Point {
    x: i32,
    y: i32
}

pub fn main() i32 {
    let a: Point = Point { x = 1, y = 2 }
    let b: Point = Point { x = 3, y = 4 }
    let c: Point = a + b  // ERROR: cannot apply binary operator `+` to types `Point` and `Point`
    return 0
}
```

#### Solution

Define the operator function for your type:

```flang
struct Point {
    x: i32,
    y: i32
}

fn op_add(a: Point, b: Point) Point {
    return Point { x = a.x + b.x, y = a.y + b.y }
}

pub fn main() i32 {
    let a: Point = Point { x = 1, y = 2 }
    let b: Point = Point { x = 3, y = 4 }
    let c: Point = a + b  // OK: op_add is defined for Point
    return c.x + c.y
}
```

#### Operator Function Names

| Operator | Function Name |
|----------|---------------|
| `+`      | `op_add`      |
| `-`      | `op_sub`      |
| `*`      | `op_mul`      |
| `/`      | `op_div`      |
| `%`      | `op_mod`      |
| `==`     | `op_eq`       |
| `!=`     | `op_ne`       |
| `<`      | `op_lt`       |
| `>`      | `op_gt`       |
| `<=`     | `op_le`       |
| `>=`     | `op_ge`       |

---

### E2018: Struct Construction - Invalid Target

**Category**: Type Checking / Structs
**Severity**: Error

#### Description

This error occurs when attempting to construct a value as a struct, but the target type is not a struct, or when an anonymous struct literal is used without a target type that can be inferred.

#### Example

```flang
let x: i32 = i32 { value: 42 } // ERROR: i32 is not a struct
```

#### Solution

Ensure the target type is a struct, or provide a type annotation for anonymous struct literals.

---

### E2019: Struct Construction - Missing Fields / Missing Type Arguments

**Category**: Type Checking / Structs
**Severity**: Error

#### Description

This error occurs when a struct construction is missing one or more required fields, or when a generic struct is constructed by name without its type arguments (`Pair { ... }` where `Pair` takes `T` — write `Pair(i64) { ... }`, or use the anonymous `.{ ... }` form to infer them). Both compilers report the generic-arguments case.

#### Example

```flang
struct Point { x: i32, y: i32 }
let p = Point { x: 10 } // ERROR: missing field `y`
```

#### Solution

Provide all required fields in the struct literal.

---

### E2020: Invalid Cast

Category: Type Checking / Casts
Severity: Error

Description:
An explicit cast `expr as Type` was used where the compiler cannot prove a valid conversion under the language's casting
rules.

Examples:

```flang
let p: &i32 = &x
let y: String = p as String  // ERROR: invalid cast `&i32` to `String`

type Month = enum { January = 1, December = 12 }
let m = 13 as Month          // ERROR: no variant of this enum has the tag `13`
```

Solution:
Use a valid cast pair (e.g., integer↔integer, `&T`↔`&U`, `&T`↔`usize`, `String`↔`u8[]`) or change the
types/representation to match.

---

### E2021: Type Not Iterable

Category: Iterator Protocol
Severity: Error

Description:
A `for` loop attempted to iterate over a type that doesn't implement the iterator protocol (no `iter` function found).

The iterator protocol requires a function with signature `fn iter(collection: &T) StateType` where `StateType` is any
struct.

Examples:

```flang
struct NoIterator {
    value: i32
}

pub fn main() i32 {
    let x: NoIterator = .{ value = 42 }
    for (i in x) {  // ERROR E2021: type `NoIterator` cannot be iterated (no `iter` function)
        return i
    }
    return 0
}
```

Solution:
Implement the iterator protocol by defining `iter` and `next` functions for the type:

```flang
fn iter(x: &NoIterator) NoIterator {
    return *x
}

fn next(x: &NoIterator) i32? {
    // ... return next element or null
}
```

---

### E2022: No Matching iter Function

Category: Iterator Protocol
Severity: Error

Description:
An `iter` function exists, but none of its overloads match the signature `fn iter(&T)` for the iterable type `T`.

Examples:

```flang
struct MyType { value: i32 }

fn iter(x: MyType) MyType {  // Wrong: takes MyType, not &MyType
    return x
}

for (i in my_val) { }  // ERROR E2022: no `iter(&MyType)` found
```

Solution:
Ensure the `iter` function takes a reference to the collection type:

```flang
fn iter(x: &MyType) MyType {  // Correct: takes &MyType
    return *x
}
```

---

### E2023: Iterator State Missing next Function

Category: Iterator Protocol
Severity: Error

Description:
The `iter` function returns a state type, but no `next` function exists for that state type.

Examples:

```flang
struct MyType { value: i32 }

fn iter(x: &MyType) MyType {
    return *x
}

// Missing: fn next(state: &MyType) Element?

for (i in my_val) { }  // ERROR E2023: type `MyType` has no `next` method
```

Solution:
Implement the `next` function for the iterator state:

```flang
fn next(state: &MyType) i32? {
    if (state.value == 0) return null
    let val = state.value
    state.value = state.value - 1
    return val
}
```

---

### E2024: No Matching next Function

Category: Iterator Protocol
Severity: Error

Description:
A `next` function exists, but none of its overloads match the signature `fn next(&StateType)` for the iterator state
type.

Examples:

```flang
struct MyType { value: i32 }

fn iter(x: &MyType) MyType { return *x }

fn next(state: MyType) i32? {  // Wrong: takes MyType, not &MyType
    return state.value
}

for (i in my_val) { }  // ERROR E2024: no `next(&MyType)` found
```

Solution:
Ensure the `next` function takes a reference to the state type:

```flang
fn next(state: &MyType) i32? {  // Correct: takes &MyType
    return state.value
}
```

---

### E2025: next Must Return Option Type

Category: Iterator Protocol
Severity: Error

Description:
The `next` function must return an Option type (`T?` or `Option(T)`), but it returns a different type.

Examples:

```flang
struct MyType { value: i32 }

fn iter(x: &MyType) MyType { return *x }

fn next(state: &MyType) i32 {  // Wrong: returns i32, not i32?
    return state.value
}

for (i in my_val) { }  // ERROR E2025: found `i32`, expected `Option(T)`
```

Solution:
Return an Option type from `next`:

```flang
fn next(state: &MyType) i32? {  // Correct: returns i32?
    if (state.value == 0) return null
    return state.value
}
```

---

### E2026: Empty Array Inference

**Category**: Type Checking / Arrays
**Severity**: Error

#### Description

This error occurs when the compiler cannot infer the element type of an empty array literal.

#### Example

```flang
let x = [] // ERROR: cannot infer type of empty array literal
```

#### Solution

Add a type annotation:

```flang
let x: i32[] = [] // OK
```

---

### E2027: Invalid Array Index Type

**Category**: Type Checking / Arrays
**Severity**: Error

#### Description

This error occurs when attempting to index into an array or slice with a non-integer value.

#### Example

```flang
let x = [1, 2, 3]
let val = x["0"] // ERROR: array index must be an integer
```

#### Solution

Use an integer for indexing.

---

### E2028: Non-indexable Type / Index Type Mismatch

**Category**: Type Checking
**Severity**: Error

#### Description

This error occurs in two situations:

1. **Type not indexable**: The index operator `[]` was used on a type that doesn't support indexing — it is not an array, slice, or a type with an `op_index` function defined.
2. **Index type mismatch**: The type supports indexing (has `op_index` or `op_set_index`), but the index expression has the wrong type. The error message lists the accepted index types.

#### Examples

**Type not indexable:**

```flang
let x: i32 = 42
let val = x[0] // ERROR: type `i32` does not support indexing
               // hint: define `op_index` to enable indexing
```

**Index type mismatch:**

```flang
import std.string

pub fn main() i32 {
    let s: String = "hello"
    let c = s[0 as isize]  // ERROR: type `String` cannot be indexed by value of type `isize`
                            // hint: expected `usize`
    return 0
}
```

#### Solution

For types that don't support indexing, define `op_index` (and optionally `op_set_index`) for your type. For index type mismatches, use the correct index type as listed in the error hint.

---

### E2029: Integer Literal Out of Range

**Category**: Type Checking
**Severity**: Error

#### Description

An integer literal value exceeds the valid range for the target type it was inferred to. This commonly occurs when:

- A literal value is used in a context that requires a smaller integer type
- An array with comptime_int elements is passed to a function expecting a slice of a smaller type

A negated literal counts with its sign: `-3` at any unsigned type (`let b: u64 = -3`) is out of range,
while `-128i8` and `let s: i64 = -3` are fine.

#### Examples

```flang
fn takes_u8(x: u8) {}

pub fn main() i32 {
    takes_u8(256)  // ERROR: 256 > 255 (u8 max)
    return 0
}
```

```flang
fn takes_slice(s: u8[]) usize { return s.len }

pub fn main() i32 {
    let arr = [256; 10]
    takes_slice(arr)  // ERROR: array element 256 out of range for u8
    return 0
}
```

#### Solution

Use a value within the valid range or explicitly cast to a larger type:

```flang
fn takes_u8(x: u8) {}

pub fn main() i32 {
    takes_u8(255)  // OK: 255 is within u8 range
    return 0
}
```

```flang
fn takes_i32_slice(s: i32[]) usize { return s.len }

pub fn main() i32 {
    let arr = [256; 10]
    takes_i32_slice(arr)  // OK: 256 fits in i32
    return 0
}
```

---

### E2030: Match on Non-Enum Type

**Category**: Pattern Matching
**Severity**: Error

#### Description

A `match` expression was used on a value that is not an enum type. Match expressions in FLang only support enum types.

#### Example

```flang
struct Point { x: i32, y: i32 }

pub fn main() i32 {
    let p: Point = .{ x = 10, y = 20 }
    return p match {  // ERROR: match requires an enum type, found `Point`
        Point => 0
    }
}
```

#### Solution

Use match expressions only with enum types. For structs, use field access or destructuring.

---

### E2031: Non-Exhaustive Match

**Category**: Pattern Matching
**Severity**: Error

#### Description

A match expression does not cover all variants of an enum and has no `else` clause to handle remaining cases.

#### Example

```flang
enum Value {
    None
    Some(i32)
    Error(i32)
}

pub fn main() i32 {
    let v: Value = Value.Some(5)
    return v match {  // ERROR: non-exhaustive match, missing variants: Error
        None => 0,
        Some(x) => x
    }
}
```

#### Solution

Either add the missing variants or add an `else` clause:

```flang
return v match {
    None => 0,
    Some(x) => x,
    Error(e) => e  // OK: all variants covered
}
// OR
return v match {
    None => 0,
    Some(x) => x,
    else => -1  // OK: else handles remaining cases
}
```

---

### E2032: Match Pattern Arity Mismatch

**Category**: Pattern Matching
**Severity**: Error

#### Description

A match pattern has a different number of bindings than the enum variant expects.

#### Example

```flang
enum Point {
    Origin
    Coordinate(i32, i32)
}

pub fn main() i32 {
    let p: Point = Point.Coordinate(10, 20)
    return p match {
        Origin => 0,
        Coordinate(x) => x  // ERROR: expected 2 bindings, found 1
    }
}
```

#### Solution

Provide the correct number of bindings:

```flang
return p match {
    Origin => 0,
    Coordinate(x, y) => x + y  // OK: 2 bindings for 2-field variant
}
```

---

### E2034: Duplicate Enum Variant Name

**Category**: Type Checking / Enums
**Severity**: Error

#### Description

An enum definition contains multiple variants with the same name.

#### Example

```flang
enum Status {
    Ok
    Error
    Ok  // ERROR: variant names must be unique within an enum
}
```

#### Solution

Use unique names for each variant:

```flang
enum Status {
    Ok
    Error
    Success  // OK: unique name
}
```

---

### E2035: Recursive Type Without Indirection

**Category**: Type Checking / Enums
**Severity**: Error

#### Description

A struct field or enum variant payload contains its own type by value, directly or through a chain of other types.
This would create an infinitely-sized type. The message names the member that closes the loop.

Detection cuts the cycle rather than only reporting it: the offending member's type becomes the poison type, so the
definition is finite for every pass that runs afterwards and no later walk needs a cycle guard of its own. The rest of
the type still checks, and reading the cut member produces no further diagnostic.

One cycle reports once, on the declaration that closes it - which is the last one of the cycle in declaration order.
`A` containing `B` containing `A` reports whichever of the two is written second.

#### Example

```flang
type Bad = enum {
    Value(i32)
    Recursive(Bad)  // ERROR: recursive types must use references
}
```

```
error[E2035]: recursive type `Bad` has infinite size - variant `Recursive` reaches back to it; break the cycle with a reference
```

#### Solution

Use a reference (`&`) or nullable reference (`&?`) for recursive types:

```flang
type Good = enum {
    Value(i32)
    Recursive(&Good)  // OK: reference provides indirection
}
```

---

### E2036: Cyclic Type Alias

**Category**: Type Aliases
**Severity**: Error

#### Description

A transparent type alias (`type Name = ...`) transitively references itself, so its body cannot be resolved.

#### Example

```flang
type A = B
type B = A   // ERROR: cyclic type alias `A`
```

#### Solution

Break the cycle. If you need self-referential structure, use a `struct` or `enum` (which introduce nominal identity and can host `&Self` references safely), not a transparent alias.

---

### E2037: Unknown Enum Variant

**Category**: Pattern Matching
**Severity**: Error

#### Description

A match pattern references an enum variant that does not exist in the matched enum type.

#### Example

```flang
enum Color {
    Red
    Green
    Blue
}

pub fn main() i32 {
    let c: Color = Color.Red
    return c match {
        Red => 1,
        Yellow => 2  // ERROR: no variant `Yellow` in enum `Color`
    }
}
```

#### Solution

Use only valid variant names from the enum definition.

---

### E2070: Unknown Source Generator

**Category**: Source Generators
**Severity**: Error

#### Description

A source generator invocation referenced a generator name that has not been defined with `#define`.

#### Example

```flang
#nonexistent(Foo)  // ERROR: unknown source generator `nonexistent`
```

#### Solution

Define the generator with `#define(name, ...)` before invoking it, or check for typos in the generator name.

---

### E2071: Source Generator Argument Count Mismatch

**Category**: Source Generators
**Severity**: Error

#### Description

A source generator was invoked with a different number of arguments than its definition expects.

#### Example

```flang
#define(make_fn, Name: Ident, T: Type) {
    fn #(Name)() #(T) { return 0 }
}

#make_fn(foo)  // ERROR: expects 2 arguments, got 1
```

#### Solution

Provide the correct number of arguments matching the generator's parameter list.

---

### E2072: Source Generator Argument Kind Mismatch

**Category**: Source Generators
**Severity**: Error

#### Description

A source generator parameter declared as `Ident` received a complex type expression instead of a bare identifier.

#### Example

```flang
#define(make_fn, Name: Ident) {
    fn #(Name)() i32 { return 0 }
}

#make_fn(struct { x: i32 })  // ERROR: parameter `Name` expects an identifier
```

#### Solution

Pass a bare identifier for `Ident` parameters. Use `Type` parameter kind if you need to pass type expressions.

---

### E2073: Template Expansion Error

**Category**: Source Generators
**Severity**: Error

#### Description

An error occurred while expanding a source generator template body. This can happen when template expressions reference undefined variables, access invalid members, or encounter type lookup failures.

#### Example

```flang
#define(make_fn, T: Type) {
    #for field in type_of(#(T.name)).fields {
        fn get_#(field.name)(self: &#(T.name)) #(field.nonexistent) {
            return self.#(field.name)
        }
    }
}
```

#### Solution

Check that all template expressions use valid member accesses and that referenced types exist and have been defined before the generator invocation.

---

### E2077: Ambiguous Index Operator

**Category**: Type Checking / Operators
**Severity**: Error

#### Description

A type defines **both** `op_index_ref` (ref-form) and a value-form indexing operator (`op_index` or `op_set_index`) for the same `(Self, Idx)` pair. The two patterns are mutually exclusive — pick one:

- **Ref-form** (`op_index_ref(&Self, Idx) &T`): one function covers reads, writes, and `&x[i]`. Use for containers backed by real storage (`List`, `Slice`, …).
- **Value-form** (`op_index(Self, Idx) T` plus optional `op_set_index(&Self, Idx, V)`): computed reads. Use when the indexed result is genuinely derived (e.g. `Dict` → `Option(V)`).

Different `Idx` types are independent — `List` legally defines ref-form `op_index_ref(&List, usize) &T` alongside value-form `op_index(List, Range) T[]`. The conflict is only between operators with the same `(Self, Idx)` signature.

#### Example

```flang
type MyVec = struct { a: i32, b: i32 }

fn op_index(v: MyVec, i: usize) i32 { return v.a }           // value-form
fn op_index_ref(v: &MyVec, i: usize) &i32 { return &v.a }    // ref-form

pub fn main() i32 {
    let v: MyVec = .{ a = 1, b = 2 }
    return v[0usize]  // ERROR E2077: ambiguous — both op_index and op_index_ref are defined
}
```

#### Solution

Delete whichever pattern doesn't fit the container's semantics. For lvalue storage, keep `op_index_ref` and remove `op_index` / `op_set_index`. For computed indexing, keep `op_index` (and `op_set_index` if writes are supported) and remove `op_index_ref`.

---

### E2074: If/Else Branches Disagree

The two branches of an `if` used as an expression must join to one type. Coercion is tried in **both** directions, so branch order does not decide the answer — a `T` branch and a `null` branch settle on `Option(T)` either way round.

```flang
fn pick(c: bool, v: i32) i32? {
    return if c { v } else { null }     // OK: joins to Option(i32)
}

fn bad(c: bool) i32 {
    return if c { 1 } else { "two" }    // ERROR E2074: no common type
}
```

A branch that diverges (`return`, `break`, `continue`) has type `never` and stays out of the join entirely.

An `if` with no `else` is not an expression and yields no value, so it is never subject to this rule. An `if`/`else` is, wherever it appears — including as a block's trailing form in a `void` function, where the value is discarded. Bind a branch's unused result (`let _r = f()`) when the two branches would otherwise disagree.

### E2075: Match Arms Disagree

Every arm of a `match` used as an expression must join to one type, under the same both-directions rule as E2074.

```flang
fn as_bool(self: &Value) bool? {
    return self.* match {
        Bool(v) => v,           // bool
        else => null,           // Option(?) — joins to Option(bool)
    }
}
```

A `match` whose every arm diverges has type `never`.

### E2076: Duplicate Struct Field Name

**Category**: Type Checking / Structs
**Severity**: Error

#### Description

A struct declaration contains two or more fields with the same name.

#### Example

```flang
type Vector2 = struct {
    x: f32
    x: f32  // ERROR: duplicate field `x`
    z: f32
}
```

#### Solution

Give each field a unique name:

```flang
type Vector2 = struct {
    x: f32
    y: f32
    z: f32
}
```

---

### E2102: Primitive Constraint Violated

**Category**: Types
**Severity**: Error

#### Description

A type variable carrying a primitive constraint was asked to become something
outside it. An unsuffixed numeric literal is the common carrier: it takes its
type from context, but the context has to supply a numeric primitive (or `char`
for an integer literal), never a nominal, a reference, or a tuple.

#### Example

```flang
let v: i32? = 42   // ERROR: expected one of i8 | ... | char, got `Option(i32)`
```

#### Solution

Wrap the value explicitly; there is no implicit `T -> Option(T)` (spec section
3.3, ADR-0005):

```flang
let v: i32? = Some(42)
```

The constraint is enforced during unification, so it also decides overload
resolution: a candidate whose parameter no numeric literal can inhabit fails to
unify and drops out of the running rather than winning on declaration order.
`dict(100)` picks `dict(capacity: usize, ...)` over `dict(allocator:
&Allocator?)` for this reason.

#### Not this code: conflicting generic bindings

A type parameter bound to two different concrete types used to surface here.
It no longer does, and the narrower reading is not currently reachable at all —
see the entry in `docs/known-issues.md`. A call like `same(1, true)` against
`fn same(a: $T, b: T) T` is rejected as E2011 (no matching overload), because
the literal's constraint is what eliminates the candidate.

---

### E2103: Duplicate Function Overload

**Category**: Functions
**Severity**: Error

#### Description

Two function definitions have the same name and identical parameter types. Overloads must differ in at least one
parameter type. Duplicate foreign declarations are allowed (extern decls across modules).

#### Example

```flang
fn add(a: i32, b: i32) i32 {
    return a + b
}

fn add(a: i32, b: i32) i32 {  // ERROR: duplicate definition
    return a - b
}
```

#### Solution

Either remove the duplicate definition, or differentiate the parameter types to create a valid overload:

```flang
fn add(a: i32, b: i32) i32 {
    return a + b
}

fn add(a: i64, b: i64) i64 {  // OK: different parameter types
    return a + b
}
```

---

### E2038: Cannot Assign to Const Variable

**Category**: Variables
**Severity**: Error

#### Description

An assignment was attempted on a variable declared with `const`. Const variables are immutable bindings that cannot be reassigned after initialization.

#### Example

```flang
pub fn main() i32 {
    const x: i32 = 42
    x = 50  // ERROR: cannot assign to const variable `x`
    return x
}
```

#### Solution

Use `let` instead of `const` if you need to reassign the variable:

```flang
pub fn main() i32 {
    let x: i32 = 42
    x = 50  // OK: let variables can be reassigned
    return x
}
```

---

### E2039: Const Declaration Missing Initializer

**Category**: Variables
**Severity**: Error

#### Description

A `const` declaration was found without an initializer. Const variables must be initialized at the point of declaration because they cannot be assigned later.

#### Example

```flang
pub fn main() i32 {
    const x: i32  // ERROR: const declaration must have an initializer
    return 0
}
```

#### Solution

Provide an initializer for the const variable, or use `let` if you need to initialize it later:

```flang
// Option 1: Initialize at declaration
const x: i32 = 42  // OK

// Option 2: Use let for deferred initialization
let x: i32
x = 42  // OK
```

---

### E2040: Cannot Take Address of Temporary Value

**Category**: Type Checking
**Severity**: Error

#### Description

The address-of operator `&` was applied to a temporary value (such as an anonymous struct literal). Only addressable values (variables, fields, index expressions) can have their address taken, because temporaries have no stable storage.

#### Example

```flang
struct Point { x: i32, y: i32 }

pub fn main() {
    let p: &Point = &.{ x = 1, y = 2 }  // ERROR: cannot take address of temporary
}
```

#### Solution

Assign the value to a variable first, then take its address:

```flang
struct Point { x: i32, y: i32 }

pub fn main() {
    let pt: Point = .{ x = 1, y = 2 }
    let p: &Point = &pt  // OK
}
```

### E2046: Non-Bool Operand to Logical Operator

**Category**: Semantic Analysis
**Severity**: Error

#### Description

The `and` and `or` operators require both operands to be `bool`. This error is reported when a non-bool type is used.

#### Example (Error)

```flang
pub fn main() i32 {
    let x: i32 = 1
    let y: i32 = 2
    let z: bool = x and y  // ERROR: expected `bool`, found `i32`
    return 0
}
```

#### Solution

Ensure both sides of `and`/`or` are boolean expressions:

```flang
pub fn main() i32 {
    let x: i32 = 1
    let y: i32 = 2
    let z: bool = x > 0 and y > 0  // OK
    return 0
}
```

### E2047: Naked Enum Variant Cannot Have Payload

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A naked enum (one where any variant has an explicit tag value using `= <integer>`) cannot have variants with payload types. Naked enums are C-style enums that represent integer constants.

#### Example (Error)

```flang
enum Bad {
    A = 0
    B(i32)  // ERROR: naked enum variant cannot have payload
}
```

#### Solution

Either remove the explicit tag values to use a standard tagged union, or remove payloads from all variants:

```flang
// Option 1: Standard tagged union (no explicit tags)
enum Message {
    Quit
    Echo(i32)
}

// Option 2: Naked enum (no payloads)
enum Status {
    Ok = 0
    Error = 1
}
```

---

### E2048: Duplicate Tag Value in Naked Enum

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Two variants in a naked enum resolved to the same tag value. This can happen from explicit assignment or from auto-increment colliding with an earlier explicit value.

#### Example (Error)

```flang
// Explicit duplicate
enum Bad {
    A = 1
    B = 1  // ERROR: duplicate tag value `1`
}

// Auto-increment collision
enum AlsoBad {
    A        // 0
    B        // 1
    C = 6    // 6
    D        // 7
    E = 5    // 5
    F        // ERROR: 6 already defined by C
}
```

#### Solution

Ensure all tag values (both explicit and auto-incremented) are unique:

```flang
enum Good {
    A = 0
    B = 1
    C = 6
    D = 7
    E = 5
    F = 8
}
```

---

### E2049: Missing Return Value

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A function with a non-void return type does not return a value. The function body must end with a `return` statement or a tail expression whose type matches the declared return type.

#### Example (Error)

```flang
fn compute(x: i32) i32 {
    let y = x + 1
    // ERROR: function expects return type `i32` but body does not return a value
}

fn empty() bool {
    // ERROR: function expects return type `bool` but body does not return a value
}
```

#### Solution

Add a return statement or use a tail expression:

```flang
fn compute(x: i32) i32 {
    let y = x + 1
    return y
}

// Or with tail expression:
fn compute(x: i32) i32 {
    x + 1
}
```

---

### E2050: Struct Literal Missing Field

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Every field of a struct must be assigned in a struct literal, in both the named form and the
anonymous `.{ ... }` form. A field left out would take whatever its slot's zero bytes mean - a
value nobody wrote - and a field added to the type later would take them at every site already
written, without a word.

There is no exemption for an optional field: `T?` is a field like any other and is spelled
`f = null`. Exempting it would restore the silent zero-fill for exactly the field types most likely
to be added to a struct later.

Field-level defaults, which would let a declaration say what an omitted field means, are a separate
feature and do not exist yet.

#### Example

```flang
type Point = struct { x: i32, y: i32 }

pub fn main() i32 {
    let p = Point { x = 10 }   // error[E2050]: struct literal missing field `y`
    return p.x
}
```

#### Solution

Assign every field. An optional field is written `f = null`.

---

### E2095: Type of `null` Cannot Be Inferred

**Category**: Semantic Analysis
**Severity**: Error
**Status**: Reserved (RFC-007 — Option enum migration; not yet emitted)

#### Description

`null` is sugar for `Option.None` with the inner type filled by inference from context. When no context is available, the inner type is undetermined and the literal is an error. Reserved by RFC-007.

#### Example (Future Error)

```flang
pub fn main() i32 {
    let x = null   // E2095 (planned): type of `null` cannot be inferred; add a type annotation
    return 0
}
```

#### Solution

Annotate the binding (`let x: i32? = null`) or pass `null` to a typed parameter so inference can fill the type.

---

### E2096: `null` Used Where Non-Null Reference Expected

**Category**: Semantic Analysis
**Severity**: Error
**Status**: Reserved (RFC-007 — Option enum migration; not yet emitted)

#### Description

`&T` is non-null by type. Assigning `null` to a `&T` is rejected — `null` is `Option.None`, not a pointer value. Reserved by RFC-007.

#### Example (Future Error)

```flang
pub fn main() i32 {
    let p: &i32 = null   // E2096 (planned): `null` is `Option.None`; use `&T?` for a nullable reference
    return 0
}
```

#### Solution

Use a nullable reference (`&i32?` — sugar for `Option(&i32)`) when you need to express "may be absent."

---

### E2060: Variadic Parameter Cannot Have Default Value

**Category**: Parsing
**Severity**: Error

#### Description

A variadic parameter (`..name: Type`) was declared with a default value. Variadic parameters accept zero or more arguments and cannot have defaults.

#### Example

```
fn bad(..args: i32 = 0) { }  // error: variadic parameter cannot have default value
```

#### Solution

Remove the default value or the `..` prefix.

---

### E2061: Multiple Variadic Parameters

**Category**: Parsing
**Severity**: Error

#### Description

A function was declared with more than one variadic parameter. Only one variadic parameter is allowed per function.

#### Example

```
fn bad(..a: i32, ..b: i32) { }  // error: only one variadic parameter allowed
```

#### Solution

Remove the extra `..` prefix.

---

### E2062: Parameter After Variadic

**Category**: Parsing
**Severity**: Error

#### Description

A parameter was declared after the variadic parameter. The variadic parameter must be the last parameter.

#### Example

```
fn bad(..args: i32, extra: i32) { }  // error: parameter after variadic
```

#### Solution

Move the parameter before the variadic parameter.

---

### E2063: Required Parameter After Default

**Category**: Parsing
**Severity**: Error

#### Description

A required parameter (no default value) was declared after a parameter with a default value. Required parameters must come before parameters with defaults.

#### Example

```
fn bad(a: i32 = 10, b: i32) { }  // error: required parameter after default
```

#### Solution

Add a default value or reorder parameters so required parameters come first.

---

### E2064: Foreign Function Cannot Have FLang-Style Variadic

**Category**: Parsing
**Severity**: Error

#### Description

A `#foreign` function was declared with a FLang-style variadic parameter (`..name: Type`). Foreign functions should use C-style variadic (`...`) instead.

#### Example

```
#foreign fn bad(..args: i32) i32  // error: use C-style variadic instead
```

#### Solution

Use C-style variadic calling conventions: `#foreign fn printf(fmt: &u8, ...) i32`.

---

### E2065: Named Arguments Not Supported for Indirect Calls

**Category**: Type Checking
**Severity**: Error

#### Description

Named arguments were used in a call through a function pointer or field. Function pointer types do not carry parameter names, so named arguments cannot be resolved.

#### Example

```
let f: fn(i32, i32) i32 = add
f(b = 3, a = 10)  // error: named arguments not supported for indirect calls
```

#### Solution

Use positional arguments for indirect calls.

---

### E2066: Duplicate Named Argument

**Category**: Type Checking
**Severity**: Error

#### Description

The same named argument was specified more than once in a function call.

#### Example

```
foo(x = 1, x = 2)  // error: duplicate named argument `x`
```

#### Solution

Remove the duplicate named argument.

---

### E2067: Missing Required Argument

**Category**: Type Checking
**Severity**: Error

#### Description

A required parameter (no default value) was not provided by either positional or named argument in the function call.

#### Example

```
fn foo(a: i32, b: i32) { }
foo(a = 10)  // error: missing argument for required parameter `b`
```

#### Solution

Provide the missing argument positionally or by name.

---

### E2068: Too Many Positional Arguments

**Category**: Type Checking
**Severity**: Error

#### Description

More positional arguments were supplied than the function accepts.

#### Example

```
fn foo(a: i32, b: i32) { }
foo(1, 2, 3)  // error: too many positional arguments
```

#### Solution

Remove the extra arguments.

---

### E2069: Unknown Named Argument

**Category**: Type Checking
**Severity**: Error

#### Description

A named argument does not match any parameter name of the called function.

#### Example

```
fn foo(a: i32, b: i32) { }
foo(a = 1, c = 2)  // error: unknown named argument `c`
```

#### Solution

Use a valid parameter name.

---

## E3XXX: Code Generation Errors

### E3001: Invalid Type During Lowering

**Category**: Code Generation
**Severity**: Error

#### Description

A struct constructor or null literal was encountered during code generation without a properly resolved type. This
typically indicates a bug in the type checker.

#### Example

This error usually cannot be triggered by user code. If encountered, please report it as a compiler bug.

#### Solution

Report the issue with sample code that reproduces the error.

---

### E3002: Field Access on Unknown Type

**Category**: Code Generation
**Severity**: Error

#### Description

A field access expression was encountered but the base type was not properly resolved during type checking.

#### Example

This error usually indicates an internal compiler issue. It should not occur in normal usage.

#### Solution

Report the issue with sample code that reproduces the error.

---

### E3003: Field Not Found During Lowering

**Category**: Code Generation
**Severity**: Error

#### Description

A field access was attempted on a struct but the field name could not be found. This typically indicates a type
checking bug since field access should be validated earlier.

#### Example

This error usually indicates an internal compiler issue.

#### Solution

Report the issue with sample code that reproduces the error.

---

### E3004: Unresolved Variable or Array Type

**Category**: Code Generation
**Severity**: Error

#### Description

A variable identifier or array literal was encountered without a resolved type. This may indicate a type checker bug.

#### Example

This error usually indicates an internal compiler issue.

#### Solution

Report the issue with sample code that reproduces the error.

---

### E3005: Non-Constant Array Expression

**Category**: Code Generation
**Severity**: Error

#### Description

An array repeat expression `[value; count]` used a non-constant count, or a slice index was used where only array
indexing is currently supported.

#### Example

```flang
pub fn main() i32 {
    let n: i32 = 5
    let arr: [i32; 5] = [0; n]  // ERROR: array repeat count must be constant
    return 0
}
```

#### Solution

Use a constant expression for the repeat count:

```flang
let arr: [i32; 5] = [0; 5]  // OK: constant repeat count
```

---

### E3006: Break Outside Loop (Lowering)

**Category**: Code Generation
**Severity**: Error

#### Description

A `break` statement was encountered outside of a loop context during code generation.

#### Example

```flang
pub fn main() i32 {
    break  // ERROR: break can only be used inside a loop
    return 0
}
```

#### Solution

Use `break` only inside `for` loops.

---

### E3007: Continue Outside Loop (Lowering)

**Category**: Code Generation
**Severity**: Error

#### Description

A `continue` statement was encountered outside of a loop context during code generation.

#### Example

```flang
pub fn main() i32 {
    continue  // ERROR: continue can only be used inside a loop
    return 0
}
```

#### Solution

Use `continue` only inside `for` loops.

---

### E3008: Range Type Error

**Category**: Code Generation
**Severity**: Error

#### Description

A range expression was encountered but did not have the expected Range struct type.

#### Example

This error typically indicates an internal issue with range lowering.

#### Solution

Report the issue with sample code that reproduces the error.

---

### E3010: Missing String Type or Undeclared Variable

**Category**: Code Generation
**Severity**: Error

#### Description

A string literal was used without importing `core.string`, or an assignment was made to an undeclared variable.

#### Examples

**Missing String import:**

```flang
pub fn main() i32 {
    let s: String = "hello"  // ERROR: String type not found, import core.string
    return 0
}
```

**Undeclared variable:**

```flang
pub fn main() i32 {
    x = 42  // ERROR: variable `x` is not declared
    return 0
}
```

#### Solution

Import `core.string` for string literals, or declare variables with `let` before assignment.

---

### E3012: Invalid Address-Of Operation

**Category**: Code Generation
**Severity**: Error

#### Description

The address-of operator `&` was used on an expression that cannot have its address taken.

#### Example

```flang
pub fn main() i32 {
    let ptr = &(1 + 2)  // ERROR: cannot take address of expression
    return 0
}
```

#### Solution

Use `&` only with variable names:

```flang
let x: i32 = 3
let ptr = &x  // OK: taking address of variable
```

---

### E3014: Invalid Function During Lowering

**Category**: Code Generation
**Severity**: Error

#### Description

A function could not be properly lowered to intermediate representation. This usually indicates an internal compiler
issue.

#### Solution

Report the issue with sample code that reproduces the error.

---

### E3037: Enum Variant Lowering Error

**Category**: Code Generation
**Severity**: Error

#### Description

An enum variant construction could not be properly lowered. This typically indicates an issue with enum codegen.

#### Solution

Report the issue with sample code that reproduces the error.

---

## Summary Table

### E0XXX: CLI and Infrastructure

| Code      | Category          | Description                                  |
|-----------|-------------------|----------------------------------------------|
| **E0000** | CLI               | Internal CLI error (placeholder)             |
| **E0001** | Module Loading    | Module not found                             |
| **E0002** | Module Loading    | Circular import                              |

### E1XXX: Frontend (Lexing & Parsing)

| Code      | Category          | Description                                  |
|-----------|-------------------|----------------------------------------------|
| **E1001** | Parsing           | Unexpected token                             |
| **E1002** | Parsing           | Expected token mismatch                      |
| **E1004** | Parsing           | Invalid array length (non-integer)           |
| **E1005** | Parsing           | Invalid array repeat count (non-integer)     |
| **E1006** | Parsing           | `break` outside of loop                      |
| **E1007** | Parsing           | `continue` outside of loop                   |
| **E1055** | Parsing           | Unknown loop label                           |
| **E1056** | Parsing           | Label hides an enclosing label               |
| **E1057** | Parsing           | Label without a loop                         |
| **E1058** | Parsing           | Parameter directive other than `#it(name)`   |

### E2XXX: Semantic Analysis

| Code      | Category          | Description                                  |
|-----------|-------------------|----------------------------------------------|
| **E2001** | Type Inference    | Cannot infer type (needs annotation)         |
| **E2002** | Type Checking     | Mismatched types                             |
| **E2003** | Name Resolution   | Cannot find type in scope                    |
| **E2004** | Name Resolution   | Cannot find value in scope                   |
| **E2005** | Name Resolution   | Variable already declared                    |
| **E2006** | Type Checking     | Reference to a function type (retired)       |
| **E2007** | Control Flow      | Continue statement outside loop              |
| **E2008** | Control Flow      | Range expression outside loop                |
| **E2009** | Iterators         | For loop only supports ranges                |
| **E2010** | Name Resolution   | Assignment to undeclared variable            |
| **E2011** | Type Checking     | No matching function signature               |
| **E2012** | Type Checking     | Cannot dereference non-reference type        |
| **E2013** | Type Checking     | Type not found                               |
| **E2014** | Type Checking     | Field access error                           |
| **E2015** | Intrinsics        | Intrinsic requires exactly one type argument |
| **E2016** | Intrinsics        | Intrinsic argument must be type name         |
| **E2017** | Operators         | No operator implementation                   |
| **E2018** | Type Checking     | Struct construction - invalid target         |
| **E2019** | Type Checking     | Struct construction - missing fields         |
| **E2020** | Type Checking     | Invalid cast                                 |
| **E2021** | Iterator Protocol | Type not iterable (no iter function)         |
| **E2022** | Iterator Protocol | No matching iter(&T) signature               |
| **E2023** | Iterator Protocol | Iterator state missing next function         |
| **E2024** | Iterator Protocol | No matching next(&State) signature           |
| **E2025** | Iterator Protocol | next must return Option type                 |
| **E2026** | Type Checking     | Empty array inference                        |
| **E2027** | Type Checking     | Invalid array index type                     |
| **E2028** | Type Checking     | Non-indexable type                           |
| **E2029** | Type Checking     | Integer literal out of range                 |
| **E2030** | Pattern Matching  | Match on non-enum type                       |
| **E2031** | Pattern Matching  | Non-exhaustive match                         |
| **E2032** | Pattern Matching  | Match pattern arity mismatch                 |
| **E2034** | Enums             | Duplicate enum variant name                  |
| **E2035** | Enums             | Recursive type without indirection           |
| **E2036** | Type Aliases      | Cyclic type alias                            |
| **E2037** | Pattern Matching  | Unknown enum variant in pattern              |
| **E2038** | Variables         | Cannot assign to const variable              |
| **E2039** | Variables         | Const declaration missing initializer        |
| **E2040** | Type Checking     | Cannot take address of temporary value       |
| **E2049** | Semantic Analysis | Missing return value in non-void function    |
| **E2060** | Parsing           | Variadic parameter cannot have default value |
| **E2061** | Parsing           | Multiple variadic parameters                 |
| **E2062** | Parsing           | Parameter after variadic                     |
| **E2063** | Parsing           | Required parameter after default             |
| **E2064** | Parsing           | Foreign fn cannot have FLang-style variadic  |
| **E2065** | Type Checking     | Named args not supported for indirect calls  |
| **E2066** | Type Checking     | Duplicate named argument                     |
| **E2067** | Type Checking     | Missing required argument                    |
| **E2068** | Type Checking     | Too many positional arguments                |
| **E2069** | Type Checking     | Unknown named argument                       |
| **E2070** | Source Generators | Unknown source generator                     |
| **E2071** | Source Generators | Source generator argument count mismatch     |
| **E2072** | Source Generators | Source generator argument kind mismatch      |
| **E2073** | Source Generators | Template expansion error                     |
| **E2119** | Source Generators | Template expansion depth exceeded            |
| **E2120** | Source Generators | TypeInfo member not available at this point  |
| **E2076** | Type Checking     | Duplicate struct field name                   |
| **E2074** | Type Checking     | If/else branches disagree                    |
| **E2075** | Type Checking     | Match arms disagree                          |
| **E2077** | Operators         | Ambiguous index operator                       |
| **E2102** | Types             | Primitive constraint violated                |
| **E2115** | Pattern Matching  | Unsupported pattern form                     |
| **E2116** | Directives        | Unknown compile-time name in #if condition   |
| **E2117** | Directives        | #if condition is not a bool                  |
| **E2118** | Directives        | Invalid operand in #if condition             |
| **E2122** | Type Checking     | Integer cast to a reference                  |
| **E2128** | Ownership         | `move self` receiver reached through a reference |
| **E2129** | Ownership         | `move` in argument position                  |
| **E2130** | Ownership         | `move` on a reference parameter              |
| **E2131** | Ownership         | Use needs ownership the function does not have |
| **E2132** | Ownership         | Non-copyable temporary reaches no owner      |
| **E2133** | Ownership         | Call moves or shares a place it also reads   |
| **E2134** | Type Checking     | `where` bound not satisfied                  |
| **E2135** | Type Checking     | Malformed `where` bound                      |
| **E2136** | Semantic Analysis | `&move` parameter outside `core`             |
| **E2137** | Semantic Analysis | A `&move` slot is left empty                 |
| **E2138** | Type Checking     | A contract where a value is needed           |
| **E2139** | Type Checking     | `Self` outside a struct, enum or contract    |
| **E2140** | Type Checking     | A declaration named `Self`                   |
| **E2141** | Type Checking     | A contract requirement that omits `Self`     |
| **E2142** | Type Checking     | A projection no bound declares               |
| **E2143** | Type Checking     | A malformed associated-type argument         |
| **E2144** | Type Checking     | A bound naming a later type parameter        |
| **E2145** | Parsing           | `where` on a type declaration                |
| **E2146** | Type Checking     | A call through an unbounded type parameter   |
| **E2147** | Type Checking     | A context field of a non-copyable type       |
| **E2148** | Type Checking     | A context default that is not constant       |
| **E2149** | Type Checking     | The current context used other than through a field |
| **E2150** | Name Resolution   | No visible context field of that name        |
| **E2151** | Type Checking     | A rebind naming one field twice              |
| **E2152** | Name Resolution   | An ambiguous context field                   |
| **E2153** | Type Checking     | A positional rebind argument, or a `Context` literal |
| **E2154** | Type Checking     | A lambda without `=>` where the expected callable takes more than one parameter, or none is known |
| **E2155** | Semantic Analysis | A type named lowercase, or a function named uppercase |
| **E2156** | Type Checking     | A trailing lambda on a call with no parameter it can fill |
| **E2157** | Type Checking     | A `#foreign struct` field of a FLang function type |
| **E2158** | Semantic Analysis | A non-copyable value where only a copy can go |
| **E2159** | Type Checking     | An opaque `#foreign struct {}` used by value |
| **E2160** | Type Checking     | A union literal that does not set exactly one member |
| **E2161** | Type Checking     | A union that is not `#foreign`, is empty, or holds a member that is not plain C data |
| **E2162** | Type Checking     | A pattern destructuring a union |
| **E2163** | Type Checking     | `#it` on a parameter no arrow-less lambda fills |
| **E2164** | Name Resolution   | `pub` on a type no `pub` owner allows           |
| **E2165** | Type Checking     | Type arguments a type does not declare          |
| **E2166** | Semantic Analysis | Frame-bound value returned from its frame       |
| **E2167** | Semantic Analysis | Frame-bound value stored past what it borrows   |
| **E2168** | Type Checking     | `owned` or `#scoped` outside a bound or `move`  |
| **E2169** | Semantic Analysis | Non-copyable value captured by copy             |
| **E2170** | Semantic Analysis | Write to a capture held by copy                 |
| **E2171** | Semantic Analysis | `owned` on a field that holds a reference       |

### E2115: Unsupported Pattern Form

A token run in pattern position that is not one of the pattern shapes: a
binding, `_`, a literal, `Variant(...)`, `Enum.Variant`, `a | b`, `lo..hi`,
`Name { ... }`, or `(a, b)`. The parser stores a pattern as raw tokens and the
projector shapes them, so anything it cannot read lands here rather than being
guessed at.

```flang
o match {
    Some(move v) => v,   // ERROR E2115: `move` is not a pattern form
    None         => 0,
}
```

Reported rather than ignored. An unrepresented pattern is indistinguishable
from a wildcard, so accepting it silently would make the arm match
everything and take the wrong branch at runtime — a miscompile instead of a
diagnostic.

**Raised at projection, not at check time.** The shape is a fact about the
tokens and needs no types, and a body that is never checked — an uninstantiated
generic template — would otherwise carry it silently. `#allow(E2115)` on the
declaration still suppresses it: the filter runs over the assembled list,
whichever phase raised it.

### E3XXX: Code Generation

| Code      | Category          | Description                                  |
|-----------|-------------------|----------------------------------------------|
| **E3001** | Lowering          | Invalid type during struct/null lowering     |
| **E3002** | Lowering          | Field access on unknown type                 |
| **E3003** | Lowering          | Field not found during lowering              |
| **E3004** | Lowering          | Unresolved variable or array type            |
| **E3005** | Lowering          | Non-constant array expression                |
| **E3006** | Lowering          | Break outside loop / array element error     |
| **E3007** | Lowering          | Continue outside loop                        |
| **E3008** | Lowering          | Range type error                             |
| **E3010** | Lowering          | Missing String type / undeclared variable    |
| **E3012** | Lowering          | Invalid address-of operation                 |
| **E3014** | Lowering          | Invalid function during lowering             |
| **E3037** | Lowering          | Enum variant lowering error                  |

---

## Design Philosophy

FLang's error code numbering follows these principles:

1. **Sequential Assignment**: Error codes are assigned sequentially within each category (E2001, E2002, E2003, ...) with
   no gaps or skipped numbers. This prevents arbitrary number choices and ensures consistency.

2. **Phase-Based Categories**: Errors are grouped by compiler phase (E1XXX for frontend, E2XXX for semantics, E3XXX for
   codegen), making it easy to understand where in the compilation pipeline an error occurred.

3. **Self-Documenting**: The error code itself tells you the compiler phase. You don't need a lookup table to know that
   E2XXX errors are semantic analysis errors.

4. **No External Dependencies**: Unlike some compilers that use error codes from other languages, FLang's error codes
   are our own custom scheme designed specifically for our compiler architecture.

5. **Future-Proof**: We reserve ranges for future expansion, ensuring we won't run out of error codes as the language
   grows.

---

## E105X: Removed Syntax Errors

### E1050: Removed Struct Declaration Syntax

**Category**: Parsing
**Severity**: Error

#### Description

The `struct Name { ... }` declaration syntax has been removed. Use the `type Name = struct { ... }` syntax instead.

#### Example

```flang
// Error:
struct Foo {
    x: i32
}

// Correct:
type Foo = struct {
    x: i32
}
```

#### Solution

Replace `struct Name { ... }` with `type Name = struct { ... }`.

---

### E1051: Removed Enum Declaration Syntax

**Category**: Parsing
**Severity**: Error

#### Description

The `enum Name { ... }` declaration syntax has been removed. Use the `type Name = enum { ... }` syntax instead.

#### Example

```flang
// Error:
enum Color {
    Red
    Green
    Blue
}

// Correct:
type Color = enum {
    Red
    Green
    Blue
}
```

#### Solution

Replace `enum Name { ... }` with `type Name = enum { ... }`.

---

### E1052: Type Parameters on Type Name (retired)

Retired by RFC-047. Type parameters go on the name, `type Pair(T) = struct { ... }`; a list on the
`struct`, `enum` or `contract` keyword is E1002.

---

### E1053: Removed Lambda Syntax

**Category**: Parsing
**Severity**: Error

#### Description

The `fn(params) R { body }` lambda expression was removed by RFC-039. A lambda is a brace block
with its parameters before `=>`, and has no return-type slot: the return type comes from the
expected function type or bound, else from the body.

#### Example

```flang
// Error:
apply(fn(x: i32) i32 { x * 2 }, 21)

// Correct:
apply({ x: i32 => x * 2 }, 21)
xs.map { it * 2 }
```

---

### E1054: `return` Inside a Lambda

**Category**: Parsing
**Severity**: Error

#### Description

A lambda's value is its body's last expression (RFC-039). Inside braces, `return` reads as leaving
the enclosing function, so it is refused in a lambda body rather than silently leaving the lambda.

#### Example

```flang
// Error:
xs.map { x => return x * 2 }

// Correct:
xs.map { it * 2 }
with_c_path(path) { p =>
    check(open(p), err)?            // early exit: `?`, `if`/`else` or `match`
    Ok(fd)
}
```

---

### E1055: Unknown Loop Label

**Category**: Parsing
**Severity**: Error

#### Description

A `break` or `continue` names a label no enclosing loop carries (RFC-042). A lambda body is outside
every enclosing loop, so a label from outside it is unknown inside. The message lists the labels in
reach, nearest first.

#### Example

```flang
outer: for i in 0..3 {
    inner: for j in 0..3 {
        if j == i { break outr }   // error[E1055]: no enclosing loop is labeled `outr`; labels in scope: `inner`, `outer`
    }
}
```

---

### E1056: Label Hides an Enclosing Label

**Category**: Parsing
**Severity**: Error

#### Description

A loop label reuses the name of a loop it sits inside (RFC-042). A jump naming it could only reach
the inner loop, so the outer one would be unreachable by name. A lambda body starts afresh: a label
inside it may reuse an outer name.

#### Example

```flang
outer: for i in 0..3 {
    outer: for j in 0..3 { break outer }   // error[E1056]: label `outer` is already used by an enclosing loop
}
```

---

### E1057: Label Without a Loop

**Category**: Parsing
**Severity**: Error

#### Description

`name:` at the start of a statement is a loop label, and only `for`, `while` and `loop` take one, on
the same line as the label (RFC-042).

#### Example

```flang
check: if n == 0 { n = 1 }   // error[E1057]

scan:                        // error[E1057]: the loop is on the next line
loop { break }
```

---

### E1058: Parameter Directive Other Than `#it(name)`

**Category**: Parsing
**Severity**: Error

#### Description

A function parameter takes one directive, `#it(name)`, with a single identifier: an arrow-less
lambda filling the parameter names its parameter `name` instead of `it` (RFC-045).

#### Example

```flang
fn apply(#inline f: fn(i32) i32) i32 { return f(1) }   // error[E1058]
fn each(#it(_) f: fn(i32)) {}                          // error[E1058]
```

#### Solution

Remove the directive, or write `#it(name)`.

---

## E209X: Postfix Try Operator (RFC-009)

### E2090: `?` Outside Function

**Category**: Type Checking
**Severity**: Error

#### Description

The postfix `?` operator early-returns from the enclosing function. It can only appear inside a function body.

#### Solution

Move the expression into a function with a compatible return type.

---

### E2091: `?` Inside `defer`

**Category**: Type Checking
**Severity**: Error

#### Description

The postfix `?` operator is forbidden inside a `defer` body — early-returning from a deferred expression while the enclosing scope is already unwinding has no clean semantics.

#### Example

```flang
fn caller() i32? {
    defer {
        let x = maybe()?   // error E2091
    }
    return Some(0)
}
```

#### Solution

Match on the value explicitly inside `defer` instead of using `?`. Future versions may revisit this.

---

### E2104: Or-Pattern Alternatives Disagree on Bindings

**Category**: Type Checking
**Severity**: Error

#### Description

Every alternative of an or-pattern (`A | B | C`) must bind the same set of variable names with the same types (RFC-010). E2104 fires when one alternative binds a name another does not, or when the same name has different types across alternatives.

#### Example

```flang
type Tagged = enum { A(i32), B(bool), C }

fn classify(t: Tagged) i32 {
    return t match {
        A(x) | B(x) => x,    // error E2104: A binds x:i32, B binds x:bool
        C => 0i32,
    }
}
```

#### Solution

Either change the alternatives to bind compatible types, or split into separate arms with distinct bodies.

---

### E2105: Variable Bindings Not Yet Supported in Or-Patterns

**Category**: Type Checking
**Severity**: Error

#### Description

Phase-1 implementation limit. Or-patterns whose alternatives introduce variable bindings (e.g., `Some(x) | Other(x)`) are temporarily rejected — the lowering still needs binding-slot allocation. Non-binding alternatives (unit variants, literals, ranges) work today.

#### Example

```flang
let r = result match {
    Ok(v) | Recovered(v) => v,    // error E2105
    Err(_) => default,
}
```

#### Solution

Split the or-pattern into separate arms that share a helper function or repeated body, until the binding-slot lowering lands. Tracked in `docs/known-issues.md` under "RFC-010 Follow-ups".

---

### E2106: Tuple Pattern on Non-Tuple Type

**Category**: Type Checking
**Severity**: Error

#### Description

Tuple destructuring (`(a, b)`) requires the scrutinee to be a tuple value (anonymous struct produced by tuple syntax `(x, y)`). Element count must match the tuple arity.

#### Example

```flang
let p: i32 = 5
let r = p match {
    (a, b) => a + b,    // error E2106: scrutinee is i32, not a tuple
}
```

#### Solution

Use a literal, range, wildcard, or variable pattern for non-tuple scrutinees. For struct destructuring use `Type { … }` syntax instead.

---

### E2107: Invalid Struct Pattern

**Category**: Type Checking
**Severity**: Error

#### Description

Covers all problems with struct destructuring (`Type { f1, f2, .. }`): scrutinee is not a struct, type name does not match, unknown field, duplicate field, or — without `..` — a missing field. Per RFC-010 strict construction, every field must be mentioned unless `..` opts out.

#### Example

```flang
type Point = struct { x: i32, y: i32 }

let p = Point { x = 1, y = 2 }
let r = p match {
    Point { x } => x,        // error E2107: missing field `y`; use `..` to ignore
}
```

#### Solution

Add the missing fields, or use the rest marker:

```flang
let r = p match {
    Point { x, .. } => x,
}
```

---

### E2108: Range Pattern on Disallowed Type

**Category**: Type Checking
**Severity**: Error

#### Description

Range patterns (`a..b`, `a..`, `..b`) require a totally-ordered scalar scrutinee: `i8`/`i16`/`i32`/`i64`, `u8`/`u16`/`u32`/`u64`, `usize`/`isize`, `char`, or `byte`. Floating-point types are forbidden because NaN breaks total ordering; strings are forbidden because they have no compile-time-checkable ordering.

#### Example

```flang
fn classify(f: f32) i32 {
    return f match {
        0.0..1.0 => 1i32,    // error E2108
        _        => 0i32,
    }
}
```

#### Solution

Use a guard with explicit comparisons (`if f >= 0.0 and f < 1.0`), or convert the value to an integer first.

---

### E2109: Empty Range Pattern

**Category**: Type Checking
**Severity**: Error

#### Description

A range pattern's lower bound is greater than or equal to its upper bound, so it can never match. FLang ranges are half-open (`a..b` matches `a <= x < b`) — `5..5` and `5..3` are both empty.

#### Example

```flang
let r = n match {
    5..3 => "small",    // error E2109
    _    => "other",
}
```

#### Solution

Fix the bounds. If you wanted an inclusive range, write `lo..(hi + 1)`.

---

### E2110: `?.` Used on `Result(T, E)`

**Category**: Type Checking
**Severity**: Error

#### Description

The null-propagation operator `?.` is defined only on `Option(T)` (RFC-010). Result types use `.map(...)` for value propagation and `?` for early return.

#### Example

```flang
fn read_name(r: Result(User, IoError)) Option(String) {
    return r?.name    // error E2110
}
```

#### Solution

Use `.map(...)` to project through `Result`, or convert via `.ok()` to drop the error and chain `?.`:

```flang
return r.map(fn(u) u.name).ok()
```

---

### E2111: Not Convertible to `#foreign fn`

**Category**: Type Checking
**Severity**: Error

#### Description

A `#foreign fn(...)` is one C code pointer, called with the arguments alone (RFC-037). A capturing
lambda has nowhere to keep its captures, and a FLang function or `fn` value takes the context and
`env` C does not pass, so neither fills a `#foreign fn` parameter. A plain `fn(...)` slot takes all
of them.

#### Example

```flang
#foreign fn qsort(base: &u8, n: usize, size: usize, cmp: #foreign fn(&u8, &u8) i32)

fn by_score(a: &u8, b: &u8) i32 { return (b as &Player).score - (a as &Player).score }

qsort(base, n, size, by_score)                                  // error[E2111]
qsort(base, n, size, { a, b => dir * cmp(a, b) })               // error[E2111]: captures `dir`
```

#### Solution

Declare the callback in the C convention, `#foreign fn by_score(a: &u8, b: &u8) i32 { ... }`, or
pass a lambda that captures nothing. State the callback needs goes through C's own user-data
pointer where the API has one.

---

### E2134: A `where` Bound Is Not Satisfied

**Category**: Type Checking
**Severity**: Error

#### Description

A call binds a type parameter to a type its `where` bound rejects (RFC-035): a contract
requirement the type does not satisfy (no call of that name and shape resolves on it), a callable
of the wrong shape or one that asks more of its argument than the bound allows, or a non-copyable
type under `copyable`, named with its derivation chain. The error sits on the call that chose the
type: the outermost instantiation's call when the call is inside another generic body. The
function's body is not instantiated for that call.

A struct's or enum's parameter bounds (RFC-036) widen it: a bounded type written in a body with
arguments its bounds reject is reported at the type expression, or, when its arguments were type
parameters, at the call whose instantiation settled them; a bound a signature implies by naming the
type is checked at the call like a `where` entry, and named as a bound of that type.

#### Example

```flang
fn twice(x: $T) T where T: copyable
fn drain_all(it: move $I) where I: Iterator($T)
fn apply(x: &$T, f: $F) i32 where F: fn(T) i32

twice(handle)       // error[E2134]: `twice` requires `T: copyable`; `FileHandle` is not copyable: field `fd` is `owned`
drain_all(3i32)     // error[E2134]: `drain_all` requires `I: Iterator`: `i32` has no `next` of type `fn(&i32) Option(T)`
apply(&h, take)     // error[E2134]: `apply` requires `F: fn`: `fn(move Handle) i32` is not callable as `fn(T) i32`

type Table(K: Keyed) = struct { first: K }
let t: Table(Point) = ...   // error[E2134]: `Table` requires `K: Keyed`: `Point` has no `key` of type `fn(Point) i32`
```

#### Solution

Pass a type that has the required functions, declare them for it, or pass a callable that only
reads its argument.

---

### E2135: Malformed `where` Bound

**Category**: Type Checking
**Severity**: Error

#### Description

A `where` entry names something that is not a contract (a struct, an enum, a primitive), applies a
contract to the wrong number of arguments, combines a non-contract with `+`, or constrains a name
that is not one of the function's own type parameters.

#### Example

```flang
fn pick(x: $T) T where T: Point         // error[E2135]: `Point` is not a contract
fn pick(x: $T) T where T: Iterator      // error[E2135]: `Iterator` takes 1 type argument(s)
fn pick(x: $T) T where U: copyable      // error[E2135]: `U` is not a type parameter
```

#### Solution

Bind the parameter with `$U` in the signature, and bound it by a contract applied to its arguments.

---

### E2138: A Contract Where a Value Is Needed

**Category**: Type Checking
**Severity**: Error

#### Description

A contract is a type with no values (RFC-035): nothing has it as its run-time type. In a function
parameter's type, directly or behind `&` or `[]`, it stands for a fresh bounded type parameter.
Anywhere else a value's type is needed - a struct field, an enum payload, a type argument, `C?`, a
tuple or array element, a return type, a local annotation - it is refused.

#### Example

```flang
type Reader = contract { fn read(self: &Self) i32 }

type Holder = struct { r: Reader }      // error[E2138]
```

#### Solution

Bound a type parameter: `type Holder(R) = struct { r: R }` and `where R: Reader` on the functions
that need it.

---

### E2139: `Self` Outside a Struct, Enum or Contract Body

**Category**: Type Checking
**Severity**: Error

#### Description

`Self` names the type being declared: the constrained type in a contract, the type applied to its
own parameters in a named struct or enum. Anywhere else there is nothing for it to name.

#### Example

```flang
fn f(x: Self) {}        // error[E2139]
```

#### Solution

Name the type.

---

### E2140: A Declaration Named `Self`

**Category**: Type Checking
**Severity**: Error

#### Description

`Self` is a predeclared type name and cannot be shadowed: no type, `$Self` or generic parameter may
take it, so it means the same thing wherever it is valid.

#### Example

```flang
type Self = struct { x: i32 }           // error[E2140]
fn f(x: $Self) {}                       // error[E2140]
```

#### Solution

Pick another name.

---

### E2141: A Contract Requirement That Omits `Self`

**Category**: Type Checking
**Severity**: Error

#### Description

A requirement says that a function of its name and shape is callable on `Self`. One that mentions
`Self` in neither its parameters nor its return type says nothing about the type being constrained.

#### Example

```flang
type Bad = contract {
    fn make(x: i32) i32                 // error[E2141]
}
```

#### Solution

Take `Self` (or `&Self`) as a parameter.

---

### E2142: A Projection No Bound Declares

**Category**: Type Checking
**Severity**: Error

#### Description

`X.Item` names the associated type `Item` of the contract bounding `X` (RFC-036). It is an error
when no contract in `X`'s bounds - its function's `where`, a type parameter list, or the bounds a
signature's types imply - declares `Item`, when `X` is not a type parameter, `Self` or another
projection (a projection on a concrete type is not a form: write the type).

#### Example

```flang
fn first(it: move $I) I.Elem? where I: Iterator     // error[E2142]: no `Elem`
fn f(p: Point.Item)                                 // error[E2142]: `Point` is not a type parameter
```

#### Solution

Bound the parameter by a contract that declares the associated type, or name the concrete type.

---

### E2143: A Malformed Associated-Type Argument

**Category**: Type Checking
**Severity**: Error

#### Description

`Name(Item = T)` pins and `Name(Item: B)` bounds one of a contract's associated types. It is an
error when the contract declares no such associated type, when one application constrains the same
one twice, when the name is not a single contract, or when the form is written outside a bound.

#### Example

```flang
where I: Iterator(Elem = i32)              // error[E2143]: `Iterator` declares no `Elem`
where I: Iterator(Item = i32, Item = u8)   // error[E2143]: `Item` twice
fn f(xs: List(Item = i32))                 // error[E2143]: not in a bound
```

#### Solution

Name an associated type the contract declares, once, in a bound.

---

### E2144: A Bound Naming a Later Type Parameter

**Category**: Type Checking
**Severity**: Error

#### Description

A struct's, enum's or contract's parameter bounds read in order: a bound may name an earlier
parameter and its associated types, never a later one.

#### Example

```flang
type Bad(F: fn(I.Item) bool, I: Iterator) = struct { f: F, it: I }   // error[E2144]
```

#### Solution

Declare the parameter the bound reads first: `type F(I: Iterator, G: fn(I.Item) bool) = struct { ... }`.

---

### E2145: `where` on a Type Declaration

**Category**: Parsing
**Severity**: Error

#### Description

A struct, enum or contract declares its parameters in a list, and each parameter's bound sits on
it there. `where` after the list, RFC-035's `contract(T) where T: B` included, is refused: each
position has one spelling.

#### Example

```flang
type Wrap(T) where T: copyable = struct { x: T }   // error[E2145]
```

#### Solution

Move the bound onto the parameter: `type Wrap(T: copyable)`.

---

### E2146: A Call Through an Unbounded Type Parameter

**Category**: Type Checking
**Severity**: Error

#### Description

A generic body calls a value whose type is one of its type parameters, and no bound says that
type is callable. Without a bound, nothing states what the call takes or returns, and inference
would settle it from whichever instantiation comes first. A function-type bound (`F: fn(T) bool`)
or a contract with an `op_call` requirement makes the call well-typed in the body.

#### Example

```flang
fn apply(x: i32, f: $F) i32 {
    return f(x)                         // error[E2146]
}
```

#### Solution

Bound the parameter by its shape: `fn apply(x: i32, f: $F) i32 where F: fn(i32) i32`.

---

### E2147: A Context Field of a Non-Copyable Type

**Category**: Type Checking
**Severity**: Error

#### Description

A `context` field's type must be copyable (RFC-038). A rebind copies its parent's fields into the
new link, and nothing releases a link's fields when its body ends, so a field that owned a
resource would gain a second owner on every rebind and never be released.

#### Example

```flang
context items: List(i32) = no_items     // error[E2147]: a `List` owns its buffer
```

#### Solution

Put shared or owned state in by reference, owned by the scope that rebinds:
`context items: &List(i32) = &empty_items`.

---

### E2148: A Context Default That Is Not Constant

**Category**: Type Checking
**Severity**: Error

#### Description

A `context` field's default fills the static root context, which exists before any code runs. It
must be a constant initializer: a literal, a negated number literal, a function name, a
payload-less variant, the address of a module constant, a pointer cast of such an address, or a
struct literal of those.

#### Example

```flang
context level: i32 = start()            // error[E2148]: a call runs code
```

#### Solution

Default to a constant and rebind to the computed value where it is known:
`context(level = start()) { run() }`.

---

### E2149: The Current Context Used Other Than Through a Field

**Category**: Type Checking
**Severity**: Error

#### Description

The current context is read only through its fields. It is not a value: a copy would carry every
reference field past the rebind that owns what they point at. It is never mutated in place and
has no address. So `let c = context`, `&context`, the address of a field, an assignment into one,
and a method call that takes the context (`context.m()` where `m` is not a field of function
type) are refused, and so is a call to `std.runtime.coro.context_address()` from outside the
standard library: only the coroutine runtime may take the context's address (RFC-005 D12).

#### Example

```flang
const c = context                       // error[E2149]
const p = &context.level                // error[E2149]
context.level = 3                       // error[E2149]
const a = context_address()             // error[E2149] in a program module
```

#### Solution

Read the field you need (`const level = context.level`), or rebind it for a scope:
`context(level = 3) { ... }`.

---

### E2150: No Visible Context Field of That Name

**Category**: Name Resolution
**Severity**: Error

#### Description

`context.f`, or a rebind's `f = v`, names no field visible from the module: neither one of its
own nor a `pub` one of a module it imports.

#### Example

```flang
import lib                              // declares `context secret: i32` without `pub`
const s = context.secret                // error[E2150]
```

#### Solution

Import the declaring module, or make the field `pub` there.

---

### E2151: A Rebind Naming One Field Twice

**Category**: Type Checking
**Severity**: Error

#### Description

Each field takes at most one new value per rebind.

#### Example

```flang
context(level = 1, level = 2) { run() } // error[E2151]
```

#### Solution

Name the field once, or nest a second rebind.

---

### E2152: An Ambiguous Context Field

**Category**: Name Resolution
**Severity**: Error

#### Description

Two context fields of the same name are visible from the module - two imported modules each
declare a `pub` one, or one of the module's own shares a name with an imported one.

#### Example

```flang
import a                                // pub context level: i32
import b                                // pub context level: i32
const l = context.level                 // error[E2152]
```

#### Solution

Rename one of the declarations, or stop importing one module where both are visible.

---

### E2153: A Positional Rebind Argument, or a `Context` Literal

**Category**: Type Checking
**Severity**: Error

#### Description

A rebind links to the current context and names the fields it replaces; it has no base, so a
positional argument is refused. No `Context` is built by a struct literal either.

#### Example

```flang
context(saved, level = 1) { run() }     // error[E2153]
const c = Context {}                    // error[E2153]
```

#### Solution

Name each field: `context(level = 1) { run() }`. To restore values captured earlier, rebind to
them field by field.

---

### E2154: Arrow-less Lambda Arity

**Category**: Type Checking
**Severity**: Error

#### Description

A lambda written without `=>` takes its parameters from the callable it is passed to: none, or one
named `it` (RFC-039). It is an error when that callable takes more than one parameter, or when
nothing says how many it takes (an unbounded generic parameter).

#### Example

```flang
fn combine(a: i32, b: i32, f: fn(i32, i32) i32) i32 { return f(a, b) }

combine(1, 2) { it }                    // error[E2154]
```

#### Solution

Name the parameters: `combine(1, 2) { a, b => a + b }`; or bound the callee's parameter by a
function type (`where F: fn(T) bool`).

---

### E2155: Name Case

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Types (structs, enums, aliases, contracts) and type parameters start with an uppercase letter;
functions start with a lowercase letter or `_` (RFC-039). The parser tells construction
(`Point { x = 1 }`) from a trailing lambda (`spawn { work() }`) by that first letter. `#foreign`
functions keep their C names.

#### Example

```flang
type point = struct { x: i32 }          // error[E2155]
fn Compute() i32 { return 1 }           // error[E2155]
```

#### Solution

Rename: `type Point = ...`, `fn compute() ...`.

---

### E2156: No Parameter Takes the Trailing Lambda

**Category**: Type Checking
**Severity**: Error

#### Description

A trailing lambda fills the callee's last callable parameter (a `fn(...)` type, or a type
parameter bounded by one), and every parameter after it must have a default (RFC-039). The
callee has no such parameter: none is callable, or a required one follows the last callable one.

#### Example

```flang
fn apply(f: fn(i32) i32, x: i32) i32 { return f(x) }

apply(3) { x => x }                     // error[E2156]: `x` follows `f` without a default
```

#### Solution

Pass the lambda inside the parentheses (`apply({ x => x }, 3)`), or move the callable parameter
last.

---

### E2157: A `#foreign struct` Field of a FLang Function Type

**Category**: Type Checking
**Severity**: Error

#### Description

A `fn(...)` value is a `{ code, env }` pair, which no C declaration lays out (RFC-037). A field of
a `#foreign struct` that holds a callback is a `#foreign fn(...)`, one C code pointer.

#### Example

```flang
type Callbacks = #foreign struct {
    on_key: fn(&u8, i32)                // error[E2157]
}
```

#### Solution

`on_key: #foreign fn(&u8, i32)`.

---

### E2158: A Non-Copyable Value Where Only a Copy Can Go

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Two sites are filled with a copy whatever the source: each element of `[v; n]`, which stores `v`
into every slot, and the payload of `r?.f`, which is `Some(v.f)` read through a reference. A
non-copyable value there would gain several owners. `move` does not help, unlike E2124: the value
is duplicated either way.

#### Example

```flang
let a = [open("f"); 2]              // error[E2158]
let x = r?.handle                   // error[E2158]
```

#### Solution

Build each element on its own (`[open("a"), open("b")]`), or read through a reference
(`r?.handle.fd`).

---

### E2159: An Opaque Type Used by Value

**Category**: Type Checking
**Severity**: Error

#### Description

An empty `#foreign struct {}` is an incomplete C type (RFC-044): C declares it and FLang never sees
its storage. It is held only behind a reference. A by-value parameter, return, field, binding,
array element or generic argument, a literal, a dereference, and `size_of` / `align_of` /
`type_info` of it are refused.

#### Example

```flang
type Window = #foreign struct {}

fn show(w: Window) {}                   // error[E2159]
```

#### Solution

`fn show(w: &Window)`, or `&Window?` where C may hand back null.

---

### E2160: A Union Literal Not Setting Exactly One Member

**Category**: Type Checking
**Severity**: Error

#### Description

A `#foreign union` literal writes one member and zeroes the rest of the storage, as C's designated
initializer does. Two members would overlap; none writes nothing.

#### Example

```flang
type Num = #foreign union { i: i32, f: f32 }

const n = Num { i = 1, f = 2.0 }        // error[E2160]
```

#### Solution

`Num { f = 2.0 }`.

---

### E2161: A Union Outside C Layout

**Category**: Type Checking
**Severity**: Error

#### Description

A union has no tag, so nothing says which member is live. It exists only in C layout: it is written
`#foreign union`, has at least one member, and each member is plain C data - a primitive, a
reference, an array of those, a `#foreign` struct or union, or a `#foreign fn`. An `owned` member
is refused: a release would not know which member to run on.

#### Example

```flang
type Slot = #foreign union {
    i: i32
    owned fd: i32                       // error[E2161]
}
```

#### Solution

Keep ownership outside the union, or use an `enum`, whose tag records the live variant.

---

### E2162: A Pattern on a Union

**Category**: Type Checking
**Severity**: Error

#### Description

A struct pattern on a union would match whatever the bytes hold: there is no tag to test.

#### Example

```flang
n match {
    Num { i } => i                      // error[E2162]
}
```

#### Solution

Read the member as a field (`n.i`), after testing whatever field the C API uses as its tag.

---

### E2163: `#it` on a Parameter No Arrow-less Lambda Fills

**Category**: Type Checking
**Severity**: Error

#### Description

`#it(name)` renames the one parameter of an arrow-less lambda (RFC-045), so the parameter it marks
must be a callable taking one argument: a function type, or a type parameter bounded by one.

#### Example

```flang
fn combine(#it(x) f: fn(i32, i32) i32) i32 { return f(1, 2) }   // error[E2163]
```

#### Solution

Remove the directive; callers name the parameters themselves (`{ a, b => a + b }`).

---

### E2164: `pub` on a Type No `pub` Owner Allows

**Category**: Name Resolution
**Severity**: Error

#### Description

`pub` exports a type from its module (RFC-046). A module-level type may be `pub`, and so may a type
nested in a `pub` struct or enum. A type declared in a function or block, in an anonymous body, or
in a type that is not `pub` cannot be reached from another module, so `pub` there is refused.

#### Example

```flang
type Private = struct {
    pub type Inner = i32   // error[E2164]
    i: Inner
}

pub fn main() i32 {
    pub type InFn = i32    // error[E2164]
    return 0
}
```

#### Solution

Drop the `pub`, or make the owner `pub`.

---

### E2165: Type Arguments a Type Does Not Declare

**Category**: Type Checking
**Severity**: Error

#### Description

A type written with arguments takes exactly the parameters its declaration names. A primitive, a
type parameter, a non-generic alias, and a non-generic struct or enum take none. A generic alias
takes all of its own: it is never partially applied (RFC-047).

#### Example

```flang
type Word = i32
type Box(T) = struct { v: T }
type Pairs(K, V) = (K, V)[]

const a: i32(u8) = 1        // error[E2165]
const b: Word(u8) = 2       // error[E2165]
const c: Box(i32, u8) = ... // error[E2165]
fn f(p: Pairs(i32)) {}      // error[E2165]
```

#### Solution

Drop the arguments, or give as many as the type declares.

---

### E2166: A Frame-Bound Value Returned From the Frame It Borrows

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A capturing closure borrows the bindings it captures, and so does any value holding one: a `fn`
value, a lazy iterator chain, a struct with such a field (spec 7.3, RFC-048). Returning one while it
borrows a binding of the function, a parameter's own slot included, would leave it pointing into
the frame the return ends. A value the caller lent goes back to it freely.

#### Example

```flang
fn multiples(xs: &List(i32), k: i32) FilterIter(SliceIterator(i32)) {
    return xs.iter().filter { it % k == 0 }    // error[E2166]: the closure borrows `k`
}
```

#### Solution

Return what the chain produces (`.to_list()`), or let the caller build the chain where it uses it.

---

### E2167: A Frame-Bound Value Stored Where It Outlives What It Borrows

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A frame-bound value (E2166) is stored only where it dies no later than the bindings it borrows:
not into a binding or container of an enclosing block, not through a reference into one, and, in a
lambda, not into a binding the lambda captures. A closure written in a loop body that borrows the
loop's bindings stays in that iteration.

#### Example

```flang
let fs: List(fn() i32) = list(4)
for i in 0..3 {
    const v = i * 10
    fs.push({ => v })            // error[E2167]: `v` ends with the iteration, `fs` outlives it
}
```

#### Solution

Collect the results instead of the closures, keep the container inside the block, or capture only
bindings that outlive the container.

---

### E2168: `owned` or `#scoped` Outside a Bound

**Category**: Type Checking
**Severity**: Error

#### Description

`owned fn(...)` (RFC-045) and `#scoped fn(...)` (RFC-048) describe a bound: the callee holds the
closure by value as `move $F` and decides how its frame lives. As a parameter's whole type either
stands for such a type parameter (`body: owned fn() i32` is `body: move $F where F: owned fn()
i32`); no field, binding or nested type has either type. A parameter whose type parameter carries
either bound is declared `move`. `owned` also does not combine with `#foreign`, which is one C code
pointer with no frame to keep.

#### Example

```flang
type Holder = struct {
    f: owned fn() i32                 // error[E2168]
}

fn run(body: $F) i32 where F: owned fn() i32 {    // error[E2168]: declare it `move`
    return body()
}
```

#### Solution

Hold the closure through a parameter, and release it when done:

```flang
fn run(body: owned fn() i32) i32 {
    const r = body()
    release(body)
    return r
}
```

---

### E2169: A Non-Copyable Value Captured by Copy

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A lambda filling a `#scoped fn` bound copies each binding that ends before the scope the closure
runs in (spec 7.3, RFC-048): a binding of a loop body inside an owned body, or every capture when
the receiver is not an owned body's parameter. A non-copyable value cannot be duplicated.

#### Example

```flang
for &name in names {
    let s = from_view(name)
    scope.launch { print(s) }    // error[E2169]: `s` is copied and an OwnedString does not copy
}
```

#### Solution

Take a reference outside the lambda and capture that, or move the value into storage the task owns.

---

### E2170: A Write to a Capture Held by Copy

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A closure that copies a capture (E2169) holds its own value; writing it would change nothing the
code that made the closure sees, so it is refused.

#### Example

```flang
for i in 0..n {
    scope.launch { i = i + 1 }    // error[E2170]
}
```

#### Solution

Keep the value in a local of the closure, or share state through a reference.

---

### E2171: `owned` on a Field That Holds a Reference

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A reference only borrows (RFC-050): copying one never makes a second owner, and nothing moves out
through one. So `owned` cannot mark a field whose type holds a reference - `&T`, a slice, or a
by-value field or variant payload that holds one.

#### Example

```flang
type Window = struct { at: &i32, len: usize }

type Direct = struct { owned at: &i32 }       // error[E2171]
type Nested = struct { owned view: Window }   // error[E2171]
type Slice = struct { owned items: i32[] }    // error[E2171]
```

#### Solution

A type that needs a pointer and must not be copied holds the pointer as a plain field and adds
`__unique: NoCopy`. A type that owns storage holds a `Buffer(T)` or `Memory`.

---

### E2136: A `&move` Parameter Outside `core`

**Category**: Semantic Analysis
**Severity**: Error

#### Description

`&move T` is the only parameter mode that empties storage the caller keeps: the callee may take the
value out, and must leave one behind (E2137). Because a caller cannot see at the call site that its
value is about to be replaced, the mode is declared in the core library alone, and every other
module reaches it through `core.memory`'s `swap`, `replace` and `install`. Calling such a function is
unrestricted.

#### Example

```flang
fn steal(slot: &move Handle) Handle {   // error[E2136] outside `core`
    return move slot.*
}

swap(&a, &b)                            // fine anywhere: core declares the slots
const old = replace(&h, Handle { fd = 3 })
```

#### Solution

Use `swap`, `replace` or `install`. A container that hands its own elements over does not need this
mode: it moves them out of its storage with `core.memory.take_slot`.

---

### E2137: A `&move` Slot Is Left Empty

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Taking the value out of a `&move` slot leaves it empty, and the caller still holds it. Every path
that leaves the function has to put a value back.

#### Example

```flang
pub fn take(a: &move $T) T {
    return move a.*             // error[E2137]: nothing was put back
}

pub fn replace(slot: &move $T, value: move T) T {
    let old = move slot.*
    slot.* = move value         // refilled on the only exit
    return old
}
```

#### Solution

Assign through the slot before returning, on every path. A function that has nothing to put back
takes `move T` instead and leaves the caller's binding dead.

---

### E2112: Assignment to Captured Variable (retired)

Retired by RFC-033. Captures are by reference, so an assignment to a captured name writes the
enclosing binding.

---

### E2113: Nested Capturing Closures Not Yet Supported (retired)

Retired by RFC-033. A nested closure takes each capture from the enclosing closure's environment.

---

### E2114: Scoped Mutability Violation

**Category**: Type Checking
**Severity**: Error

#### Description

A struct field was assigned from outside the module that defines the struct. Struct fields are publicly readable but writable only in the defining file (spec.md §8 *Scoped mutability*). The defining module owns the type's invariants; cross-module field writes would let any caller break them.

The check fires on direct assignment of the form `expr.field = value` whose receiver resolves to a `NominalType` with `Kind = Struct`. References auto-deref through the chain. Tuples are exempt (structural / anonymous, no defining module). Indexed assignment (`x.list[i] = v`) does not go through this check — it lowers to `op_index_ref`, which is a defined-by-design escape hatch on container types.

#### Example

```flang
// stdlib/std/collections/list.f defines List.
pub type List(T) = struct {
    ptr: &T
    len: usize
    cap: usize
    allocator: &Allocator?
}

pub fn pop(list: &List($T)) T? {
    if list.len == 0 { return null }
    list.len = list.len - 1                          // OK — same module
    let last: &T = list.ptr + list.len
    return last.*
}

// stdlib/std/collections/stack.f wraps List.
pub type Stack(T) = struct { inner: List(T) }

pub fn pop(self: &Stack($T)) T? {
    if self.inner.len == 0 { return null }
    self.inner.len = self.inner.len - 1              // error E2114
    let last: &T = self.inner.ptr + self.inner.len
    return last.*
}
```

#### Solution

Mutate through the defining type's own API. In the example, `Stack.pop` should delegate to `List.pop` (which is allowed to mutate `len` because it lives in `list.f`) instead of writing `self.inner.len` directly. When the API doesn't exist yet, add it to the defining module — that's the normal way the invariant boundary stays intact.

---

### E2092: `?` or `??` Has No Matching `op_try`

**Category**: Type Checking
**Severity**: Error

#### Description

The postfix `?` operator desugars to `op_try(operand) match { ... }`, and so does `a ?? b` when `a` is not an Option (RFC-040). The compiler reports E2092 when no `op_try` overload in scope accepts the operand's type, or when the one it picks does not return `TryResult(T, R)`.

#### Example

```flang
type Plain = struct { x: i32 }

fn caller() i32 {
    let p = Plain { x = 1 }
    let v = p?            // error E2092 — no op_try for Plain
    return v.x
}
```

#### Solution

Either define `fn op_try(self: Plain) TryResult(T, R)` for the operand type, or import a module that provides one (`core.option`, `std.result`).

---

### E2116: Unknown Compile-Time Name in #if Condition

**Category**: Directives
**Severity**: Error

#### Description

A `#if` condition referenced a compile-time name or member that does not exist in the closed, compiler-supplied context. The context is fully known, so an unknown name is always a mistake — it is never silently false. Valid roots are `platform` (`os`, `arch`) and `runtime` (`testing`, `release`, `env`).

#### Example

```flang
pub fn main() i32 {
    #if platform.oss == "windows" {  // error E2116: unknown compile-time member `oss`
        return 1
    }
    return 0
}
```

#### Solution

Fix the typo. Valid paths: `platform.os`, `platform.arch`, `runtime.testing`, `runtime.release`, `runtime.env["KEY"]`.

---

### E2117: #if Condition Is Not a Bool

**Category**: Directives
**Severity**: Error

#### Description

`#if` conditions follow FLang expression semantics and must evaluate to a bool. A bare string or integer is an error, exactly as `if platform.os { }` is invalid FLang.

#### Example

```flang
pub fn main() i32 {
    #if platform.os {  // error E2117: #if condition must be a bool
        return 1
    }
    return 0
}
```

#### Solution

Compare against a value: `#if(platform.os == "windows")`.

---

### E2118: Invalid Operand in #if Condition

**Category**: Directives
**Severity**: Error

#### Description

An operand in a `#if` condition was misused: an optional (`runtime.env["KEY"]` yields `String?`, following FLang `Dict` semantics) used or compared without unwrapping via `??`, non-bool operands to `and`/`or`/`!`, mismatched comparison operands, or an expression form the condition language does not allow (calls, casts, ranges, etc.).

#### Example

```flang
pub fn main() i32 {
    #if runtime.env["MODE"] == "release" {  // error E2118: unwrap with `??` first
        return 1
    }
    return 0
}
```

#### Solution

Unwrap optionals before comparing: `#if((runtime.env["MODE"] ?? "") == "release")`.

---

## W1XXX: Code Quality Warnings

### E2119: Template Expansion Depth Exceeded

**Category**: Source Generators
**Severity**: Error

#### Description

Generated code may itself contain generator invocations, which expand in turn. Each such nesting is one generation; an invocation at generation 8 is refused. Previously the expander stopped silently after 8 rounds and the missing symbols surfaced as unrelated errors later.

#### Example

```flang
#define(again, N: Ident) {
    #again(#(N))     // emits an invocation of itself, forever
}
#again(x)            // error[E2119]: Template expansion depth exceeded (8) at `#again`
```

### E2120: TypeInfo Member Not Available at This Point

**Category**: Source Generators
**Severity**: Error

#### Description

Compile-time code reads the same `TypeInfo` the runtime exposes, but not every member is known at every point, and reading one that is not is an error rather than a silent zero or an empty list. Templates expand before types are resolved, so `size`, `align`, field `offset` and `copyable` are not known there. A type named in a `#if` condition (`type_info(T)` on a type parameter, `type_info(Point)` on a nominal, `type_of(v)` on a value, spec §7.7) is a resolved type with no syntax behind it, so `name`, `kind` and `copyable` are available and `fields`, `variants`, `params` and `return_type` are not.

#### Example

```flang
#define(show_size, T: Type) {
    const SIZE = #(T.size)   // error[E2120]: `size` is not available at template time
}

fn probe(x: &$T) i32 {
    #if type_info(T).fields.len == 0 {   // error[E2120]: `fields` is not available on a type parameter in `#if`
        return 1
    }
    return 0
}
```

### E2121: Shift Count Out of Range

**Category**: Type Checking
**Severity**: Error

#### Description

A shift's result has the left operand's type, so a literal count at or beyond that type's bit width leaves nothing of the value (and the shift is out of range in the emitted C before the truncation). The count must be in `0..width-1` of the left operand's integer type; `isize`/`usize` are checked against their widest (64-bit) layout. Only counts written as integer literals are checked - a runtime count is not.

Widen the operand before shifting when the shifted-out bits are the point.

#### Example

```flang
let b: u8 = 0xF0
let x = (b & 0x07) << 18            // error[E2121]: Shift amount `18` is out of range for `u8` (0..7)
let y: u32 = (b as u32 & 0x07) << 18  // ok: the operand is u32 before the shift
```

### E2122: Integer Cast to a Reference

**Category**: Type Checking
**Severity**: Error

#### Description

`usize as &T` fabricates a reference from an integer. Copy-on-write parameters (spec §3.2) rest on
an escape analysis that follows addresses; an address that becomes an integer leaves it, and one
that comes back could be written through to reach a caller's value the callee only borrowed. The
outbound direction stays available under W2004, so an address can leave, it just cannot return.

The literal `0` is exempt: it is how a null reference is spelled while the language has no null
primitive, and a zero can never carry the address of a live value.

#### Example

```flang
let addr = p as usize               // warning[W2004]: allowed, reads the address
let back = addr as &i32             // error[E2122]: cannot cast an integer to a reference
let none: &i32 = 0usize as &i32     // ok: the null-reference idiom
```

#### Solution

Take the address of a value (`&x`) instead of rebuilding one. For pointer arithmetic use `&T + usize`,
which stays inside the type system: `base + (header + offset)` rather than
`(base as usize + header + offset) as &u8`.

### E2123: Use of a Moved Value

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A binding of a non-copyable type is either live or moved. `move` takes it to moved; using it after
that reads storage whose contents someone else is now responsible for releasing. An assignment takes
it back to live.

The check runs over the control-flow graph, and a value moved on *any* path into a merge is moved at
the merge - there are no drop flags. A `defer` body is checked where it *runs*, at scope exit, on
every path that leaves the scope; a `return expr` evaluates `expr` first (spec 4.1), so a return
that moves the value a defer touches leaves the defer reading a moved binding.

A binding declared inside a loop body is a new binding each iteration - a `let`, a match arm's
pattern binding - so the back edge carries no move into it. Only a binding that outlives the loop
can be moved twice by one.

#### Example

```flang
fn close(h: move FileHandle) i32

let h = open("a")
h.close()
return h.fd                     // error[E2123]: `h` was moved and cannot be used

if c { h2.close() }
h2.fd                           // error[E2123]: moved on one path
```

#### Solution

Move once. Where two consumers each need the value, give each its own. A call that both moves a
place and reads it is E2133.

---

### E2124: A Consuming Site Requires `move`

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A copy is reading an lvalue into a second location: the original keeps its storage and the result
gets its own, so for a non-copyable type both are responsible for one resource. The lvalue sites are
a rebinding, a struct-literal field (`S { f }` is `S { f = f }`), a variant payload, an element
store, and a return of a field, element or dereference. Writing `move` says the use is a transfer.
Where `move` cannot avoid the copy, the error is E2158.

Arguments are not among them: a parameter declares whether it takes ownership (RFC-033), and a
returned binding can only move. An rvalue is never a copy - it has no storage of its own, so nothing
is duplicated when it is bound or stored.

The message names the derivation chain, because virality is unreadable without it: a type several
hops from any `owned` still refuses to be copied.

#### Example

```flang
let h = open("f")
let b = h                       // error[E2124]: `FileHandle` is not copyable: field `fd` is `owned`
let c = move h                  // ok
```

#### Solution

Write `move`, or borrow instead: `&h` reads the lvalue without duplicating it, and so does anything
reached through a `&T` parameter.

---

### E2125: `move` Operand Is Not an Lvalue

**Category**: Semantic Analysis
**Severity**: Error

#### Description

`move` is a prefix operator over a place - the operand grammar is the grammar of an assignment
target (spec 3.4.1). An expression with no storage of its own leaves nothing behind to mark moved,
so there is nothing for the keyword to say.

The same code covers a place that cannot give its value to a `move` parameter (RFC-033): an element
stays in its container, and the value behind a reference stays with its owner, so the callee would
be a second owner. Inside a generic body - a combinator calling back a function that takes
ownership - the error is reported at the instantiation and names the callback parameter.

`move_to(src, dst)` (RFC-034) refuses non-copyable elements: a slice is a borrow, so its elements
stay with their owner. A container shifts its own storage with `core.memory.relocate`.

`move` itself takes a binding, a field of a binding the function owns, or the value in a `&move`
slot. Nothing behind a reference, in any module (RFC-050): a lent reference that let the value go
would be a way to take ownership of what it points at. Handing the place to a `move` parameter
follows the same rule as writing `move` in front of it, so `close(h.*)` on a lent `h: &Handle` is
refused.

#### Example

```flang
let n = move open(3)            // error[E2125]: a call result has no place to move from
let m = move 3                  // error[E2125]
let g = move h                  // ok

fn close(h: move FileHandle) i32
close(xs[0])                    // error[E2125]: the element stays in `xs`
close(p.*)                      // error[E2125]: `p` is a reference

fn steal(h: &Handle) { let taken = move h.* }   // error[E2125]: the value stays with its owner
```

#### Solution

Drop the `move`: a temporary is already a transfer. Take an element out of its container with
`pop`, `remove` or a drain. Through a reference, exchange the value instead: `replace(p, fresh)`
hands it back, and a slot that may be empty is a `T?`, taken with `replace(p, null)`.

---

### E2126: Assignment Over a Live Binding

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Assigning to a binding of a non-copyable type that still holds a value overwrites it, and whatever
it held is leaked. Assignment over a *moved* binding reinitializes it, and is fine.

A store through a reference (`p.* = v`, `self.field = v` with `self: &T`) is the same overwrite,
and the checker cannot see whether the slot holds a value, so a non-copyable value is never stored
that way (RFC-050).

#### Example

```flang
let h = open("a")
h = open("b")                   // error[E2126]: `h` is live
h.close()                       // close(h: move FileHandle)
h = open("b")                   // ok: reinitializes a moved binding

fn reopen(slot: &FileHandle) {
    slot.* = open("c")          // error[E2126]: stored through a reference
}
```

#### Solution

Consume the old value first. Through a reference, `install(slot, v)` releases the old value and
`replace(slot, v)` hands it back.

---

### E2127: Partial Move Outside the Declaring Module

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Moving a field takes the same rights as writing one: the module that declares a type owns its
invariants (spec 8, E2114). Inside that module a field of a binding the function owns may move
out, which is what lets a type disassemble itself in its own `deinit`; the base is then incomplete
until the field is assigned (E2123). Outside it, the move is refused, so a consuming library cannot
take a resource out of someone else's value. The rule covers `move base.field` and a field passed
to a `move` parameter alike.

#### Example

```flang
// outside std.list
let p = move l.ptr              // error[E2127]: `List` is declared in std.list
```

#### Solution

Ask the declaring module for a function that takes the value apart.

---

### E2128: A `move self` Receiver Reached Through a Reference

**Category**: Semantic Analysis
**Severity**: Error

#### Description

The receiver follows the picked overload's first parameter (RFC-033): `h.close()` with
`close(self: move FileHandle)` moves `h`. A receiver reached through a `&T` value or an `op_deref`
hop has no value of its own to give - the pointee stays with its owner - so a `move self` parameter
of a non-copyable type is not reachable that way.

#### Example

```flang
fn close(self: move FileHandle) i32

h.close()                       // ok: `h` is moved
let p = &h
p.close()                       // error[E2128]
rc.close()                      // error[E2128]: through `op_deref`
```

#### Solution

Call it on the owning binding, or take the value out of the wrapper first.

---

### E2129: `move` in Argument Position

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A function states ownership in its signature (RFC-033): `x: move T` takes ownership, `x: T` reads,
`x: &T` shares. The call site carries no marker, in argument or receiver position. Variant payloads
are not arguments and keep `move`, like struct literal fields.

#### Example

```flang
fn close(h: move FileHandle) i32

close(move h)                   // error[E2129]
(move h).close()                // error[E2129]
h.close()                       // ok: `h` is moved
Some(move h)                    // ok: a variant payload
```

#### Solution

Remove the `move`. If the call should take ownership, declare the parameter `move`.

---

### E2130: `move` on a Reference Parameter

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A reference is copyable; owning it says nothing about the value it refers to. Reported on function
declarations, lambdas and function types. Also reported on a `move` past the 64th parameter, which
a function type's mode mask cannot carry.

#### Example

```flang
fn keep(h: move &FileHandle)    // error[E2130]
```

#### Solution

Take `h: move FileHandle` to own the value, or `h: &FileHandle` to share it.

---

### E2131: Use That Needs Ownership the Function Does Not Have

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A by-value parameter without `move` is read access (RFC-033 rule 3). A copyable one follows the
copy rules of its type. A non-copyable one may be read and passed on to another `T` parameter;
anything that needs a copy or ownership - writing it or a field of it, sharing it with `&` or an
auto-referenced receiver, binding, returning or moving it - is refused.

A field moved out - with `move`, or into a `move` parameter - needs an owned base: a local or a
`move` parameter. A value reached through a reference, or a parameter without `move`, keeps its
fields, in the declaring module too (RFC-050). To take a field through a reference, put a value in
its place: `replace(&self.field, fresh)`.

A closure's captures are references to the enclosing bindings: the closure may read and write
them, and moving one out is refused. A capture of a parameter without `move` stays read-only.

A pattern binding names part of its scrutinee (spec 7.5), so it is owned only when the scrutinee
is. Out of storage the function does not own - a parameter without `move`, an element, a value
behind a reference - a binding cannot be moved out, and under a parameter without `move` it also
only reads. `??` on such a value, with a kept result, is the same move.

#### Example

```flang
fn keep(s: &Server, r: Route) {
    s.routes.push(r)            // error[E2131]: `r` is not owned here
}

fn reset(r: Route) {
    r.hits = 0                  // error[E2131]: writing it needs a copy
}

fn steal(s: &Session) i32 {
    return close(s.conn)        // error[E2131]: `s` is reached through a reference
}

fn take(o: Option(OwnedString)) OwnedString {
    return o match {
        Some(v) => v            // error[E2131]: `v` names part of `o`, which is not owned here
        None => from_view("")
    }
}

fn steal_too(s: &Session) i32 {
    let c = move s.conn         // error[E2131]: the same place, spelled with `move`
    return close(c)
}

fn swap_out(s: &Session) FileHandle {
    return replace(&s.conn, open(0)) // ok: the field is never left empty
}
```

#### Solution

Declare the parameter `move T` to own the value, or `&T` to write the caller's. To take a field out
of a value you only hold by reference, put another in its place with `replace`.

---

### E2132: A Non-Copyable Temporary Reaches No Owner

**Category**: Semantic Analysis
**Severity**: Error

#### Description

A temporary that lands where nothing takes ownership is never released (RFC-033 rule 8): a `T`
parameter, a read-only receiver, an address taken (`&f()`), an operator operand, a field read, a
discarded result. A `move` parameter, a binding, a `return`, a struct literal field and a `match`
scrutinee each take it. Sugar is checked as what it desugars to: `for x in e` is `e.iter()`, `e?` is
`op_try(e)`, `a ?? b` is `a match { Some(v) => v, None => b }`, so `b` goes where the result goes,
an operator resolved to `op_*` is that call, so `get(a + b)` is a temporary, and `$"..."` ends in
`to_string()`, so `println($"{x}".view)` is too.

Leaking is not wrong in itself, and the intended default is a warning a build can promote. The
diagnostic system has no per-diagnostic severity control yet, so it is an error until it does.

#### Example

```flang
route_count(make_server())      // error[E2132]
make_server()                   // error[E2132]: discarded
open("f").is_ok()               // error[E2132]: read-only receiver
peek(&open("f"))                // error[E2132]: the address of a temporary
make_a() == make_b()            // error[E2132]: operands are read
```

#### Solution

Bind it, and release the binding:

```flang
let s = make_server()
defer s.deinit()
route_count(s)
```

---

### E2133: A Call Moves or Shares a Place It Also Reads

**Category**: Semantic Analysis
**Severity**: Error

#### Description

Arguments evaluate left to right, but the call receives them together (RFC-033 rule 9). A place
passed to a `move` parameter, or shared with `&`, cannot also reach the call through another
argument when the overlap holds owned state: the argument itself is non-copyable, or the path to it
passes through an `owned` field or a container element. The callee would release or grow what it
is also reading. Two moves of one binding are E2123.

#### Example

```flang
fn take(n: i32, h: move FileHandle) i32
fn concat(self: &Bag, other: Bag)

take(h.fd, h)                   // error[E2133]: `fd` is `owned`
take(h.id, h)                   // ok: `id` is plain data
xs.concat(xs)                   // error[E2133]: one buffer shared and read
g(xs[0], &xs)                   // error[E2133]: the element lives in `xs`
```

#### Solution

Read what the call needs into a local first, or pass distinct values.

---

### W1001: Unused Variable

**Category**: Code Quality
**Severity**: Warning

#### Description

A variable was declared but never used in the function body.

#### Example

```flang
pub fn main() i32 {
    let x = 42      // warning: unused variable `x`
    return 0
}
```

#### Solution

Remove the variable or prefix it with `_` to indicate it is intentionally unused:

```flang
pub fn main() i32 {
    let _x = 42     // no warning
    return 0
}
```

---

### W1002: Shadowed Variable in Same Scope

**Category**: Code Quality
**Severity**: Warning

#### Description

A `let`/`const` declaration re-uses a name that's already bound in the *same* scope. Cross-scope shadowing (inner block shadowing outer) is still allowed without a warning — this warning only fires when the earlier binding becomes unreachable in the same block.

#### Example

```flang
pub fn main() i32 {
    const val: i32 = 1
    const val: i32 = 2  // warning[W1002]: `val` shadows an earlier declaration in the same scope
    return val
}
```

#### Solution

Rename one of the bindings. If the shadow is intentional (e.g., narrowing an option to its inner value), prefix the new name with `_` to suppress the warning.

---

### W1003: Unused Function

**Category**: Code Quality
**Severity**: Warning

#### Description

A function in one of the project's own modules is not reachable from any root through the recorded resolution edges (resolved call targets, operator picks, specializations and their overlay tables). Dispatch is recorded rather than name-matched, so protocol calls (`iter`/`next` from a for-loop, `op_eq` from `==`, defaulted-argument expressions, functions passed as values) always count as uses.

Roots: `main`; every `pub fn` when `flang.toml` says `kind = "lib"` (they are the library's API); any use outside a function body (a constant initializer); every `#intrinsic` function (the compiler reaches it by name, not through a call); every function named inside a `#if` directive's branches (the checker checks only the active branch, so the other records no edges - matched by name, both branches). In an executable, `pub` is **not** a root - every function must be reachable from `main`.

The analysis is off by default in `flang build` and enabled with `-W`/`--warn-unused`. A build does not check `test {}` bodies, so when the warning is enabled there, every non-`pub` function of a module that contains test blocks is treated as a root - it may exist only for its tests. The LSP checks test bodies and runs the analysis with those edges included, so no such allowance applies there.

#### Example

```flang
fn orphan() i32 { return 1 }   // warning[W1003]: unused function `orphan`

pub fn main() i32 { return 0 }
```

#### Solution

Remove the function, or prefix its name with `_` to keep it intentionally:

```flang
fn _orphan() i32 { return 1 }  // no warning
```

---

### W1004: Unused Import

**Category**: Code Quality
**Severity**: Warning

#### Description

An `import` no recorded resolution edge lands in: nothing the importing file uses - calls, operators, field accesses, constants, or type citations in its declarations - comes from the imported module or from anything that module re-exports through `pub import`. Enabled together with W1003 (`-W`/`--warn-unused` on a build; the LSP's home turf).

Conservative skips, because a build's edges are incomplete exactly there: a module with `test {}` blocks keeps all its imports (test bodies are unchecked and may be the only use); a module that declares or invokes source generators keeps its imports (generated code records against chunk files); an import of a module that exports type aliases is kept (an alias expanding to a non-nominal leaves no trace); an import of a module defining a function named inside one of the file's `#if` branches is kept (the inactive branch is never checked). `pub import` never warns - re-export is its purpose.

#### Example

```flang
import std.deque   // warning[W1004]: unused import `std.deque`
import std.list

pub fn main() i32 {
    let xs: List(i32) = list(1)
    return xs.len as i32
}
```

#### Solution

Remove the import.

---

### W1005: Unused Loop Label

**Category**: Code Quality
**Severity**: Warning

#### Description

A loop carries a label no `break` or `continue` names (RFC-042).

#### Example

```flang
outer: for i in 0..3 {   // warning[W1005]: label `outer` is never used
    total = total + i
}
```

#### Solution

Remove the label.

---

## W2XXX: Semantic Analysis Warnings

### W2001: Deprecated Type Usage

**Category**: Semantic Analysis
**Severity**: Warning

#### Description

A type marked with `#deprecated` was used. The deprecation message (if provided) explains what to use instead.

#### Example

```flang
#deprecated("use NewFoo instead")
struct OldFoo { x: i32 }

pub fn main() i32 {
    let f: OldFoo = OldFoo { x: 1 }  // warning[W2001]: type `OldFoo` is deprecated: use NewFoo instead
    return 0
}
```

#### Solution

Replace usage of the deprecated type with the suggested alternative.

---

### W2002: Deprecated Function Call

**Category**: Semantic Analysis
**Severity**: Warning

#### Description

A function marked with `#deprecated` was called. The deprecation message (if provided) explains what to use instead.

#### Example

```flang
#deprecated("use bar() instead")
fn foo() i32 { return 42 }

pub fn main() i32 {
    let x: i32 = foo()  // warning[W2002]: function `foo` is deprecated: use bar() instead
    return 0
}
```

#### Solution

Replace the call with the suggested alternative function.

---

### W2003: Unknown Directive

**Category**: Semantic Analysis
**Severity**: Warning

#### Description

A directive was used that the compiler does not recognize. This may indicate a typo or a directive from a future version.

#### Example

```flang
#noexist
fn foo() i32 { return 42 }  // warning[W2003]: unknown directive `#noexist`
```

#### Solution

Check the directive name for typos. Known directives: `#foreign`, `#deprecated`, `#inline`, `#simd`,
`#allow`.

### W2004: Reference Cast to an Integer

**Category**: Type Checking
**Severity**: Warning

#### Description

`&T as usize` reads an address as a number. Null checks, containment checks and pointer identity all
need it, and it stays available - but it is the outbound half of laundering a reference through an
integer, so the cast is called out where it happens. The return trip is refused for every integer
except the literal `0` (E2122), which is how a null reference is spelled; a zero cannot carry the
address of a live value, so `0usize as &T` is not a way back.

#### Example

```flang
#allow(W2004)
pub fn deinit(self: &OwnedString) {
    if self.ptr as usize == 0 {     // silent: the declaration allows W2004
        return
    }
}

fn is_null(p: &u8) bool {
    return p as usize == 0          // warning[W2004]
}
```

#### Solution

If the cast is deliberate, name the code on the enclosing declaration with `#allow(W2004)`. Several
codes may be listed: `#allow(W2004, W1002)`.

---

### W2005: `move` at a Site That Does Not Consume

**Category**: Semantic Analysis
**Severity**: Warning

#### Description

A binding, struct literal field or element store consumes a place of a non-copyable type. Written
over a copyable one the keyword does nothing. It is a warning rather than an error so a `move` that
outlives its type becoming copyable does not break the build.

A type parameter is the exception: in a generic body `move value` where `value: T` is written once
and serves every instantiation, so it is diagnosed against the type as written.

#### Example

```flang
let n = 3
let m = move n                  // warning[W2005]: `i32` is copyable
```

#### Solution

Drop the `move`.

---

### W2006: A Non-Copyable Value Never Released

**Category**: Semantic Analysis
**Severity**: Warning

#### Description

A non-copyable value a scope owns - a `let`, a `move` parameter, a `for` variable - has to leave it
on every path: moved, returned, or handed to a `move` parameter. One still live at an exit is never
released. The exits are the end of a block, `return`, `break`, `continue` and `?`; the defers run
first, so `defer x.deinit()` counts. A value moved on some paths only is reported too. A generic
body is checked at each instantiation and reported once, at the line in the body.

A `match` over an owned place takes it apart: an arm that moves a binding out spends the place and
owes the release of every other binding it took, and an arm whose variant carries only copyable
payloads leaves it holding nothing, as `null` and `Value.Null` do. Over a temporary the arms own
their bindings. A call returning `never`, and a `loop` with no `break`, end the path. A binding
that holds nothing and is shared by reference counts as live again: the callee may fill it.

`deinit` is not special: it releases because it takes its value by `move`. The hint names it when
the type declares one. A chain ends where its resource leaves the language: `leak(value)` takes
ownership and releases nothing, and its own body is the one the check trusts (RFC-043).

#### Example

```flang
let h = open(3)
return h.fd                     // warning[W2006]: `h` is still live at this `return`

let b = string_builder(16)
if ok {
    return b.to_string()        // warning[W2006]: `b` is not released on every path
}
```

#### Solution

Move the value on every path, or release it with `defer x.deinit()` after its declaration.

---

### W2007: Redundant `owned` on a Non-Copyable Field

**Category**: Semantic Analysis
**Severity**: Warning

#### Description

`owned` makes a field's struct non-copyable (RFC-028). A field whose type is already non-copyable -
a `Memory`, a container, a type with an `owned` field of its own - does that by itself, so the
qualifier changes nothing. A field of a type parameter is not redundant: without `owned` the struct
copies whenever its argument does.

#### Example

```flang
type Server(T) = struct {
    owned log: FileHandle       // warning[W2007]: `FileHandle` is already not copyable
    owned value: T              // fine: `T` may be copyable
}
```

#### Solution

Drop the `owned`.

---

### I2001: Redundant `move` on a Returned Binding

**Category**: Semantic Analysis
**Severity**: Info

#### Description

A returned binding can only move, so `return move h` says what `return h` already does. A note
rather than a warning: the marker is harmless. Not reported inside generic bodies.

#### Example

```flang
let h = open("f")
return move h                   // info[I2001]
```

#### Solution

Write `return h`.

---

## See Also

- `lib/flang_core/src/diagnostic.f` - Diagnostic infrastructure and rendering
- `lib/flang_typer/src/error_codes.f` - Error code definitions
- `lib/flang_typer/src/reporter.f` - Diagnostic construction from the checker
- `lib/flang_typer/src/checker.f` - Type checking implementation
- `lib/flang_driver/src/lower.f` - FIR lowering implementation

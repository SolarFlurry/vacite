# Language Overview

TODO: Not all features described here are implemented. To name a few:
- String interpolation
- Raw identifiers
- Standard library io
- String escapes
- `case`
- and some more

## Introduction

Hello, what you are reading is an overview of the Vacite scripting language. This article assumes
knowledge of basic programming fundamentals, such as variables, control flow, types and memory
management.

## Hello World

This is a Hello World program in Vacite, utilising the standard library, which may not be available
in certain environments.

```vacite
let std = @import "std";
let io = std.io;

func main() void {
    io.stdout.println("Hello, World!");
}
```

Save this code to a `.vac` file, then run it with the standard runtime using `vacite <file>`.

## Declaring Variables

A variable declaration binds an identifier to a value which lasts until the end of the current
scope.

```vacite
let x int = 0; -- declares a variable `x` with type `int`
```

Declaring variables with a type is optional, as the compiler can infer the type from the initial
expression.

Variables declared with `let` are immutable. This is the preferred way to declare variables. To
declare a mutable variable, use `var`:

```vacite
var mutable = 3;
mutable = 9; -- can be mutated
```

Variables must have an initial expression. Declaring a variable without an initial expression
results in a compile error.

```vacite
let x str; -- Error here, variable was declared without an initial expression
```

It is recommended to use 'zero' values when an initial expression is not desired:
- `int` and `real` use `0`
- `str` uses `""`
- `bool` uses `false`

Any declaration or expression that ends in a right brace (`}`) does not need a semicolon delimiting
it.

## Assignment

The `=` operator assigns a value to a variable or location.

```vacite
x = 42; -- assigns 42 to variable x
```

## Identifiers

Valid identifiers use the regex `[a-zA-Z][a-zA-Z0-9\-]*`, or raw identifiers can be used if you
require other characters or keywords: `` `pi π` ``

```vacite
foo-bar
i
`hello world`
```

## Literals

### Numbers

Integer literals are sequences of digits. Currently, there are only base 10 literals.

```vacite
1234
42
3
```

Float literals use dot notation:

```vacite
10.34
8.5
6.001
```

### Strings and Characters

String literals are enclosed in `"`, and characters in `'`:

```vacite
"Hello, World!"
'v'
'\n' -- newline
```

#### Multi-line strings

Multi-line strings start with `\\`. They also serve as 'raw' string literals. If a multi-line string
token has another one following it, a newline character is appended:

```vacite
assert(
    \\Hello,
    \\ World!
    \\ \\:P
    == "Hello,\n World!\n \\\\:P"
);
```

Comments are not allowed between multi-line string tokens.

#### Escapes

- `\n` - newline (`0x0A`)
- `\\` - backslash (`\`)
- `\"` - double quote
- `\'` - single quote

#### Interpolation

You can interpolate a string by using `\(expr)` in the middle of a string:

```vacite
let a = "amazing";

io.stdout.println("Hello \(a) world!");
```

## Comments

Comments start with `--`. There are no multi-line comments in Vacite:

```vacite
-- a comment

-- comments can be used for documentation. There is no special syntax.
let Pos = { int, int }
```

## Control Flow

There are 3 control flow constructs in Vacite, each of which can be used in an expression.

### `if`

The `if` expression evaluates the 'then' branch if the condition supplied is true, else it evaluates
the 'else' branch.

```vacite
if x >= 0 {
    -- x is positive
}
```

If expressions can be used as an expression like so:

```vacite
if some-bool: 3 else: 42;
```

The two branches of an `if` must have the same type, or be able to coerce to the same type.

### `for`

The `for` expression is used for looping. There are multiple forms of the `for` expression. The
example below uses a post-expression.

```vacite
var i = 0;
for i < 5; i += 1 {
    io.stdout.print("\(i)\n"); -- 0, 1, 2, 3, 4
}
```

You can use a `for` loop like a `while` loop in other languages by dropping the post expression.

```vacite
for c.is-digit() {
    c = next-char();
}
```

By dropping the conditional expression itself, you can get a loop that goes forever, until a `break`.

```vacite
for {} -- infinite loop
```

You can loop through an iterator like so:

```vacite
for 0..5 -> let i {
    -- prints 0, 1, 2, 3, 4
    io.stdout.print("\(i)\n");
}

-- That is equivalent to this:
var i = 0;
for i < 5; i += 1 {
    io.stdout.print("\(i)\n");
}
```

Strings are also an iterator:

```vacite
let string = "hello world";

-- prints "HELLO WORLD"
for string -> let c {
    io.stdout.write-char(c.upper());
} 
```

### `case`

The `case` expression is similar to the equivalent in Haskell, or `match` in Rust or `switch` in
Zig. There are multiple branches that must return the same type:

```vacite
io.stdout.println(case c {
    'A'..='Z': "UPPERCASE",
    'a'..='z': "lowercase",
    '@': "(around-case)?",
    else: "nO cAsE"
});
```

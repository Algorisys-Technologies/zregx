# Pattern syntax

zregx uses the syntax of Rust's [`regex`](https://docs.rs/regex) crate. A
pattern that works there works here, with the same meaning. This page lists
every construct. Each example below is checked by
`tests/doc_examples.zig` ("docs: syntax reference examples").

Matching works on bytes. By default a pattern must match valid UTF-8, and
`.`, classes and `\b` work on Unicode codepoints. See
[Unicode and bytes](#unicode-and-bytes).

## Characters

| Syntax | Meaning | Example |
|---|---|---|
| `x` | The character `x` | |
| `.` | Any character except `\n`. With the `s` flag, any character. | `a.c` finds `abc` in `"a\nc abc"`, not `a\nc` |
| `\.`, `\*`, `\\`, … | A meta character, literally | `\.\*\?` matches `.*?` |
| `\t \n \r \f \v \a` | Tab, newline, carriage return, form feed, vertical tab, bell | |
| `\x7F` | Byte or codepoint with two hex digits | `\x41` is `A` |
| `\x{10FFFF}` | Any codepoint, in hex | `\x{263A}` is `☺` |
| `\u007F`, `\u{7F}` | Codepoint with four hex digits, or any number in braces | `\u{1F600}` is `😀` |
| `\U0000007F`, `\U{7F}` | Codepoint with eight hex digits, or any number in braces | |

Any ASCII punctuation may be escaped to match itself. Escaping a letter
or digit that has no meaning (such as `\y`) is an error.

## Character classes

| Syntax | Meaning |
|---|---|
| `[xyz]` | One of `x`, `y`, `z` |
| `[^xyz]` | Any character except those |
| `[a-z]` | A range |
| `[[:alpha:]]` | An ASCII class (see below) |
| `[^[:alpha:]]`, `[[:^alpha:]]` | A negated ASCII class |
| `[x[^xyz]]` | A nested class: the union of `x` and `[^xyz]` |
| `[a-z&&[^aeiou]]` | Intersection: consonants. Finds `bcd` in `aeibcd` |
| `[\w--\d]` | Difference: word characters that are not digits |
| `[a-g~~c-k]` | Symmetric difference: in one set, not both (`a-b`, `h-k`) |

Inside a class, ranges bind tightest, then union. `&&`, `--` and `~~` share
the loosest level and apply left to right, so `[\pL--\p{Greek}&&\p{Lu}]`
means `[[\pL--\p{Greek}]&&\p{Lu}]`: uppercase letters that are not Greek.
Write `[\[\]]` for the brackets themselves.

### Perl classes

| Syntax | Unicode mode (default) | With `(?-u)` |
|---|---|---|
| `\d` | `\p{Nd}`: any decimal digit, such as `٣` | `[0-9]` |
| `\s` | `\p{White_Space}` | `[\t\n\v\f\r ]` |
| `\w` | Letters, marks, digits, connector punctuation, join controls | `[0-9A-Za-z_]` |
| `\D \S \W` | The negations | |

So `\d+` finds `٣4` in `x٣4`, while `(?-u:\d)+` finds only `4`.

### ASCII classes

Use inside brackets: `[[:alpha:]]`. Negate with `[[:^alpha:]]`.

`alnum`, `alpha`, `ascii`, `blank`, `cntrl`, `digit`, `graph`, `lower`,
`print`, `punct`, `space`, `upper`, `word`, `xdigit`. They are ASCII-only
in every mode, as in Rust.

### Unicode classes

| Syntax | Meaning |
|---|---|
| `\pL`, `\p{L}`, `\p{Letter}` | General category, by short or long name |
| `\p{Greek}`, `\p{sc=Greek}`, `\p{Script=Grek}` | Script |
| `\p{scx=Grek}` | Script extensions |
| `\p{Emoji_Presentation}`, `\p{White_Space}`, … | Binary properties |
| `\p{Age=1.1}` | Characters assigned in that Unicode version or earlier |
| `\p{WB=ALetter}`, `\p{GCB=…}`, `\p{SB=…}` | Word, grapheme cluster and sentence break properties |
| `\p{Any}`, `\p{ASCII}`, `\p{Assigned}` | Special classes |
| `\PL`, `\P{Greek}`, `\p{sc!=Greek}` | Negations |

Names are matched loosely, as in Unicode: case, spaces, `_` and `-` are
ignored, so `\p{script=greek}` works. The tables are Unicode 18.0.0.

`\p{Klingon}` fails with `unicode_property_not_found`, and
`\p{sc=Klingon}` with `unicode_property_value_not_found`.

## Repetition

| Syntax | Meaning |
|---|---|
| `x*` | Zero or more, as many as possible |
| `x+` | One or more |
| `x?` | Zero or one |
| `x{n}` | Exactly `n` |
| `x{n,}` | At least `n` |
| `x{n,m}` | From `n` to `m` |
| `x*? x+? x?? x{n,}? x{n,m}?` | The lazy forms: as few as possible |

On `aaaa`, `a{2,3}` matches `aaa` and `a{2,3}?` matches `aa`. The `U` flag
swaps greedy and lazy: `(?U)a+` matches one `a`.

Large counted repetitions copy their operand. `\w{1000}` is a thousand
copies of a Unicode class. The `size_limit` option stops a pattern that
gets too big (`error.PatternTooBig`).

## Alternation and groups

| Syntax | Meaning |
|---|---|
| `x\|y` | `x` or `y`. The first alternative that matches wins (leftmost-first) |
| `(x)` | Numbered capture group. Groups count from 1, by their `(`. |
| `(?P<name>x)`, `(?<name>x)` | Named capture group. It also has a number. |
| `(?:x)` | Group without capturing |
| `(?flags)` | Set flags for the rest of the current group |
| `(?flags:x)` | Set flags for `x` only |

Leftmost-first means `sam|samwise` matches `sam` in `samwise`. This is the
Perl rule, not the POSIX longest-match rule. Put the longer alternative
first if you want it.

A group name starts with a letter or `_` and may also contain digits, `.`,
`[` and `]`. A name may appear only once per pattern.

## Anchors and word boundaries

| Syntax | Meaning |
|---|---|
| `^` | Start of text. With `m`, also just after a line terminator |
| `$` | End of text. With `m`, also just before a line terminator |
| `\A` | Start of text, always |
| `\z` | End of text, always |
| `\b` | Word boundary: a `\w` on exactly one side |
| `\B` | Not a word boundary |
| `\b{start}`, `\<` | Start of a word: `\W` or text start before, `\w` after |
| `\b{end}`, `\>` | End of a word: `\w` before, `\W` or text end after |
| `\b{start-half}` | `\W` or text start before. Nothing is required after. |
| `\b{end-half}` | `\W` or text end after. Nothing is required before. |

Without `m`, `$` matches only at the very end: `a$` does not match `"a\n"`.
That is unlike Perl and PCRE, where `$` also matches before a final
newline. Use `(?m)a$` for that.

With the `R` flag, `^` and `$` in multi-line mode treat `\r`, `\n` and
`\r\n` as line terminators, and never match between `\r` and `\n`. So
`(?Rm)a$` matches `a` in `"a\r\n"`.

In Unicode mode, `\b` uses the Unicode `\w`. `\bé` finds the second `é` in
`café é`, not the one in `café`. With `(?-u:\b)` only ASCII letters count
as word characters, so `(?-u:\b)é` finds the first one. The ASCII form is
much faster on non-ASCII text (see [performance](performance.md)).

## Flags

Set flags inside the pattern with `(?flags)` or `(?flags:x)`. A `-` turns
the flags after it off: `(?i-s:x)`. The same flags exist as fields of
`zregx.Options`. A flag in the pattern overrides the option.

| Flag | Option field | Meaning |
|---|---|---|
| `i` | `case_insensitive` | Case-insensitive, with Unicode simple case folding |
| `m` | `multi_line` | `^` and `$` also match at line boundaries |
| `s` | `dot_matches_new_line` | `.` also matches `\n` |
| `U` | `swap_greed` | Swap greedy and lazy repetition |
| `u` | `unicode` (on by default) | Unicode classes, `.`, `\b` and case folding |
| `R` | `crlf` | CRLF mode for `^`, `$` and `.` |
| `x` | `ignore_whitespace` | Ignore whitespace; `#` starts a comment to end of line |

Case folding is simple folding: one codepoint to one codepoint. `(?i)k`
matches the Kelvin sign `K` (U+212A). `(?i)straße` matches `STRAẞE`, but
not `STRASSE`, because `ß` to `SS` is a full (one-to-many) folding.

In `x` mode, escape a space to match it: `(?x) a \  b # comment` matches
`a b`.

## Unicode and bytes

zregx matches bytes. Two options decide how a pattern treats them:

- **`unicode`** (flag `u`). On: `.`, classes, `\w`, `\d`, `\s`, `\b` and
  `i` work on codepoints, and `.` matches a whole UTF-8 sequence. Off: they
  work on bytes, and `\w` means `[0-9A-Za-z_]`. You can turn it off for part
  of a pattern with `(?-u:…)`.
- **`utf8`** (option only). On (the default): every match must be valid
  UTF-8, so a pattern that could match invalid UTF-8 (such as `(?-u:\xFF)`)
  is rejected, and empty matches never split a codepoint. Off: matches may
  be any bytes.

To search binary data, turn `utf8` off and use `(?-u)`:

```zig
var re = try zregx.Regex.compile(gpa, "(?-u:\\xFF)", .{ .utf8 = false });
```

The haystack itself may always contain invalid UTF-8. In Unicode mode,
`.` and classes never match an invalid byte: `.` on `"\xFF"` finds nothing.

## What is not supported

These features cannot run in linear time, so zregx rejects them with an
error rather than run them slowly:

| Feature | Example | Error kind |
|---|---|---|
| Backreferences | `(a)\1` | `unsupported_backreference` |
| Look-ahead, look-behind | `a(?=b)`, `(?<=a)b` | `unsupported_look_around` |

Also not supported, as in Rust: atomic groups, possessive quantifiers,
recursion, conditionals, `\K`, `\Q…\E`, and the POSIX leftmost-longest
match rule. Octal escapes such as `\123` are off by default, so `\1` is
reported as a backreference. The syntax layer can turn them on
(`syntax.Config.octal`).

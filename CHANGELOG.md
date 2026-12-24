## Unreleased

### Fixes
- `decimal/1`:
    - Fix bounded `[min, max]` generation to cover full fractional precision within the interval instead of only low coefficients
    - Enforce `:precision` accurately for both unbounded and bounded decimals without rounding past `:max`, and reject impossible precision bounds upfront
    - Apply `adjust_exp/1` consistently for upper-bounded `{nil, max}` generation and handle `±Infinity` / `NaN` / invalid bounds cleanly
- `duration/1`:
    - Fix keyword list `:max` option crashing due to updating `:min` instead of `:max`
    - Combine `:second` and `:microsecond` bounds into total microseconds and validate `min <= max` upfront so overlapping sub-second ranges no longer crash
    - Include `:week` and microsecond precision `0..6` in unbounded `duration/0` and clarify bound documentation
- `ip_address/1`:
    - Validate CIDR prefix length bounds (`0..32` for IPv4, `0..128` for IPv6) and reject invalid option types with `ArgumentError`
- `datetime/1`:
    - Validate `:min <= :max` (including sub-second bounds) and generate bounded ranges with microsecond precision
    - Make unbounded `datetime/0` deterministic by anchoring to a fixed epoch (`~U[2000-01-01 00:00:00Z]`) instead of `DateTime.utc_now/0`
- `more_float/1`:
    - Validate upfront when `:exclude_min?` / `:exclude_max?` produce an empty range or invalid options
- `domain/1`:
    - Always generate at least one subdomain label (preventing bare TLDs without a dot)
- `email/1`:
    - Enforce `:max_length` when custom `:domains` are provided and clamp generated domain `:max_length` to avoid crashing when `:max_length >= 258`
- `sample/2`:
    - Validate non-negative `:min_length` / `:max_length` and ensure `:min_length <= length(enum)`
- `from_regex/2`:
    - Fix `\h` / `\H` to include horizontal tab (`\t`)
    - Fix negative character classes `[^...]` for `\v`/`\V`, `:character_set`, `:caseless` (`/i`), and empty complements
    - Fix trailing and union-adjacent negative lookarounds (`a(?!b)`, `(a(?!b)|c)`) crashing AST parsing, and run zero-width assertion filtering after anchor expansion
    - Fix `{m,n}` repetition parsing for unanchored braces (`a{foo}b{3}`), `{}` / `{,}`, and possessive quantifiers (`*+`, `++`, `?+`, `{m,n}+`)
    - Fix empty unions (`|a`, `a|`, `a||b`, `(|)`, `^a|$`) and empty groups (`a()b`)
    - Fix `\cX` control character escapes and 0–2 digit `\x` hex escapes
    - Fix `/x` extended mode stripping `#`, `\n`, escaped whitespace, `\]`, `\\#`, and inline comments containing `[` or `#`
    - Fix atomic groups `(?>...)` with nested groups or escaped pipes and lookarounds containing character classes
    - Fix `AST.merge_concat/2` tuple pattern so literals collapse after anchors and meta sequences
    - Fix `:max_length` validation for exact quantifiers `{m}`, multi-part concatenations, infeasible union branch pruning, and short multiline prefix slicing
    - Support Python-style named groups `(?P<name>...)` and raise `UnsupportedToken` cleanly for inline modifiers, PCRE verbs, `\B`, and non-ASCII invalid ranges/escapes
    - Emit a warning when the unsupported `/u` modifier is used

### Internal
- Precompile IANA special IP ranges and use bitstring matching in `ip_address/1`
- Replace regex compilation in `MoreStreamData.Domain.label_gen/1` with direct `StreamData` combinators, precompute TLD length buckets at compile time, and cap label count in `domain/1`
- Flatten regex `:concat` and `:union` AST nodes to n-ary lists for uniform union sampling and linear concatenation, and propagate `:max_length` length budgets through `Strategy`
- Hoist `url/0`'s printable ASCII list to a module attribute and replace `StreamData.bind/2` + `StreamData.constant/1` with `StreamData.map/2` across generators
- Fix broken typespecs, documentation links/examples, and test assertions

### 0.8.1 [2026-05-12]
- `from_regex/2`:
    - Add `:max_length` hint option

## 0.8.0 [2026-05-08]

### New features
- `from_regex/2`:
    - Add `UnsupportedToken` exception and improve error handling and logging

## 0.7.1 [2026-05-07]

### Internal
- Update `:decimal` version. See [CVE-2026-32686](https://cna.erlef.org/cves/CVE-2026-32686.html)

## 0.7.0 [2026-05-06]

### Breaking changes
- Remove `from_proto/1`. The code adds an unnecessary dependency (`protobuf`) for most cases, and is trivial to implement.

## 0.6.1 [2026-05-02]

### Fixes
- `from_regex/2`:
    - Fix codepoints being treated as multiple literal bytes. For example the character `’` (8217) was previously being treated as the codepoints 226, 128, 253.

## 0.6.0 [2026-04-29]

### New features
- `email/1`
    - Add `:max_length` option

## 0.5.1 [2026-04-25]

### Fixes
- `from_regex/2`:
    - Fix group inside negative lookahead and negative lookbehind creating invalid AST


## 0.5.0 [2026-04-25]

### New features
- `from_regex/2`:
    - Add support for negative lookahead and negative lookbehind assertions

### Fixes
- `from_regex/2`:
    - Treat escaped `/` character as literal instead of returning error

## 0.4.0 [2026-04-21]

### New features
- `sample/2`: Samples elements from an input enum in random order

## 0.3.4 [2026-04-17]

### Fixes
- `from_regex/2`:
    - Union of empty string and pattern. For example `~r/^(|foo)$/` which matches the empty string `""` or the literal `"foo"` would previously raise
    - Edge case of `~r//` failing

## 0.3.3 [2026-04-16]

### Fixes
- `from_regex/2`:
    - Fix regression for strings of length = 1

## 0.3.2 [2026-04-16]

### Fixes
- `from_regex/2`:
    - Fix line and string anchors (`\A, ^, $, \z`) not working in unions. For example the regex `~r/^a$|^b$/` would previously raise

### New features
- `from_regex/2`:
    - Limited support for atomic groups `(?>...)`. Generates values based on the first group option

## 0.3.1 [2026-04-06]

### New features
- `from_regex/2`:
    - Add `:character_set` option

## 0.3.0 [2026-04-04]

### Fixes
- `from_regex/1`:
    - Ignore inline comments `(?# )`
    - Generate characters from extended ASCII range and non-printable characters

### New features
- `from_regex/1`:
    - Add support for `:extended` (`/x`) modifier
    - Add support for `:multiline` (`/m`) modifier
    - Add support for `:firstline` (`/f`) modifier
    - Add support for `:dotall` (`/s`) modifier

## 0.2.0 [2026-03-30]

### New features
- `from_proto/1`
- `from_regex/1`:
    - Add support for `:caseless` (`/i`) modifier
    - Do not generate full text matching strings unless `^` and/or `$` are included

### Breaking changes
- Remove `timezone/0` generator

## 0.1.0 [2026-03-25]
Initial version

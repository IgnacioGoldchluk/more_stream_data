## Unreleased

### New features
- `from_regex/2`:
    - Add `fullmatch?: boolean()` option (default `false`) to match the full string without unanchored prefix/suffix padding (mirroring Hypothesis's `fullmatch=True`)
    - Add `:alphabet` option (`String.t()`, `Range.t()`, list, or `MapSet`) to constrain generated characters across classes, `.`, meta sequences, and unanchored padding
    - Add full Unicode mode (`/u`, `(*UTF)`, `(*UCP)`) with tiered `IntervalSet` sampling, Unicode property escapes (`\p{...}`, `\P{...}`, `\pL`), `:ucp` POSIX/meta classes, and PCRE2 single-codepoint Unicode case folding (`/iu`)
    - Add constructive positive lookahead (`(?=...)`) and positive lookbehind (`(?<=...)`) support powered by a symbolic NFA/DFA product intersection engine (`MoreStreamData.RegexGen.Automaton`), statically detecting unsatisfiable intersections and avoiding filter retries on multi-lookahead patterns
    - Add word boundaries (`\b`, `\B`) for leading, trailing, internal, and Unicode `:ucp` patterns
    - Add non-recursive capture-group backreferences (`\1`–`\9`, `\k<name>`, `\k'name'`, `\k{name}`, `(?P=name)`, `\g1`, `\g{1}`, `\g{-1}`, `\g<name>`) and branch reset groups (`(?|...)`)
    - Add standalone and scoped inline flags (`(?i)`, `(?-m)`, `(?i:...)`, `(?s:...)`, `(?x:...)`, `(?^...)`), end-of-string-or-newline anchor `\Z`, generic newline `\R`, and PCRE newline mode settings (`(*LF)`, `(*CR)`, `(*CRLF)`, `(*ANYCRLF)`, `(*ANY)`, `(*NUL)`, `(*BSR_ANYCRLF)`, `(*BSR_UNICODE)`, and `:re` `{:newline, ...}` options)

### Fixes
- `decimal/1`:
    - Fix bounded `[min, max]` generation to cover full fractional precision within the interval instead of only low coefficients
    - Enforce `:precision` accurately for both unbounded and bounded decimals without rounding past `:max`, and reject impossible precision bounds upfront
    - Apply `adjust_exp/1` consistently for upper-bounded `{nil, max}` generation and handle `±Infinity` / `NaN` / invalid bounds cleanly
- `duration/1`:
    - Fix keyword list `:max` option crashing due to updating `:min` instead of `:max`
    - Combine `:second` and `:microsecond` bounds into total microseconds, promote precision when generating sub-precision microseconds (for all bound precisions `0..5`), and validate `min <= max` upfront
    - Include `:week` and microsecond precision `0..6` in unbounded `duration/0` and document independent month/time bound normalization
- `ip_address/1`:
    - Validate CIDR prefix length bounds (`0..32` for IPv4, `0..128` for IPv6) and reject invalid option types with `ArgumentError`
- `time/1` & `more_integer/1`:
    - Validate that `:min` / `:max` options have the expected `Time` / `integer` types, raising `ArgumentError` on invalid inputs
- `datetime/1`:
    - Validate `:min <= :max` (including sub-second bounds) and generate bounded ranges with microsecond precision
    - Make unbounded `datetime/0` deterministic by anchoring to a fixed epoch (`~U[2000-01-01 00:00:00Z]`) instead of `DateTime.utc_now/0`
- `more_float/1`:
    - Validate upfront when `:exclude_min?` / `:exclude_max?` produce an empty range or invalid options
- `domain/1`:
    - Always generate at least one subdomain label (preventing bare TLDs without a dot)
    - Enforce RFC-1035 maximum dotted domain length of 253 characters (instead of 255)
- `email/1`:
    - Enforce `:max_length` when custom `:domains` are provided (generating the custom domain first to avoid `FilterTooNarrowError` on tight lengths), validate `:domains` upfront (falling back to default on `nil`), and clamp generated domain `:max_length` to 253 to avoid crashing when `:max_length >= 256`
- `sample/2`:
    - Validate non-negative `:min_length` / `:max_length` and ensure `:min_length <= length(enum)`
- `from_regex/2`:
    - Fix `\h` / `\H` to include horizontal tab (`\t`)
    - Fix negative character classes `[^...]` for `\v`/`\V`, `:character_set`, `:caseless` (`/i`), and empty complements
    - Fix trailing, union-adjacent, and lookaround-only negative lookarounds (`a(?!b)`, `(a(?!b)|c)`, `a((?!b))c`, `((?!a)|b)`) crashing AST parsing, and run zero-width assertion filtering after anchor expansion
    - Fix character class parsing for leading `]` (`[]a]`, `[^]a]`), hex/octal escapes inside classes (`[\x20]`, `[\012]`, `[\101]`), `[\b]` backspace, escaped range endpoints (`[A-\]]`, `[\t-z]`, `[\--a]`), POSIX character classes (`[[:alpha:]]`, `[[:^digit:]]`, empty sibling complements like `[[:^ascii:]a]`), and `\Q...\E` / stray `\E` edge cases (`[\Qa\E-z]`, `[a-\Qz\E]`, `[\Q\E]]`, `[a\Eb]`)
    - Fix octal escapes (`\012`, `\100`, `\o{...}`), add `\Q...\E` literal quoting (and ignore stray `\E`), and match PCRE2 `(?#...)` comment termination at the first `)`
    - Fix `{m,n}` repetition parsing for unanchored braces (`a{foo}b{3}`), `{}` / `{,}`, and possessive quantifiers (`*+`, `++`, `?+`, `{m,n}+`)
    - Fix empty unions (`|a`, `a|`, `a||b`, `(|)`, `^a|$`) and empty groups (`a()b`)
    - Fix `\cX` control character escapes and 0–2 digit `\x` hex escapes
    - Fix `/x` extended mode stripping `#`, `\n`, escaped whitespace, `\]`, `\\#`, POSIX classes, `\Q...\E` quoted literals (including empty `\Q\E` / stray `\E` before leading `]`), and inline comments containing `[` or `#`
    - Push ASCII case-insensitivity (`/i`) into AST character generation instead of post-hoc `Utils.recase/1`, preventing corruption of non-ASCII literals (`ß`, `µ`, `é`) and fixing nested negated POSIX classes (`[^[:^lower:]]`) under `/i`
    - Allow `\r` for `.` without `/s` in PCRE default `LF` mode
    - Fix atomic groups `(?>...)` and negative lookarounds with nested groups, escaped pipes, leading `]` character classes, POSIX classes, and `\Q...\E` quoting
    - Fix `AST.merge_concat/2` tuple pattern so literals collapse after anchors and meta sequences
    - Fix `:max_length` validation for exact quantifiers `{m}`, multi-part concatenations, infeasible union branch pruning, zero-minimum quantifiers (`(a?){5}`), and direct bounded prefix/suffix generation under `:max_length`
    - Validate `:character_set` option upfront (`:all` or `:printable`)
    - Fix non-`/u` UTF-8 soundness by restricting non-`/u` character alphabets (`.`, `\D`, `\S`, `\H`, `\V`, `\W`, negative classes) to single-byte ASCII (`0..127`) and raising `ArgumentError` on non-ASCII raw byte escapes (`\x80`–`\xFF`, `\o{200}`–`\o{377}`) without `/u`
    - Fix mid-pattern anchors (`a\n^b/m`, `a$\nb/m`, `(*CRLF)a\r\n^b/m`, `(*CRLF)a$\r\nb/m`), enforce exact `(*CRLF)`/`(*ANYCRLF)`/`(*ANY)` multiline anchor, atomic `\r\n` bumpalong, and empty-match `/m` semantics, and detect statically unsatisfiable anchors (`a^b`, `a$b`, `a\Ab`, `a\zb`, `(*CRLF)a\n^b/m`) upfront
    - Fix `Automaton` boundary-context propagation across lookarounds, consecutive lookaheads/lookbehinds, nested unions/scoped flags/quantifiers (`foo(?=(?m:^bar))bar`, `foo(?=^bar|baz)bar/m`, `a(?=\bb|\Bc)b`, `a*(?=^b|c)b`, `a(?:(?=^b)b|d)`, `^(?:(?=a)a\b)+$`, `(?=a)(?:a)?(?<=b)`, `(?=a)a(?<=b)`, `(*CRLF)foo(?<=foo$)bar/m`), exact zero-width `\Z` and atomic `\R` semantics (`a\Z(?=\n)`, `a\Z\n`, `(?i:\R)\Z`, `^\R\R$`), multiline edge-locking for inner `\A`/`\z` (`^a(?<=\Aa)/m`, `(?=a\z)a$/m`), `fullmatch?: true` filtering (`\B(a?)\g{-1}`, `(?=a)a\Z`), and `:too_complex` fallback stripping of internal marker atoms
    - Fix word-boundary generation for nullable bodies (`\ba?`, `a?\b`), tight `:max_length` validation and body-budget deduction (including mandatory boundary padding, `\R`, union pruning, capture-group backreference minimum lengths, and backref union budget overshoot), and plane 4–14 noncharacters in Unicode property queries (`\p{Noncharacter_Code_Point}` / `\p{NChar}`)
    - Fix capture-group numbering across negative lookarounds (`(?!(?<x>a))(?<y>b)\k<y>`, `(?!(a))(b)\2`) and discarded atomic-group branches (`(?>a|(b))(c)\2`, `(?>(?<x>a)|(?<y>b))(?<z>c)\k<z>`), respect `:alphabet` on caseless literals, and clarify the error message for empty positive character classes
    - Support Python-style (`(?P<name>...)`) and single-quoted (`(?'name'...)`) named groups, and raise `UnsupportedToken` cleanly for unsupported groups, PCRE backtracking verbs, recursive/forward references, and non-ASCII invalid ranges/escapes

### Internal
- Adopt `MoreStreamData.RegexGen.IntervalSet` (with proportional frequency weighting for positive character classes like `[a-z0-9_]` and Hypothesis-style tiered Unicode sampling, plus a deduplicated $O(I \log I)$ sweep-line `minterms/1`), lazy `:persistent_term`-cached `MoreStreamData.RegexGen.Unicode` PCRE2 property/casefold tables (scanning only assigned planes with $O(1)$ uniform-block probing including plane noncharacters and two-pointer casefold expansion), shared `MoreStreamData.RegexGen.CharClass` resolution, precomputed boundary padding generators in `Strategy`, and `MoreStreamData.RegexGen.Automaton` symbolic NFA/DFA compilation (with exact boundary-context propagation, pre-indexed NFA minterm transitions, bucketed forward closures, single-pass `repeat_dfa/6`, and precomputed minterm generators / sorted transitions for fast DFA sampling)
- Precompile IANA special IP ranges and use bitstring matching in `ip_address/1`
- Replace regex compilation in `MoreStreamData.Domain.label_gen/1` with direct `StreamData` combinators, precompute TLD length buckets at compile time, use lightweight ASCII byte recasing for TLDs in `MoreStreamData.Domain.domain_gen/1`, cap label count in `domain/1`, and remove redundant domain filtering in `email/1`
- Flatten regex `:concat` and `:union` AST nodes to n-ary lists for uniform union sampling and linear concatenation, and propagate `:max_length` length budgets through `Strategy`
- Hoist `url/0`'s printable ASCII list to a module attribute, refine zero-spanning exponent selection in `decimal/1`, and replace `StreamData.bind/2` + `StreamData.constant/1` with `StreamData.map/2` across generators
- Fix broken typespecs, documentation links/examples, and codepoint-length test assertions, and add a compositional differential PCRE2 fuzzing property test in `StrategyTest`

## 0.8.1 [2026-05-12]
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

defmodule MoreStreamDataTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  require Decimal

  import MoreStreamData

  describe "ip_address/1" do
    test "mismatched version and network range raises" do
      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(version: 6, network: "255.255.255.0/24"), 1)
      end

      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(version: 4, network: "2001:db8::/32"), 1)
      end
    end

    test "raises for invalid IP range" do
      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(version: 4, network: "1234/24"), 1)
      end

      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(network: "255.0.0.0/"), 1)
      end

      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(network: "255.255.128.0/16"), 1)
      end

      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(network: "10.0.0.0/33"), 1)
      end

      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(network: "2001:db8::/129"), 1)
      end

      assert_raise ArgumentError, fn ->
        Enum.take(ip_address(network: "0.0.0.0/-1"), 1)
      end

      assert_raise ArgumentError, fn ->
        ip_address(version: 5)
      end

      assert_raise ArgumentError, fn ->
        ip_address(network: 123)
      end
    end

    property "unspecified generates either IPv4 or IPv6 randomly" do
      check all ip <- ip_address() do
        assert {:ok, _} = :inet.parse_address(to_charlist(ip))
      end
    end

    property "specified version generates only IPs of that format" do
      check all ip <- ip_address(version: 6) do
        assert {:ok, parsed_ip} = :inet.parse_address(to_charlist(ip))
        assert :inet.is_ipv6_address(parsed_ip)
      end

      check all ip <- ip_address(version: 4) do
        assert {:ok, parsed_ip} = :inet.parse_address(to_charlist(ip))
        assert :inet.is_ipv4_address(parsed_ip)
      end
    end

    property "specified network generates IPs in the given range" do
      check all ip <- ip_address(network: "191.142.0.0/16") do
        assert {:ok, {191, 142, _, _}} = :inet.parse_address(to_charlist(ip))
      end

      check all ip <- ip_address(network: "2001:db8::/32") do
        assert {:ok, {0x2001, 0xDB8, _, _, _, _, _, _}} = :inet.parse_address(to_charlist(ip))
      end
    end

    property "version matching network is ignored" do
      check all ip <- ip_address(version: 4, network: "255.255.255.0/24") do
        assert {:ok, {255, 255, 255, _}} = :inet.parse_address(to_charlist(ip))
      end

      check all ip <- ip_address(version: 6, network: "2001:db8::/32") do
        assert {:ok, {0x2001, 0xDB8, _, _, _, _, _, _}} = :inet.parse_address(to_charlist(ip))
      end
    end
  end

  describe "time/1" do
    test "raises if :min is after :max" do
      assert_raise ArgumentError, fn ->
        Enum.take(time(min: ~T[08:02:03], max: ~T[03:04:05]), 1)
      end

      assert_raise ArgumentError, fn -> time(min: :invalid) end
      assert_raise ArgumentError, fn -> time(max: "12:00:00") end
    end

    property "generates free values when min and max are not specified" do
      check all time <- time() do
        assert %Time{} = time
      end
    end

    property "does not generate values greater than max" do
      max = Time.utc_now()

      check all time <- time(max: max) do
        refute Time.after?(time, max)
      end
    end

    property "does not generate values below min" do
      min = Time.utc_now()

      check all time <- time(min: min) do
        refute Time.before?(time, min)
      end
    end

    property "generates values between min and max when both are specified" do
      min = ~T[01:02:03.4567]
      max = ~T[09:08:07.6543]

      check all time <- time(min: min, max: max) do
        refute Time.after?(time, max)
        refute Time.before?(time, min)
      end
    end
  end

  describe "decimal/1" do
    test "raises if :min > :max" do
      assert_raise ArgumentError, fn ->
        Enum.take(decimal(min: Decimal.new(10), max: Decimal.new(0)), 1)
      end
    end

    property "generates unbounded values when no options are specified" do
      check all dec <- decimal() do
        assert Decimal.is_decimal(dec)
      end
    end

    property "generates values above the minimum" do
      check all dec1 <- decimal(allow_nan?: false), dec2 <- decimal(min: dec1) do
        assert Decimal.gte?(dec2, dec1)
      end
    end

    property "generates values below the maximum" do
      check all dec1 <- decimal(allow_nan?: false), dec2 <- decimal(max: dec1) do
        assert Decimal.lte?(dec2, dec1)
      end
    end

    property "generates values within the given range" do
      check all low <- decimal(allow_nan?: false, allow_infinity?: false),
                high <- decimal(min: low, allow_nan?: false, allow_infinity?: false),
                dec <- decimal(min: low, max: high) do
        assert Decimal.gte?(high, dec)
        assert Decimal.gte?(dec, low)
      end
    end

    test "eventually draws 'NaN' when allow_nan?: true" do
      assert Enum.any?(Enum.take(decimal(allow_nan?: true), 200), &Decimal.nan?/1)
    end

    test "eventually draws Infinity when allow_infinity?: true" do
      assert Enum.any?(Enum.take(decimal(allow_infinity?: true), 200), &Decimal.inf?/1)
    end

    test "raises on invalid decimal options or impossible precision bounds" do
      assert_raise ArgumentError, fn -> decimal(min: Decimal.new("NaN")) end
      assert_raise ArgumentError, fn -> decimal(max: Decimal.new("NaN")) end
      assert_raise ArgumentError, fn -> decimal(min: 10) end
      assert_raise ArgumentError, fn -> decimal(precision: 0) end

      assert_raise ArgumentError, fn ->
        decimal(min: Decimal.new("1.25"), max: Decimal.new("1.26"), precision: 2)
      end

      assert_raise ArgumentError, fn ->
        decimal(min: Decimal.new("Infinity"), allow_infinity?: false)
      end
    end

    test "handles infinity bounds without crashing" do
      vals = decimal(min: Decimal.new("-Infinity"), max: Decimal.new("10")) |> Enum.take(20)
      assert Enum.all?(vals, &Decimal.lte?(&1, Decimal.new("10")))

      assert decimal(min: Decimal.new("Infinity"))
             |> Enum.take(5)
             |> Enum.all?(&Decimal.eq?(&1, Decimal.new("Infinity")))

      assert decimal(max: Decimal.new("-Infinity"))
             |> Enum.take(5)
             |> Enum.all?(&Decimal.eq?(&1, Decimal.new("-Infinity")))
    end

    test "bounded [0, 1] covers fractional values with varied coefficients" do
      coefs =
        decimal(min: Decimal.new("0"), max: Decimal.new("1"))
        |> Enum.take(100)
        |> Enum.map(& &1.coef)
        |> Enum.uniq()

      assert Enum.any?(coefs, &(&1 not in [0, 1]))
    end

    property "bounded decimal with :precision never exceeds :max and respects precision" do
      min = Decimal.new("0")
      max = Decimal.new("1.26")

      check all dec <- decimal(min: min, max: max, precision: 2) do
        assert Decimal.gte?(dec, min)
        assert Decimal.lte?(dec, max)
        assert dec.coef <= 99
      end
    end

    property "positive and negative bounded decimals with :precision stay within bounds" do
      check all pos <- decimal(min: Decimal.new("1.15"), max: Decimal.new("1.26"), precision: 2),
                neg <- decimal(min: Decimal.new("-10.5"), max: Decimal.new("-1.25"), precision: 2) do
        assert Decimal.eq?(pos, Decimal.new("1.2"))
        assert pos.coef <= 99
        assert Decimal.gte?(neg, Decimal.new("-10.5"))
        assert Decimal.lte?(neg, Decimal.new("-1.25"))
        assert neg.coef <= 99
      end
    end

    property "unbounded decimal with :precision enforces significant digit limit" do
      gen =
        decimal(precision: 2, allow_nan?: false, allow_infinity?: false)
        |> StreamData.resize(500)

      check all dec <- gen do
        assert dec.coef <= 99
      end
    end
  end

  describe "more_integer/1" do
    property "range behaves as StreamData.integer/1" do
      check all value <- more_integer(-100..100) do
        assert value in -100..100
      end
    end

    property "more_integer/0 behaves as StreamData.integer/0" do
      check all value <- more_integer() do
        assert is_integer(value)
      end
    end

    property "generates integers greater than :min" do
      check all lower <- more_integer(),
                value <- more_integer(min: lower) do
        assert value >= lower
      end
    end

    property "generates integers lower than :max" do
      check all upper <- more_integer(),
                value <- more_integer(max: upper) do
        assert value <= upper
      end
    end

    test ":min > :max raises" do
      assert_raise ArgumentError, fn ->
        Enum.take(more_integer(min: 100, max: 10), 1)
      end

      assert_raise ArgumentError, fn -> more_integer(min: 1.5) end
      assert_raise ArgumentError, fn -> more_integer(max: 2.5) end
    end

    property "passing :min and :max generates ranges" do
      check all value <- more_integer(min: -100, max: 100) do
        assert value in -100..100
      end
    end
  end

  describe "more_float/1" do
    property "float/0 behaves same as StreamData.float/0" do
      check all value <- more_float() do
        assert is_float(value)
      end
    end

    property "exclude_min?: true does not generate the min value" do
      check all value <- more_float(min: 0.0, exclude_min?: true) do
        refute value == 0.0
      end
    end

    test "exclude_min?: true without min raises" do
      assert_raise ArgumentError, fn ->
        Enum.take(more_float(exclude_min?: true, max: 10.0), 1)
      end
    end

    property "exclude_max?: true does not generate the min value" do
      check all value <- more_float(max: 0.0, exclude_max?: true) do
        refute value == 0.0
      end
    end

    test "exclude_max?: true without max raises" do
      assert_raise ArgumentError, fn ->
        Enum.take(more_float(exclude_max?: true, min: 10.0), 1)
      end
    end

    test "raises when excluding boundaries leaves an empty float range" do
      assert_raise ArgumentError, fn ->
        more_float(min: 1.0, max: 1.0, exclude_min?: true)
      end

      assert_raise ArgumentError, fn ->
        more_float(min: 1.0, max: 1.0, exclude_max?: true)
      end

      assert_raise ArgumentError, fn ->
        more_float(min: 2.0, max: 1.0)
      end

      <<smallest_positive::64-float>> = <<0::1, 0::11, 1::52>>

      assert_raise ArgumentError, fn ->
        more_float(min: 0.0, max: smallest_positive, exclude_min?: true, exclude_max?: true)
      end

      assert_raise ArgumentError, fn ->
        more_float(min: 0.0, exclude_min?: :yes)
      end
    end
  end

  describe "duration/1" do
    property "unspecified min/max generates unbounded durations" do
      check all duration <- duration() do
        DateTime.utc_now() |> DateTime.shift(duration)
      end
    end

    test "accepts keyword lists for :min and :max" do
      [d1] = duration(max: [hour: 1]) |> Enum.take(1)
      assert %Duration{} = d1

      [d2] = duration(min: [minute: 1], max: [hour: 1]) |> Enum.take(1)
      assert %Duration{} = d2
    end

    property "generates durations <= max when :max is a keyword list" do
      max_kw = [hour: 1]
      max_duration = Duration.new!(max_kw)

      check all duration <- duration(max: max_kw) do
        now = DateTime.utc_now()

        refute DateTime.shift(now, max_duration)
               |> DateTime.before?(DateTime.shift(now, duration))
      end
    end

    test "raises upfront when min duration exceeds max duration or options are invalid" do
      assert_raise ArgumentError, fn ->
        duration(min: [second: 10], max: [second: 5])
      end

      assert_raise ArgumentError, fn ->
        duration(min: [month: 3], max: [month: 1])
      end

      assert_raise ArgumentError, fn ->
        duration(min: [month: 1, second: 100], max: [month: 2, second: 10])
      end

      assert_raise ArgumentError, fn ->
        duration(min: :invalid)
      end
    end

    property "handles combined second and microsecond bounds without crashing" do
      min = Duration.new!(second: 1, microsecond: {500_000, 6})
      max = Duration.new!(second: 2)

      check all dur <- duration(min: min, max: max) do
        now = DateTime.utc_now()
        refute DateTime.shift(now, min) |> DateTime.after?(DateTime.shift(now, dur))
        refute DateTime.shift(now, max) |> DateTime.before?(DateTime.shift(now, dur))
      end
    end

    property "bounded duration never pairs non-zero microseconds with lossy precision" do
      check all dur <- duration(min: [second: 1], max: [second: 2]) do
        {us, precision} = dur.microsecond
        refute us != 0 and precision == 0
      end

      check all dur <-
                  duration(
                    min: [second: 1, microsecond: {100_000, 1}],
                    max: [second: 2, microsecond: {200_000, 1}]
                  ) do
        {us, precision} = dur.microsecond
        assert precision == 6 or rem(us, Integer.pow(10, 6 - precision)) == 0
      end
    end

    property "generates durations >= min" do
      check all min <- duration(), duration <- duration(min: min) do
        now = DateTime.utc_now()
        refute DateTime.shift(now, min) |> DateTime.after?(DateTime.shift(now, duration))
      end
    end

    property "generates durations <= max" do
      check all max <- duration(), duration <- duration(max: max) do
        now = DateTime.utc_now()
        refute DateTime.shift(now, max) |> DateTime.before?(DateTime.shift(now, duration))
      end
    end

    property "generates durations bounded between min and max args" do
      check all min <- duration(),
                max <- duration(min: min),
                duration <- duration(min: min, max: max) do
        now = DateTime.utc_now()
        refute DateTime.shift(now, min) |> DateTime.after?(DateTime.shift(now, duration))
        refute DateTime.shift(now, max) |> DateTime.before?(DateTime.shift(now, duration))
      end
    end
  end

  describe "datetime/1" do
    test "generates datetimes with unspecified ranges deterministically" do
      sample1 = datetime() |> StreamData.seeded(42) |> Enum.take(10)
      sample2 = datetime() |> StreamData.seeded(42) |> Enum.take(10)

      assert Enum.all?(sample1, fn %DateTime{} -> true end)
      assert sample1 == sample2
    end

    test "raises when :min is after :max or options are invalid" do
      assert_raise ArgumentError, fn ->
        datetime(min: ~U[2026-01-10 00:00:00Z], max: ~U[2026-01-01 00:00:00Z])
      end

      assert_raise ArgumentError, fn ->
        datetime(min: ~U[2026-01-01 00:00:00.900000Z], max: ~U[2026-01-01 00:00:00.100000Z])
      end

      assert_raise ArgumentError, fn ->
        datetime(min: :invalid)
      end
    end

    property "generates datetimes within sub-second :min and :max bounds" do
      min = ~U[2026-01-01 00:00:00.100000Z]
      max = ~U[2026-01-01 00:00:00.900000Z]

      check all dt <- datetime(min: min, max: max) do
        refute DateTime.before?(dt, min)
        refute DateTime.after?(dt, max)
      end
    end

    property "generates datetimes greater than or equal to :min" do
      check all min <- datetime(), dt <- datetime(min: min) do
        refute DateTime.before?(dt, min)
      end
    end

    property "generates datetimes lower than or equal to :max" do
      check all max <- datetime(), dt <- datetime(max: max) do
        refute DateTime.after?(dt, max)
      end
    end

    property "generates datetimes between :min and :max" do
      check all min <- datetime(), max <- datetime(min: min), dt <- datetime(min: min, max: max) do
        refute DateTime.before?(dt, min)
        refute DateTime.after?(dt, max)
      end
    end

    property "generates datetimes based on :date and :time strategy" do
      min_date = Date.utc_today()

      check all dt <- datetime(date: date(min: min_date)) do
        refute Date.before?(DateTime.to_date(dt), min_date)
      end

      min_time = ~T[12:00:00]

      check all dt <- datetime(time: time(min: min_time)) do
        refute Time.before?(DateTime.to_time(dt), min_time)
      end
    end
  end

  describe "domain/1" do
    property "unbounded domain generates labels and domains according to RFC-1035" do
      check all dom <- domain() do
        assert String.length(dom) <= 253
        assert String.contains?(dom, ".")
        [_tld | labels] = String.split(dom, ".") |> Enum.reverse()
        assert labels != []

        Enum.each(labels, fn l ->
          assert String.length(l) <= 63
          refute String.starts_with?(l, "-")
          refute String.ends_with?(l, "-")
        end)
      end
    end

    test "domain with min max_length: 4 always includes a subdomain label" do
      for dom <- Enum.take(domain(max_length: 4), 20) do
        assert String.length(dom) == 4
        assert String.contains?(dom, ".")
      end
    end

    property "does not generate domains longer than :max_length" do
      check all max_length <- StreamData.integer(4..253), dom <- domain(max_length: max_length) do
        assert String.length(dom) <= max_length
      end
    end

    property "does not generate labels longer than :max_label_length" do
      check all max_label_length <- StreamData.integer(1..63),
                dom <- domain(max_label_length: max_label_length) do
        [_tld | labels] = String.split(dom, ".") |> Enum.reverse()
        Enum.each(labels, fn label -> assert String.length(label) <= max_label_length end)
      end
    end

    test "raises if max_length is not between 4..253" do
      assert_raise ArgumentError, ":max_length must be between [4, 253], got: 3", fn ->
        domain(max_length: 3) |> Enum.take(1)
      end

      assert_raise ArgumentError, ":max_length must be between [4, 253], got: 254", fn ->
        domain(max_length: 254) |> Enum.take(1)
      end

      assert_raise ArgumentError, ":max_length must be between [4, 253], got: 255", fn ->
        domain(max_length: 255) |> Enum.take(1)
      end

      assert_raise ArgumentError, ":max_length must be between [4, 253], got: 512", fn ->
        domain(max_length: 512) |> Enum.take(1)
      end
    end

    test "raises if :max_label_length is not between 1..63" do
      assert_raise ArgumentError, ":max_label_length must be between [1, 63], got: 0", fn ->
        domain(max_label_length: 0) |> Enum.take(1)
      end

      assert_raise ArgumentError, ":max_label_length must be between [1, 63], got: 64", fn ->
        domain(max_label_length: 64) |> Enum.take(1)
      end
    end
  end

  describe "url/0" do
    property "generates valid URLs" do
      check all url <- url() do
        URI.new!(url)
      end
    end
  end

  describe "email/1" do
    property "generates valid emails" do
      check all email <- email() do
        assert String.length(email) <= 254
        assert [local, domain] = String.split(email, "@")
        assert String.length(local) <= 64
        refute String.starts_with?(local, ".")
        refute String.ends_with?(local, ".")
        refute Regex.match?(~r/\.{2,}/, local)
        assert String.contains?(domain, ".")
      end
    end

    property "generates emails bounded by max_length" do
      max_length = 22

      check all email <- email(max_length: max_length) do
        assert String.length(email) <= max_length
      end
    end

    test "raises if max_length < 6" do
      [shortest_email] = email(max_length: 6) |> Enum.take(1)
      assert String.length(shortest_email) == 6
      assert_raise ArgumentError, fn -> email(max_length: 5) |> Enum.take(1) end
    end

    property "generates with specified domains" do
      domains = ["outlook.com", "gmail.com"]

      check all email <- email(domains: StreamData.member_of(domains)) do
        [_local, domain] = String.split(email, "@")
        assert Enum.member?(domains, domain)
      end
    end

    property "enforces max_length even when custom :domains are provided" do
      domains = StreamData.member_of(["a.co", "verylongdomain.example.com"])

      check all email <- email(domains: domains, max_length: 10) do
        assert String.length(email) <= 10
      end
    end

    property "enforces tight max_length with constant custom domain without failing" do
      check all email <- email(domains: StreamData.constant("outlook.com"), max_length: 13) do
        assert String.length(email) <= 13
        assert String.ends_with?(email, "@outlook.com")
      end
    end

    test "accepts max_length >= 256 without crashing domain/1" do
      for max_len <- [256, 260], email <- Enum.take(email(max_length: max_len), 10) do
        assert String.length(email) <= max_len
        assert String.contains?(email, "@")
      end
    end

    test "falls back to default domains on domains: nil and raises on invalid :domains" do
      for addr <- Enum.take(email(domains: nil), 10) do
        assert String.contains?(addr, "@")
      end

      assert_raise ArgumentError, ~r/:domains must be a StreamData generator/, fn ->
        email(domains: ["example.com"])
      end

      assert_raise ArgumentError, ~r/:domains must be a StreamData generator/, fn ->
        email(domains: :invalid)
      end
    end
  end

  describe "from_regex/1" do
    property "max_length generates string of at most the specified length" do
      length = 3

      check all str <- from_regex(~r/\w*/, max_length: length) do
        assert String.length(str) <= length
      end
    end

    property "/f modifier forces the regex to match in the first line" do
      pattern = ~r/very_unlikely_that_thisgets_duplicated/f

      check all str <- from_regex(pattern) do
        [first | _] = String.split(str, "\n")
        assert String.contains?(first, "very_unlikely_that_thisgets_duplicated")
      end
    end

    property "multiline with \\A and \\z matches full string" do
      pattern = ~r/\A[A-Z]{3}\z/

      check all str <- from_regex(pattern) do
        assert Regex.match?(pattern, str)
      end
    end

    property "multiline mode matches '^' and '$' at line level only" do
      pattern = ~r/^[A-Z]{3}$/m

      check all str <- from_regex(pattern) do
        str
        |> String.split("\n")
        |> Enum.any?(fn line -> Regex.match?(pattern, line) end)
      end
    end

    property "generates first matching case from atomic group" do
      pattern = ~r/^at(?>om[a-z]|ic)s$/

      check all str <- from_regex(pattern) do
        assert Regex.match?(pattern, str)
      end
    end

    property "extended mode removes newlines and comments" do
      pattern = ~r"""
      \d+ # Digit
      \# # Numeral symbol
      \[ # Open bracket
      \] # Closing bracket
      [a-z] (?# Inline comment) # Random comment
      [ ]+ # Another comment
      """x

      stripped_pattern = ~r/\d+\#\[\][a-z][ ]+/

      check all str <- from_regex(pattern) do
        assert Regex.match?(stripped_pattern, str)
      end
    end

    property "caseless option generates case insensitive regex" do
      check all str <- from_regex(~r/^qwertyasd$/i) do
        assert String.downcase(str) == "qwertyasd"
      end
    end

    property "anchors in unions" do
      regex = ~r/^a$|^b$/

      check all str <- from_regex(regex) do
        assert Regex.match?(regex, str)
      end
    end

    property "unanchored negative lookbehind matches after anchor expansion" do
      regex = ~r/(?<!\$)foo/

      check all str <- from_regex(regex, character_set: :printable) do
        assert Regex.match?(regex, str)
      end
    end

    property "trailing negative lookahead generates matching strings" do
      regex = ~r/a(?!b)/

      check all str <- from_regex(regex, character_set: :printable) do
        assert Regex.match?(regex, str)
      end
    end

    property "possessive quantifiers generate matching strings" do
      regex = ~r/^a{1,2}+b++c?+d*+$/

      check all str <- from_regex(regex) do
        assert Regex.match?(regex, str)
      end
    end

    property "extended mode preserves '#', '\\n', escaped space, and '\\]' in classes" do
      regex = ~r"""
      ^[#]        # hash inside class
      \           # escaped literal space
      [a\]#]      # escaped closing bracket followed by hash
      \\          # literal backslash before comment
      (?# [ # )   # inline comment containing [ and #
      $
      """x

      check all str <- from_regex(regex) do
        assert Regex.match?(regex, str)
      end
    end

    common_regexes = [
      # Decimal numbers
      ~r/^-?\d*(\.\d+)?$/,
      # Decimal + integer + fraction
      ~r/^[-]?[0-9]+[,.]?[0-9]*([\/][0-9]+[,.]?[0-9]*)*$/,
      # Simplified and wrong email
      ~r/^[A-Za-z0-9]+([._%+-]?[A-Za-z0-9]+)*@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$/,
      # Phone numbers. Not correct because you can have mismatched parentheses
      ~r/^(\+\d{1,2}\s)?\(?\d{3}\)?[\s.-]\d{3}[\s.-]\d{4}$/,
      # US Postal Code
      ~r/^\d{5}([\-]?\d{4})?$/,
      # Hex color
      ~r/^#([A-Fa-f0-9]{3}|[A-Fa-f0-9]{6})$/,
      # Username
      ~r/^[a-z0-9_-]{3,16}$/,
      # IPv4
      ~r/^(([0-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])\.){3}([0-9]|[1-9][0-9]|1[0-9]{2}|2[0-4][0-9]|25[0-5])$/,
      # URL, not entirely correct since it's missing a \b
      ~r/^(https?:\/\/)?(www\.)?[-a-zA-Z0-9@:%._+~#=]{2,256}\.[a-z]{2,6}([-a-zA-Z0-9@:%_+.~#?&\/=]*)$/,
      # Time format
      ~r/^(?:[01]\d|2[0123]):(?:[012345]\d):(?:[012345]\d)$/,
      # Another time format
      ~r/^(1[0-2]|0[1-9])(:[0-5]\d){2} (A|P)M$/,
      # Slug
      ~r/^[a-z0-9]+(?:-[a-z0-9]+)*$/,
      # Empty string
      ~r//,
      # JSON API thing
      ~r/^(?!relationships$|links$)\w[-\w_]*$/,
      # Random negative lookbehind
      ~r/^(?<!\$)\d+/,
      # JSON Pointer
      ~r/^#?(|(\/([^\/~]|~[01])*)*)$/,
      # Lookaround with group inside
      ~r/^(?![ \t\n]*\(default(.*)\))[\s\S]*/,
      # utf8 codepoints, taken from Poetry
      ~r/^(?:[- .,\w\d'’\"():&]+)(?: <(?:.+?)>)?/
    ]

    for regex <- common_regexes do
      property "generates valid cases for #{regex.source}" do
        regex = unquote(Macro.escape(regex))

        check all str <- from_regex(regex) do
          assert Regex.match?(regex, str)
        end
      end
    end
  end

  describe "sample/1" do
    test "returns always empty list when enum is empty" do
      assert MoreStreamData.sample([]) |> Enum.take(10) |> Enum.all?(&Enum.empty?/1)
    end

    test "can return duplicate elements if the enum contains duplicates" do
      assert MoreStreamData.sample([1, 1], min_length: 2)
             |> Enum.take(10)
             |> Enum.all?(&(&1 == [1, 1]))
    end

    test "raises on invalid min_length or max_length" do
      assert_raise ArgumentError, fn -> sample([1, 2], min_length: -1) end
      assert_raise ArgumentError, fn -> sample([1, 2], max_length: -1) end
      assert_raise ArgumentError, fn -> sample([1, 2], min_length: 3, max_length: 5) end
      assert_raise ArgumentError, fn -> sample([1, 2], min_length: 2, max_length: 1) end
    end

    property "samples from list" do
      enum = Enum.map(1..1000, &to_string/1)

      check all samples <- MoreStreamData.sample(enum) do
        assert Enum.all?(samples, &(&1 in enum))
      end
    end

    property "clamps max_length greater than enum length" do
      enum = [1, 2, 3]

      check all samples <- MoreStreamData.sample(enum, max_length: 10) do
        assert length(samples) <= 3
        assert Enum.all?(samples, &(&1 in enum))
      end
    end
  end
end

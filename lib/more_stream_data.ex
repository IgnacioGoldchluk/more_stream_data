defmodule MoreStreamData do
  @moduledoc """
  Additional generators for `StreamData`.

  `MoreStreamData` extends Elixir property-based tests with generators for
  common application data: IP addresses, domains, URLs, email addresses,
  decimals, durations, datetimes, bounded integers and floats, sampled lists,
  and strings generated from regular expressions.

  All functions return `StreamData.t()` values, so they can be used directly in
  `ExUnitProperties.check all/2` and composed with regular `StreamData`
  combinators.

  ## Examples

      check all email <- MoreStreamData.email() do
        assert String.contains?(email, "@")
      end

      regex = ~r/^[A-Z]{3}-\\d{4}$/

      check all code <- MoreStreamData.from_regex(regex) do
        assert Regex.match?(regex, code)
      end
  """

  import Bitwise
  import Decimal, only: [is_decimal: 1]
  import MoreStreamData.Duration, only: [normalize: 1]

  require Decimal

  alias MoreStreamData.{Domain, RegexGen}

  @parse_cidr fn cidr ->
    [prefix, size] = String.split(cidr, "/")
    {:ok, base_ip} = :inet.parse_address(to_charlist(prefix))
    {size, ""} = Integer.parse(size)

    {bits, fixed_part} =
      case base_ip do
        {a, b, c, d} ->
          <<num::32>> = <<a::8, b::8, c::8, d::8>>
          {32, num}

        {a, b, c, d, e, f, g, h} ->
          <<num::128>> = <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>
          {128, num}
      end

    {fixed_part, (1 <<< (bits - size)) - 1}
  end

  # From https://www.iana.org/assignments/iana-ipv4-special-registry/
  @ipv4_special_ranges Enum.map(
                         [
                           "0.0.0.0/8",
                           "10.0.0.0/8",
                           "100.64.0.0/10",
                           "127.0.0.0/8",
                           "169.254.0.0/16",
                           "172.16.0.0/12",
                           "192.0.0.0/24",
                           "192.0.0.0/29",
                           "192.0.0.8/32",
                           "192.0.0.9/32",
                           "192.0.0.10/32",
                           "192.0.0.170/32",
                           "192.0.0.171/32",
                           "192.0.2.0/24",
                           "192.31.196.0/24",
                           "192.52.193.0/24",
                           "192.88.99.0/24",
                           "192.168.0.0/16",
                           "192.175.48.0/24",
                           "198.18.0.0/15",
                           "198.51.100.0/24",
                           "203.0.113.0/24",
                           "240.0.0.0/4",
                           "255.255.255.255/32"
                         ],
                         @parse_cidr
                       )

  # From https://www.iana.org/assignments/iana-ipv6-special-registry/iana-ipv6-special-registry.xhtml
  @ipv6_special_ranges Enum.map(
                         [
                           "::1/128",
                           "::/128",
                           "::ffff:0:0/96",
                           "64:ff9b::/96",
                           "64:ff9b:1::/48",
                           "100::/64",
                           "2001::/23",
                           "2001::/32",
                           "2001:1::1/128",
                           "2001:1::2/128",
                           "2001:2::/48",
                           "2001:3::/32",
                           "2001:4:112::/48",
                           "2001:10::/28",
                           "2001:20::/28",
                           "2001:db8::/32",
                           "2002::/16",
                           "2620:4f:8000::/48",
                           "fc00::/7",
                           "fe80::/10"
                         ],
                         @parse_cidr
                       )

  @ascii_printable Enum.filter(0..127, fn char -> String.printable?(<<char>>) end)

  @doc """
  Generates IPv4 and IPv6 addresses as a string

  ## Options:

    - `:version` - (`4 | 6`) generates IP addresses only of this version. Defaults to
    generating both IPv4 and IPv6.
    - `:network` - (`t:String.t/0`) A string representing an IPv4 network or an IPv6 network, such
    as `"123.111.0.0/16"` or `"1234:3210::/16"`. If specified, only IPs in the given
    range are generated.

    In case both `:version` and `:network` are specified, the version must match the network.

    In case `:network` is not set then IPs from [IPv4 Special Registry](https://www.iana.org/assignments/iana-ipv4-special-registry/iana-ipv4-special-registry.xhtml)
    and/or [IPv6 Special Registry](https://www.iana.org/assignments/iana-ipv6-special-registry/iana-ipv6-special-registry.xhtml)
    are generated alongside random IPs for better edge-case coverage.

  ## Shrinking

    Shrinks towards lower IP addresses. For example
    `ip_address(network: "255.255.255.0/24")` shrinks towards `"255.255.255.0"`
  """
  @spec ip_address(Keyword.t()) :: StreamData.t(String.t())
  def ip_address(opts \\ []) when is_list(opts) do
    case {opts[:version], opts[:network]} do
      {v, nil} when v in [4, 6] ->
        StreamData.one_of([ip_from_version(v), special_range_gen(v)])

      {nil, ip_range} when is_binary(ip_range) ->
        ip_from_range(ip_range)

      {v, ip_range} when v in [4, 6] and is_binary(ip_range) ->
        ip_from_range(ip_range, v)

      {nil, nil} ->
        StreamData.one_of([
          ip_from_version(4),
          ip_from_version(6),
          special_range_gen(4),
          special_range_gen(6)
        ])

      {v, ip_range} ->
        raise ArgumentError,
              "invalid options for ip_address/1: version=#{inspect(v)}, network=#{inspect(ip_range)}"
    end
  end

  defp ip_from_range(ip_range, version \\ nil) do
    with [prefix, size] <- String.split(ip_range, "/"),
         {:ok, base_ip} <- :inet.parse_address(to_charlist(prefix)),
         {size, ""} <- Integer.parse(size),
         true <- size in 0..bits(version(base_ip)) do
      if not is_nil(version) and version != version(base_ip) do
        raise ArgumentError, "IP version and network don't match: #{version} vs #{ip_range}"
      end

      gen_ip_from_range(base_ip, size)
    else
      _ -> raise ArgumentError, "invalid IP range received: #{ip_range}"
    end
  end

  defp gen_ip_from_range(ip, fixed_size) do
    version = version(ip)
    freedom = bits(version) - fixed_size
    fixed_part = to_number(ip, version)
    reserved_bits = (1 <<< freedom) - 1

    if (fixed_part &&& reserved_bits) != 0 do
      raise ArgumentError, "network contains bits set in mask: #{inspect(ip)}/#{fixed_size}"
    end

    ip_range_stream(fixed_part, reserved_bits, version)
  end

  defp ip_range_stream(fixed_part, reserved_bits, version) do
    StreamData.integer(0..reserved_bits)
    |> StreamData.map(&(to_ip(fixed_part + &1, version) |> ip_to_string()))
  end

  defp special_range_gen(4) do
    @ipv4_special_ranges
    |> Enum.map(fn {fixed, reserved} -> ip_range_stream(fixed, reserved, 4) end)
    |> StreamData.one_of()
  end

  defp special_range_gen(6) do
    @ipv6_special_ranges
    |> Enum.map(fn {fixed, reserved} -> ip_range_stream(fixed, reserved, 6) end)
    |> StreamData.one_of()
  end

  defp to_number({a, b, c, d}, 4) do
    <<num::32>> = <<a::8, b::8, c::8, d::8>>
    num
  end

  defp to_number({a, b, c, d, e, f, g, h}, 6) do
    <<num::128>> = <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>
    num
  end

  defp to_ip(num, 4) do
    <<a::8, b::8, c::8, d::8>> = <<num::32>>
    {a, b, c, d}
  end

  defp to_ip(num, 6) do
    <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>> = <<num::128>>
    {a, b, c, d, e, f, g, h}
  end

  defp version(ip) when tuple_size(ip) == 4, do: 4
  defp version(ip) when tuple_size(ip) == 8, do: 6

  defp bits(4), do: 32
  defp bits(6), do: 128

  defp ip_from_version(4) do
    StreamData.map(StreamData.integer(0..((1 <<< 32) - 1)), &(to_ip(&1, 4) |> ip_to_string()))
  end

  defp ip_from_version(6) do
    StreamData.map(StreamData.integer(0..((1 <<< 128) - 1)), &(to_ip(&1, 6) |> ip_to_string()))
  end

  defp ip_to_string(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()

  @doc """
  Generates `t:Time.t/0` structs based on the provided `opts`.

  ## Options

    - `:min` - (`t:Time.t/0`) the minimum time to generate (inclusive)
    - `:max` - (`t:Time.t/0`) the maximum time to generate (inclusive)

  ## Shrinking

  Shrinks towards `~T[00:00:00]` or the specified `:min`.
  """
  @spec time(Keyword.t()) :: StreamData.t(Time.t())
  def time(opts \\ []) when is_list(opts) do
    min = Keyword.get_lazy(opts, :min, &min_time/0)
    max = Keyword.get_lazy(opts, :max, &max_time/0)

    unless is_struct(min, Time) do
      raise ArgumentError, ":min must be a Time struct, got: #{inspect(min)}"
    end

    unless is_struct(max, Time) do
      raise ArgumentError, ":max must be a Time struct, got: #{inspect(max)}"
    end

    if Time.after?(min, max) do
      raise ArgumentError, "min time > max time: #{min} > #{max}"
    end

    0..Time.diff(max, min, :microsecond)
    |> StreamData.integer()
    |> StreamData.map(&Time.add(min, &1, :microsecond))
  end

  defp max_time, do: Time.new!(23, 59, 59, 999_999)
  defp min_time, do: Time.new!(0, 0, 0, 0)

  @doc """
  Same as `StreamData.integer/1` but also accepts a single end instead of
  a range.

  ## Options

    - `:min` - (`t:integer/0`) the minimum inclusive value
    - `:max` - (`t:integer/0`) the maximum inclusive value

  ## Shrinking

  If only one of `:min`, `:max` is specified it shrinks toward the specified limit. In any
  other case it behaves as `StreamData.integer/1`
  """
  @spec more_integer(Keyword.t() | Range.t()) :: StreamData.t(integer())
  def more_integer(%Range{} = range), do: StreamData.integer(range)

  def more_integer(opts) when is_list(opts) do
    case {opts[:min], opts[:max]} do
      {nil, nil} ->
        StreamData.integer()

      {nil, max} when is_integer(max) ->
        StreamData.non_negative_integer() |> StreamData.map(&(max - &1))

      {min, nil} when is_integer(min) ->
        StreamData.non_negative_integer() |> StreamData.map(&(&1 + min))

      {min, max} when is_integer(min) and is_integer(max) and min <= max ->
        more_integer(min..max)

      {min, max} ->
        raise ArgumentError, "invalid range: min #{inspect(min)}, max #{inspect(max)}"
    end
  end

  @doc """
  Same as `StreamData.integer/0`
  """
  def more_integer, do: more_integer(Keyword.new())

  @doc """
  Same as `StreamData.float/1` but also accepts exclusion options

  ## Options

    - `:exclude_min?` - (`t:boolean/0`) whether to exclude the min value if set.
    Defaults to `false`
    - `:exclude_max?` - (`t:boolean/0`) whether to exclude the max value if set.
    Defaults to `false`

  ## Shrinking

  Same as `StreamData.float/1` since the additional options don't modify the underlying
  generator
  """
  @spec more_float(Keyword.t()) :: StreamData.t(float())
  def more_float(opts \\ []) when is_list(opts) do
    opts = Keyword.merge([exclude_min?: false, exclude_max?: false], opts)
    validate_float_opts!(opts)

    opts
    |> Keyword.drop([:exclude_min?, :exclude_max?])
    |> StreamData.float()
    |> maybe_exclude_min(opts)
    |> maybe_exclude_max(opts)
  end

  defp validate_float_opts!(opts) do
    exclude_min? = opts[:exclude_min?]
    exclude_max? = opts[:exclude_max?]
    min = opts[:min]
    max = opts[:max]

    validate_exclude_opt!(:exclude_min?, exclude_min?, :min, min)
    validate_exclude_opt!(:exclude_max?, exclude_max?, :max, max)
    validate_float_bounds!(min, max, exclude_min?, exclude_max?)
  end

  defp validate_exclude_opt!(flag, value, _bound_key, _bound) when not is_boolean(value) do
    raise ArgumentError, "#{flag} must be a boolean, got: #{inspect(value)}"
  end

  defp validate_exclude_opt!(flag, true, bound_key, bound) when not is_number(bound) do
    raise ArgumentError, "#{flag} set to true without :#{bound_key} specified"
  end

  defp validate_exclude_opt!(_flag, _value, _bound_key, _bound), do: :ok

  defp validate_float_bounds!(min, max, exclude_min?, exclude_max?)
       when is_number(min) and is_number(max) do
    cond do
      min > max ->
        raise ArgumentError, "invalid float range: min #{min} > max #{max}"

      min == max and (exclude_min? or exclude_max?) ->
        raise ArgumentError,
              "empty float range: min #{min} and max #{max} cannot exclude boundary"

      exclude_min? and exclude_max? and next_float_up(min * 1.0) >= max * 1.0 ->
        raise ArgumentError, "no float exists strictly between #{min} and #{max}"

      true ->
        :ok
    end
  end

  defp validate_float_bounds!(_min, _max, _exclude_min?, _exclude_max?), do: :ok

  defp next_float_up(f) when f == 0.0 do
    <<next::64-float>> = <<0::1, 0::11, 1::52>>
    next
  end

  defp next_float_up(f) when f > 0.0 do
    <<bits::64-unsigned>> = <<f::64-float>>
    <<next::64-float>> = <<bits + 1::64-unsigned>>
    next
  end

  defp next_float_up(f) when f < 0.0 do
    <<bits::64-unsigned>> = <<f::64-float>>
    <<next::64-float>> = <<bits - 1::64-unsigned>>
    next
  end

  defp maybe_exclude_min(strategy, opts) do
    if opts[:exclude_min?] do
      min = opts[:min]
      StreamData.filter(strategy, &(&1 != min))
    else
      strategy
    end
  end

  defp maybe_exclude_max(strategy, opts) do
    if opts[:exclude_max?] do
      max = opts[:max]
      StreamData.filter(strategy, &(&1 != max))
    else
      strategy
    end
  end

  @doc """
  Generates `t:Decimal.t/0` values based on the given `opts`.

  ## Options

    - `:min` - (`t:Decimal.t/0`) the minimum value to generate (inclusive)
    - `:max` - (`t:Decimal.t/0`) the maximum value to generate (inclusive)
    - `:precision` - (`t:pos_integer/0`) maximum number of decimal places
    - `:allow_nan?` - (`boolean() | nil`) whether to allow `"NaN"`. If `nil`, then
    `"NaN"` is allowed unless either `:min` or `:max` is specified.
    - `:allow_infinity?` - (`boolean() | nil()`) whether to allow `"±Infinity"`. If `nil`,
    `"±Infinity"` is allowed based on `:min` and `:max`. If set to `true`, `"±Infinity"` is
    generated even if `:min` and `:max` are specified.

  ## Shrinking

  Shrinks towards `Decimal.new(0)` or `:min` if specified.
  """
  @spec decimal(Keyword.t()) :: StreamData.t(Decimal.t())
  def decimal(opts \\ []) when is_list(opts) do
    validate_decimal_opts!(opts)

    case {decimal_gen(opts), add_nan([], opts) ++ add_infinity([], opts)} do
      {nil, []} ->
        raise ArgumentError, "no decimal values can be generated with the given options"

      {nil, specials} ->
        StreamData.frequency(specials)

      {gen, specials} ->
        StreamData.frequency([{15, gen} | specials])
    end
  end

  defp validate_decimal_opts!(opts) do
    min = opts[:min]
    max = opts[:max]
    precision = opts[:precision]

    validate_decimal_bound!(:min, min)
    validate_decimal_bound!(:max, max)
    validate_decimal_precision!(precision)
    validate_optional_boolean!(:allow_nan?, opts[:allow_nan?])
    validate_optional_boolean!(:allow_infinity?, opts[:allow_infinity?])

    if is_decimal(min) and is_decimal(max) and Decimal.gt?(min, max) do
      raise ArgumentError, "min > max: #{min} > #{max}"
    end
  end

  defp validate_decimal_bound!(_key, nil), do: :ok

  defp validate_decimal_bound!(key, val) when is_decimal(val) do
    if Decimal.nan?(val) do
      raise ArgumentError, ":#{key} cannot be NaN"
    end

    :ok
  end

  defp validate_decimal_bound!(key, val) do
    raise ArgumentError, ":#{key} must be a Decimal, got: #{inspect(val)}"
  end

  defp validate_decimal_precision!(nil), do: :ok
  defp validate_decimal_precision!(p) when is_integer(p) and p > 0, do: :ok

  defp validate_decimal_precision!(p) do
    raise ArgumentError, ":precision must be a positive integer, got: #{inspect(p)}"
  end

  defp validate_optional_boolean!(_key, nil), do: :ok
  defp validate_optional_boolean!(_key, val) when is_boolean(val), do: :ok

  defp validate_optional_boolean!(key, val) do
    raise ArgumentError, ":#{key} must be a boolean or nil, got: #{inspect(val)}"
  end

  defp add_infinity(freqs, opts) do
    case opts[:allow_infinity?] do
      true ->
        [{1, inf()}, {1, neg_inf()} | freqs]

      false ->
        freqs

      nil ->
        freqs = if(allows_pos_inf?(opts[:max]), do: [{1, inf()} | freqs], else: freqs)
        if(allows_neg_inf?(opts[:min]), do: [{1, neg_inf()} | freqs], else: freqs)
    end
  end

  defp allows_pos_inf?(nil), do: true
  defp allows_pos_inf?(%Decimal{coef: :inf, sign: 1}), do: true
  defp allows_pos_inf?(_), do: false

  defp allows_neg_inf?(nil), do: true
  defp allows_neg_inf?(%Decimal{coef: :inf, sign: -1}), do: true
  defp allows_neg_inf?(_), do: false

  defp add_nan(freqs, opts) do
    case opts[:allow_nan?] do
      true -> [{1, nan()} | freqs]
      false -> freqs
      nil -> if(is_nil(opts[:min]) and is_nil(opts[:max]), do: [{1, nan()} | freqs], else: freqs)
    end
  end

  defp nan, do: StreamData.constant(Decimal.new("NaN"))
  defp inf, do: StreamData.constant(Decimal.new("Infinity"))
  defp neg_inf, do: StreamData.constant(Decimal.new("-Infinity"))

  defp decimal_gen(opts) do
    precision = opts[:precision]
    min = normalize_inf_bound(opts[:min], :min)
    max = normalize_inf_bound(opts[:max], :max)

    case {min, max} do
      {:only_pos_inf, _} -> if opts[:allow_infinity?] == false, do: nil, else: inf()
      {_, :only_neg_inf} -> if opts[:allow_infinity?] == false, do: nil, else: neg_inf()
      {nil, nil} -> unbounded_decimal_gen(precision)
      {min, nil} -> lower_bounded_decimal_gen(min, precision)
      {nil, max} -> upper_bounded_decimal_gen(max, precision)
      {min, max} -> bounded_decimal_gen(min, max, precision)
    end
  end

  defp normalize_inf_bound(%Decimal{coef: :inf, sign: -1}, :min), do: nil
  defp normalize_inf_bound(%Decimal{coef: :inf, sign: 1}, :min), do: :only_pos_inf
  defp normalize_inf_bound(%Decimal{coef: :inf, sign: 1}, :max), do: nil
  defp normalize_inf_bound(%Decimal{coef: :inf, sign: -1}, :max), do: :only_neg_inf
  defp normalize_inf_bound(bound, _side), do: bound

  defp unbounded_decimal_gen(nil) do
    StreamData.tuple(
      {StreamData.member_of([1, -1]), StreamData.non_negative_integer(), StreamData.integer()}
    )
    |> StreamData.map(fn {sign, coef, exp} -> Decimal.new(sign, coef, adjust_exp(exp)) end)
  end

  defp unbounded_decimal_gen(precision) do
    max_coef = pow10(precision) - 1

    StreamData.tuple(
      {StreamData.member_of([1, -1]), StreamData.integer(0..max_coef), StreamData.integer()}
    )
    |> StreamData.map(fn {sign, coef, exp} -> Decimal.new(sign, coef, adjust_exp(exp)) end)
  end

  defp lower_bounded_decimal_gen(min, precision) do
    ctx = decimal_context(precision, :ceiling)

    StreamData.tuple({StreamData.non_negative_integer(), StreamData.integer()})
    |> StreamData.map(fn {coef, exp} ->
      Decimal.Context.with(ctx, fn ->
        Decimal.add(min, Decimal.new(1, coef, adjust_exp(exp)))
      end)
    end)
  end

  defp upper_bounded_decimal_gen(max, precision) do
    ctx = decimal_context(precision, :floor)

    StreamData.tuple({StreamData.non_negative_integer(), StreamData.integer()})
    |> StreamData.map(fn {coef, exp} ->
      Decimal.Context.with(ctx, fn ->
        Decimal.sub(max, Decimal.new(1, coef, adjust_exp(exp)))
      end)
    end)
  end

  defp decimal_context(nil, rounding), do: %{Decimal.Context.get() | rounding: rounding}

  defp decimal_context(precision, rounding) do
    %{Decimal.Context.get() | precision: precision, rounding: rounding}
  end

  defp bounded_decimal_gen(min, max, nil) do
    if Decimal.eq?(min, max) do
      StreamData.constant(min)
    else
      top_exp = top_valid_exp(min, max)

      StreamData.non_negative_integer()
      |> StreamData.bind(fn shift ->
        exp = top_exp - shift
        lo = ceil_at_exp(min, exp)
        hi = floor_at_exp(max, exp)

        StreamData.integer(lo..hi)
        |> StreamData.map(&decimal_from_scaled(&1, exp))
      end)
    end
  end

  defp bounded_decimal_gen(min, max, precision) do
    max_coef = pow10(precision) - 1
    exp_gen = valid_precision_exp_gen(min, max, precision, max_coef)

    StreamData.bind(exp_gen, fn exp ->
      lo = max(ceil_at_exp(min, exp), -max_coef)
      hi = min(floor_at_exp(max, exp), max_coef)

      StreamData.integer(lo..hi)
      |> StreamData.map(&decimal_from_scaled(&1, exp))
    end)
  end

  defp valid_precision_exp_gen(min, max, precision, max_coef) do
    zero = Decimal.new(0)

    cond do
      Decimal.lte?(min, zero) and Decimal.gte?(max, zero) ->
        top_exp = zero_spanning_top_exp(min, max, zero)
        StreamData.non_negative_integer() |> StreamData.map(&(top_exp - &1))

      Decimal.gt?(min, zero) ->
        min_exp = find_min_exp_positive(min, precision, max_coef)
        max_exp = find_max_exp_bounded(min, max, min_exp)

        if min_exp > max_exp do
          raise ArgumentError, "no decimal with precision #{precision} exists in [#{min}, #{max}]"
        end

        StreamData.integer(min_exp..max_exp)

      true ->
        min_exp = find_min_exp_negative(max, precision, max_coef)
        max_exp = find_max_exp_bounded(min, max, min_exp)

        if min_exp > max_exp do
          raise ArgumentError, "no decimal with precision #{precision} exists in [#{min}, #{max}]"
        end

        StreamData.integer(min_exp..max_exp)
    end
  end

  defp top_valid_exp(min, max) do
    diff = Decimal.sub(max, min)
    mag = decimal_magnitude(diff)
    if ceil_at_exp(min, mag) <= floor_at_exp(max, mag), do: mag, else: mag - 1
  end

  defp zero_spanning_top_exp(min, max, zero) do
    cond do
      Decimal.eq?(min, zero) and Decimal.eq?(max, zero) -> 0
      Decimal.eq?(min, zero) -> decimal_magnitude(max)
      Decimal.eq?(max, zero) -> decimal_magnitude(min)
      true -> max(decimal_magnitude(min), decimal_magnitude(max))
    end
  end

  defp find_min_exp_positive(min, precision, max_coef) do
    start = decimal_magnitude(min) - precision + 1
    adjust_min_exp_positive(min, max_coef, start)
  end

  defp adjust_min_exp_positive(min, max_coef, exp) do
    cond do
      ceil_at_exp(min, exp) > max_coef -> adjust_min_exp_positive(min, max_coef, exp + 1)
      ceil_at_exp(min, exp - 1) <= max_coef -> adjust_min_exp_positive(min, max_coef, exp - 1)
      true -> exp
    end
  end

  defp find_min_exp_negative(max, precision, max_coef) do
    start = decimal_magnitude(max) - precision + 1
    adjust_min_exp_negative(max, max_coef, start)
  end

  defp adjust_min_exp_negative(max, max_coef, exp) do
    cond do
      floor_at_exp(max, exp) < -max_coef -> adjust_min_exp_negative(max, max_coef, exp + 1)
      floor_at_exp(max, exp - 1) >= -max_coef -> adjust_min_exp_negative(max, max_coef, exp - 1)
      true -> exp
    end
  end

  defp find_max_exp_bounded(min, max, min_exp) do
    if ceil_at_exp(min, min_exp) > floor_at_exp(max, min_exp) do
      min_exp - 1
    else
      upper =
        if Decimal.eq?(min, max) do
          min.exp
        else
          max(decimal_magnitude(min), decimal_magnitude(max))
        end

      step_down_valid_exp(min, max, max(min_exp, upper), min_exp)
    end
  end

  defp step_down_valid_exp(min, max, exp, min_exp) when exp > min_exp do
    if ceil_at_exp(min, exp) <= floor_at_exp(max, exp) do
      exp
    else
      step_down_valid_exp(min, max, exp - 1, min_exp)
    end
  end

  defp step_down_valid_exp(_min, _max, exp, _min_exp), do: exp

  defp decimal_magnitude(%Decimal{coef: 0}), do: 0

  defp decimal_magnitude(%Decimal{coef: coef, exp: exp}) do
    exp + byte_size(Integer.to_string(coef)) - 1
  end

  defp ceil_at_exp(%Decimal{sign: sign, coef: coef, exp: d_exp}, exp) do
    val = sign * coef
    delta = d_exp - exp

    if delta >= 0 do
      val * pow10(delta)
    else
      -Integer.floor_div(-val, pow10(-delta))
    end
  end

  defp floor_at_exp(%Decimal{sign: sign, coef: coef, exp: d_exp}, exp) do
    val = sign * coef
    delta = d_exp - exp

    if delta >= 0 do
      val * pow10(delta)
    else
      Integer.floor_div(val, pow10(-delta))
    end
  end

  defp decimal_from_scaled(val, exp) when val < 0, do: Decimal.new(-1, -val, exp)
  defp decimal_from_scaled(val, exp), do: Decimal.new(1, val, exp)

  defp pow10(n) when n >= 0, do: 10 ** n

  # Otherwise the generated numbers are too large for practical applications
  defp adjust_exp(exp) when exp <= 0, do: exp
  defp adjust_exp(exp), do: :math.log(exp) |> trunc()

  @doc """
  Generates a `t:Duration.t/0` struct.

  ## Options
    - `:min` - (`t:Duration.t/0` `|` `t:Keyword.t/0`) the minimum duration to generate.
    - `:max` - (`t:Duration.t/0` `|` `t:Keyword.t/0`) the maximum duration to generate.

  Keep in mind that units are collapsed into months, seconds and microseconds when normalizing
  bounds. Because `%Duration{}` fields default to `0`, passing `min: [week: 5]` also sets
  a `month >= 0` lower bound (so positive `:year` and `:month` values may be generated).

  Months (`:year` / `:month`) and time (`:week` through `:microsecond`) are bounded independently
  because months have no fixed length without a reference calendar or date. Consequently, `:min`
  must be less than or equal to `:max` in both dimensions separately; cross-dimension bounds such
  as `min: [month: 1, second: 100], max: [month: 2, second: 10]` raise `ArgumentError`.

  ## Shrinking
  Shrinks towards zero values. Keep in mind that individual unit fields in `t:Duration.t/0`
  structs can be negative as long as the normalized total respects `:min` and `:max`.
  """
  @spec duration(Keyword.t()) :: StreamData.t(Duration.t())
  def duration(opts \\ []) when is_list(opts) do
    case {opts[:min], opts[:max]} do
      {nil, nil} ->
        unbounded_duration()

      {min, _} when is_list(min) ->
        duration(Keyword.update!(opts, :min, &Duration.new!/1))

      {_, max} when is_list(max) ->
        duration(Keyword.update!(opts, :max, &Duration.new!/1))

      {min, max}
      when (is_nil(min) or is_struct(min, Duration)) and (is_nil(max) or is_struct(max, Duration)) ->
        bounded_duration(normalize(min), normalize(max))

      {min, max} ->
        raise ArgumentError,
              "invalid options for duration/1: min=#{inspect(min)}, max=#{inspect(max)}"
    end
  end

  defp unbounded_duration do
    StreamData.fixed_map(%{
      year: StreamData.integer(),
      month: StreamData.integer(),
      week: StreamData.integer(),
      day: StreamData.integer(),
      hour: StreamData.integer(),
      minute: StreamData.integer(),
      second: StreamData.integer(),
      microsecond: StreamData.tuple({StreamData.integer(), StreamData.integer(0..6)})
    })
    |> StreamData.map(&(&1 |> Enum.to_list() |> Duration.new!()))
  end

  defp bounded_duration(min, max) do
    validate_duration_bounds!(min, max)

    StreamData.tuple({bounded_time(min, max), bounded_month(min, max)})
    |> StreamData.map(fn {time_part, month_part} ->
      Map.merge(time_part, month_part) |> Duration.new!()
    end)
  end

  defp validate_duration_bounds!(%{month: min_m} = min, %{month: max_m} = max) do
    if min_m > max_m do
      raise ArgumentError, "min duration months (#{min_m}) > max duration months (#{max_m})"
    end

    min_us = total_us(min)
    max_us = total_us(max)

    if not is_nil(min_us) and not is_nil(max_us) and min_us > max_us do
      raise ArgumentError, "min duration time (#{min_us}us) > max duration time (#{max_us}us)"
    end
  end

  defp validate_duration_bounds!(_min, _max), do: :ok

  defp bounded_time(min, max) do
    us_bounds =
      [min: total_us(min), max: total_us(max)]
      |> Enum.reject(fn {_k, v} -> is_nil(v) end)

    if us_bounds == [] do
      StreamData.constant(Map.new())
    else
      precision = max_precision(min, max)

      StreamData.tuple({
        more_integer(us_bounds),
        StreamData.fixed_map(%{
          week: StreamData.integer(),
          day: StreamData.integer(),
          hour: StreamData.integer(),
          minute: StreamData.integer()
        })
      })
      |> StreamData.map(fn {target_us, duration} ->
        target_seconds = div(target_us, 1_000_000)
        rem_us = rem(target_us, 1_000_000)
        effective_precision = effective_microsecond_precision(rem_us, precision)
        normalized = normalize(duration)

        duration
        |> Map.put(:second, target_seconds - normalized[:second])
        |> Map.put(:microsecond, {rem_us, effective_precision})
      end)
    end
  end

  defp effective_microsecond_precision(0, precision), do: precision
  defp effective_microsecond_precision(_rem_us, 6), do: 6

  defp effective_microsecond_precision(rem_us, precision) do
    if rem(rem_us, pow10(6 - precision)) == 0, do: precision, else: 6
  end

  defp total_us(%{second: s, microsecond: {us, _prec}}), do: s * 1_000_000 + us
  defp total_us(%{second: s}), do: s * 1_000_000
  defp total_us(%{microsecond: {us, _prec}}), do: us
  defp total_us(_), do: nil

  defp max_precision(%{microsecond: {_, p1}}, %{microsecond: {_, p2}}), do: max(p1, p2)
  defp max_precision(%{microsecond: {_, p}}, _), do: p
  defp max_precision(_, %{microsecond: {_, p}}), do: p
  defp max_precision(_, _), do: 0

  defp bounded_month(%{month: min}, %{month: max}), do: month(min: min, max: max)
  defp bounded_month(_, %{month: max}), do: month(max: max)
  defp bounded_month(%{month: min}, _), do: month(min: min)
  defp bounded_month(_, _), do: StreamData.constant(Map.new())

  defp month(kw) do
    StreamData.tuple({more_integer(kw), StreamData.integer()})
    |> StreamData.map(fn {target_months, year} ->
      %{year: year, month: target_months - year * 12}
    end)
  end

  @default_datetime_epoch ~U[2000-01-01 00:00:00Z]

  @doc """
  Generates `t:DateTime.t/0` structs.

  ## Options

    - `:min` - (`t:DateTime.t/0`) if present, only datetimes after this value are generated
    - `:max` - (`t:DateTime.t/0`) if present, only datetimes before this value are generated
    - `:date` - (`StreamData.t(Date.t())`) if present, uses this strategy for the date part
    - `:time` - (`StreamData.t(Time.t())`) if present, uses this strategy for the time part

  If `:min` and/or `:max` are provided then `:date` and `:time` are ignored

  ## Shrinking

  Shrinks according to the provided options:
  - `:min` and/or `:max` provided -> towards `:min`
  - `:max` provided -> towards `:max`
  - `:date` and/or `:time` provided -> towards the combination of the generators
  - No range provided: towards `~U[2000-01-01 00:00:00Z]`
  """
  @spec datetime(Keyword.t()) :: StreamData.t(DateTime.t())
  def datetime(opts \\ []) when is_list(opts) do
    case {opts[:min], opts[:max]} do
      {%DateTime{} = min, %DateTime{} = max} ->
        if DateTime.after?(min, max) do
          raise ArgumentError, "min datetime > max datetime: #{min} > #{max}"
        end

        microseconds = DateTime.diff(max, min, :microsecond)
        StreamData.map(StreamData.integer(0..microseconds), &DateTime.add(min, &1, :microsecond))

      {%DateTime{} = min, nil} ->
        StreamData.map(StreamData.non_negative_integer(), &DateTime.add(min, &1, :second))

      {nil, %DateTime{} = max} ->
        StreamData.map(StreamData.non_negative_integer(), &DateTime.add(max, &1 * -1, :second))

      {nil, nil} ->
        unbounded_datetime(opts)

      {min, max} ->
        raise ArgumentError,
              "invalid options for datetime/1: min=#{inspect(min)}, max=#{inspect(max)}"
    end
  end

  defp unbounded_datetime(opts) do
    if Enum.any?(opts, fn {k, _} -> k in [:date, :time] end) do
      date_strategy = Keyword.get_lazy(opts, :date, fn -> StreamData.date() end)
      time_strategy = Keyword.get_lazy(opts, :time, fn -> time() end)

      StreamData.tuple({date_strategy, time_strategy})
      |> StreamData.map(fn {date, time} -> DateTime.new!(date, time) end)
    else
      StreamData.map(StreamData.integer(), fn seconds ->
        DateTime.add(@default_datetime_epoch, seconds, :second)
      end)
    end
  end

  @doc """
  Generates valid strings from a given regex.

  Refer to the [README](./README.md#regex-support) for the list of supported regex features and patterns.

  ## Options
  - `:character_set` - (`:printable | :all`) if set to `:printable` only
  printable characters are generated, otherwise all valid characters in the active encoding
  (ASCII `0..127` by default, or all valid Unicode scalar values under `/u` / `(*UTF)`) can
  be generated. Defaults to `:all`
  - `:fullmatch?` - (`t:boolean/0`) when `true`, generates strings that match the pattern in
  their entirety without prepending or appending unanchored surrounding text (equivalent to
  anchoring with `\\A...\\z`). Defaults to `false`
  - `:alphabet` - (`t:String.t/0 | Range.t() | [char() | String.t()] | MapSet.t()`) restricts
  character classes, `.`, meta sequences, and unanchored padding to the intersection with the
  provided set of characters. Defaults to `nil` (no additional restriction)
  - `:max_length` - (`t:pos_integer/0`) the maximum string length. Minimum length
  validation counts regex codepoints while generated outputs are bounded by `String.length/1`
  (grapheme count).

  Keep in mind that passing `:max_length` might cause the function to raise. The option
  is simply a "hint" to improve the generation of new values. For example,
  `MoreStreamData.from_regex(~r/^\\d{10,15}$/, max_length: 8)` raises because the regex cannot
  generate strings of the specified `:min_length`. Rely on `:max_length` as last resort only when
  the length of the total string cannot be encoded as part of the regex pattern.

  ## Shrinking
  Shrinks towards lower ASCII characters and shorter expressions. For example
  `from_regex(~r/[A-Z]+_[a-z]+/)` shrinks towards `A_a`
  """
  @spec from_regex(Regex.t() | String.t(), Keyword.t()) :: StreamData.t(String.t())
  def from_regex(regex, opts \\ []), do: RegexGen.Strategy.from_regex(regex, opts)

  @doc """
  Generates valid domains according to [RFC-1035](https://datatracker.ietf.org/doc/html/rfc1035)

  Top Level Domains are sampled from the [IANA List](https://data.iana.org/TLD/tlds-alpha-by-domain.txt), excluding
  punycode (`"xn--.*"`) domains

  ## Options

    - `:max_length` - (`t:pos_integer/0`) the maximum length of the entire domain.
    Must be `4 <= :max_length <= 253` as per RFC-1035 (255 octets in wire format corresponds
    to 253 characters in dotted textual notation). Defaults to `253`.
    - `:max_label_length` - (`t:pos_integer/0`) the maximum length of each subdomain label
    (excluding the top-level domain). Must be `1 <= :max_label_length <= 63` as per RFC-1035.
    Defaults to `63`.

  ## Shrinking

  Shrinks towards shorter and fewer labels, and to `"com"` top level domain, if allowed by
  `:max_length`
  """
  @spec domain(Keyword.t()) :: StreamData.t(String.t())
  def domain(opts \\ []) do
    opts = validate_domain_opts(opts)
    max_length = Keyword.fetch!(opts, :max_length)
    max_label_length = Keyword.fetch!(opts, :max_label_length)

    domain_gen = Domain.domain_gen(max_length)

    # Maximum number of subdomains is 125:
    # 125 1-character subdomains + 125 "." separators = 250, leaving 2-3 chars for TLD (<= 253)
    StreamData.bind(domain_gen, fn tld ->
      remaining = max_length - byte_size(tld) - 1
      max_labels = min(125, div(max_length - byte_size(tld), 2))
      label_gen = Domain.label_gen(min(max_label_length, remaining))

      StreamData.list_of(label_gen, min_length: 1, max_length: max_labels)
      |> StreamData.map(fn [first | rest] ->
        take_labels(rest, max_length, first <> "." <> tld)
      end)
    end)
  end

  defp take_labels(labels, max_length, tld) do
    Enum.reduce_while(labels, tld, fn label, acc ->
      new_acc = label <> "." <> acc
      if(byte_size(new_acc) > max_length, do: {:halt, acc}, else: {:cont, new_acc})
    end)
  end

  defp validate_domain_opts(opts) do
    opts = Keyword.merge([max_length: 253, max_label_length: 63], opts)
    max_length = opts[:max_length]
    max_label_length = opts[:max_label_length]

    if max_length not in 4..253 do
      raise ArgumentError, ":max_length must be between [4, 253], got: #{max_length}"
    end

    if max_label_length not in 1..63 do
      raise ArgumentError, ":max_label_length must be between [1, 63], got: #{max_label_length}"
    end

    opts
  end

  @doc """
  Generates valid `http/https` URLs according to [RFC-3986](https://www.rfc-editor.org/rfc/rfc3986.html)

  URLs contain ASCII characters only
  """
  @spec url() :: StreamData.t(String.t())
  def url do
    scheme = StreamData.member_of(["http", "https"])
    port = StreamData.integer(1..65_535) |> StreamData.map(&":#{&1}")

    path =
      @ascii_printable
      |> StreamData.string()
      |> StreamData.map(fn path -> URI.encode(path, &URI.char_unreserved?/1) end)
      |> StreamData.list_of()
      |> StreamData.map(&Enum.join(&1, "/"))

    fragment =
      @ascii_printable
      |> StreamData.string()
      |> StreamData.map(fn fragment -> "##{URI.encode(fragment, &URI.char_unreserved?/1)}" end)

    StreamData.tuple({
      scheme,
      domain(),
      StreamData.one_of([blank(), port]),
      path,
      StreamData.one_of([blank(), fragment])
    })
    |> StreamData.map(fn {scheme, domain, port, path, fragment} ->
      "#{scheme}://#{domain}#{port}/#{path}#{fragment}"
    end)
  end

  defp blank, do: StreamData.constant("")

  @doc """
  Generates valid email addresses.

  Does not follow RFC-5322. Instead, it generates emails considered valid by the most
  common internet providers. Some differences:
  - Addresses are limited to ASCII characters
  - No double quotes (`"`) allowed
  - No single domain such as `john@doe`
  - No IP address as domain

  ## Options

    - `:domains` - (`StreamData.t(String.t())`) strategy that generates domains. If not
    provided then `domain/1` is used.
    - `:max_length` - (`t:pos_integer/0`) maximum length of the entire email. Must be
    at least `6`, since the shortest possible email is of the form `a@b.cd`. Defaults
    to the maximum email length allowed (254)


  ## Shrinking
  Shrinks towards shorter local parts. The domain part follows `:domains` behaviour.
  """
  @spec email(Keyword.t()) :: StreamData.t(String.t())
  def email(opts \\ []) do
    max_length = Keyword.get(opts, :max_length, 254)

    if not is_integer(max_length) or max_length < 6 do
      raise ArgumentError, ":max_length must be >= 6, got: #{inspect(max_length)}"
    end

    case Keyword.get(opts, :domains) do
      nil ->
        email_with_default_domains(max_length)

      %StreamData{} = domains_gen ->
        email_with_custom_domains(domains_gen, max_length)

      invalid ->
        raise ArgumentError, ":domains must be a StreamData generator, got: #{inspect(invalid)}"
    end
  end

  defp email_with_custom_domains(domains_gen, max_length) do
    domains_gen
    |> StreamData.filter(fn domain ->
      String.contains?(domain, ".") and String.length(domain) <= max_length - 2
    end)
    |> StreamData.bind(fn domain ->
      local_max = min(64, max_length - 1 - String.length(domain))

      local_part_gen(local_max)
      |> StreamData.map(&"#{&1}@#{domain}")
    end)
  end

  defp email_with_default_domains(max_length) do
    # Since the shortest domain part is '@b.cd' which contains 5 characters,
    # we cannot generate local parts longer than max_length - 5. Additionally the local
    # part cannot be longer than 64 characters.
    local_part_gen(min(64, max_length - 5))
    |> StreamData.bind(fn local ->
      domain_max_length = min(253, max_length - 1 - String.length(local))

      domain(max_length: domain_max_length)
      |> StreamData.map(&"#{local}@#{&1}")
    end)
  end

  defp local_part_gen(max_length) do
    email_chars()
    |> StreamData.string(min_length: 1, max_length: max_length)
    |> StreamData.map(fn raw ->
      raw |> String.trim(".") |> String.replace(~r/\.{2,}/, ".")
    end)
    |> StreamData.filter(&(&1 != ""))
  end

  defp email_chars do
    ~c"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!#$%&'*+-/=^_`{|}~."
  end

  @doc """
  Returns a list of elements from the input enum in random order.

  This function can return duplicates if the input enum contains duplicate elements.

  ## Options

    - `:min_length` - (`t:non_neg_integer/0`) the minimum length of the list. Defaults to 0
    - `:max_length` - (`t:non_neg_integer/0`) the maximum length of the list. Defaults to
    the length of the input enum.

  ## Shrinking
  Shrinks towards smaller lists and in the same order as the original input
  """
  @spec sample(Enum.t(), Keyword.t()) :: StreamData.t(list())
  def sample(enum, opts \\ []) do
    elements = Enum.to_list(enum)
    len = length(elements)

    min_length = Keyword.get(opts, :min_length, 0)
    max_length = Keyword.get(opts, :max_length, len)

    if not is_integer(min_length) or min_length < 0 do
      raise ArgumentError,
            "min_length must be a non-negative integer, got: #{inspect(min_length)}"
    end

    if not is_integer(max_length) or max_length < 0 do
      raise ArgumentError,
            "max_length must be a non-negative integer, got: #{inspect(max_length)}"
    end

    if min_length > max_length do
      raise ArgumentError, "min_length > max_length: #{min_length} > #{max_length}"
    end

    if min_length > len do
      raise ArgumentError, "min_length > length of enum: #{min_length} > #{len}"
    end

    effective_max = min(max_length, len)

    StreamData.tuple(
      {StreamData.shuffle(elements), StreamData.integer(min_length..effective_max)}
    )
    |> StreamData.map(fn {shuffled, to_take} -> Enum.take(shuffled, to_take) end)
  end
end

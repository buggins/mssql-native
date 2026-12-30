/++
Conversions of values on the wire to D values, for the getters of
`mssql.result.QueryResult`.

Copyright: Copyright © 2026, Vadim Lopatin
License:   $(LINK2 https://www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
+/
module mssql.types.values;

import std.conv : to;
import std.traits : hasElaborateCopyConstructor, hasElaborateDestructor;
import std.uuid : UUID;
import std.variant : Variant;
import dbwire.io.buffer : fromLittleEndian;
import dbwire.types.decimal : Decimal;
import mssql.exception : ClientException;
import dbwire.charset.utf16 : decodeUtf16le;
import mssql.types.temporal : TemporalKind, decodeTemporal, isTemporal;
import mssql.types.typeinfo : Collation, TdsType, TypeInfo, ValueFormat, hexDigits, rowversionUserType;

/// Whether values of type `t` are integers (or `bit`).
bool isInteger(const ref TypeInfo t) @safe pure nothrow @nogc
{
    switch (t.type)
    {
    case TdsType.int1:
    case TdsType.int2:
    case TdsType.int4:
    case TdsType.int8:
    case TdsType.intN:
    case TdsType.bit:
    case TdsType.bitN:
        return true;
    default:
        return false;
    }
}

/// Whether values of type `t` are `decimal`/`numeric`.
bool isDecimal(const ref TypeInfo t) @safe pure nothrow @nogc
{
    return t.type == TdsType.decimalN || t.type == TdsType.numericN || t.type == TdsType.decimal
        || t.type == TdsType.numeric;
}

/// Whether values of type `t` are `money`/`smallmoney`.
bool isMoney(const ref TypeInfo t) @safe pure nothrow @nogc
{
    return t.type == TdsType.money || t.type == TdsType.money4 || t.type == TdsType.moneyN;
}

/// Whether values of type `t` are `real`/`float`.
bool isFloat(const ref TypeInfo t) @safe pure nothrow @nogc
{
    return t.type == TdsType.float4 || t.type == TdsType.float8 || t.type == TdsType.floatN;
}

/// Whether values of type `t` are binary strings (`binary`, `varbinary`, `image`).
bool isBinary(const ref TypeInfo t) @safe pure nothrow @nogc
{
    switch (t.type)
    {
    case TdsType.binary:
    case TdsType.varbinary:
    case TdsType.bigBinary:
    case TdsType.bigVarbinary:
    case TdsType.image:
        return true;
    default:
        return false;
    }
}

/++
The integer in `bytes`, a value of type `t`. Decimals and money are truncated
towards zero; `rowversion` gives its counter.

Throws: `ClientException` for other types, or if a decimal doesn't fit in a `long`.
+/
long integerValue(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe
{
    if (t.userType == rowversionUserType && bytes.length == 8)
    {
        import dbwire.io.buffer : fromBigEndian;

        // rowversion: a big-endian counter (CAST(rv AS bigint))
        return fromBigEndian!long(bytes[0 .. 8]);
    }
    if (isDecimal(t) || isMoney(t))
    {
        const u = smallUnscaled(t, bytes);
        if (u.valid && u.scale < pow10.length)
        {
            const whole = u.magnitude / pow10[u.scale]; // truncated towards zero
            if (whole <= long.max)
                return u.negative ? -cast(long) whole : cast(long) whole;
        }
        return decimalValue(t, bytes).toLong(); // large or invalid: throws
    }
    if (!isInteger(t))
        throw unsupported(t, "an integer");
    switch (bytes.length)
    {
    case 1:
        return bytes[0]; // tinyint is unsigned
    case 2:
        return fromLittleEndian!short(bytes[0 .. 2]);
    case 4:
        return fromLittleEndian!int(bytes[0 .. 4]);
    case 8:
        return fromLittleEndian!long(bytes[0 .. 8]);
    default:
        throw new ClientException("Invalid integer of " ~ bytes.length.to!string ~ " bytes");
    }
}

/++
The floating-point value in `bytes`, a value of type `t` (`real`, `float`,
integers, decimals, money).

Throws: `ClientException` for other types.
+/
double floatValue(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe
{
    import std.bitmanip : littleEndianToNative;

    if (isInteger(t))
        return cast(double) integerValue(t, bytes);
    if (isDecimal(t) || isMoney(t))
    {
        const u = smallUnscaled(t, bytes);
        if (u.valid && u.magnitude <= 1UL << 53 && u.scale < exactPow10.length)
        {
            // both operands are exact doubles, so one division rounds correctly
            const d = u.magnitude / exactPow10[u.scale];
            return u.negative ? -d : d;
        }
        return decimalValue(t, bytes).toDouble();
    }
    if (!isFloat(t))
        throw unsupported(t, "a floating-point number");
    if (bytes.length == 4)
    {
        const ubyte[4] b = bytes[0 .. 4];
        return littleEndianToNative!float(b);
    }
    if (bytes.length == 8)
    {
        const ubyte[8] b = bytes[0 .. 8];
        return littleEndianToNative!double(b);
    }
    throw new ClientException("Invalid floating-point value of " ~ bytes.length.to!string ~ " bytes");
}

/++
The exact value in `bytes`, a value of type `t`: `decimal`/`numeric` with
their scale, `money`/`smallmoney` with scale 4, integers with scale 0.

Throws: `ClientException` for other types.
+/
Decimal decimalValue(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe
{
    import dbwire.types.wideint : Int256;

    if (isInteger(t))
        return Decimal.fromLong(integerValue(t, bytes));
    if (isMoney(t))
    {
        if (bytes.length != 8 && bytes.length != 4)
            throw new ClientException("Invalid " ~ t.name ~ " value");
        return Decimal(Int256(moneyUnscaled(bytes)), 4);
    }
    if (!isDecimal(t))
        throw unsupported(t, "a decimal");
    // a sign byte (1 positive, 0 negative), then the magnitude: little-endian, 4 to 16 bytes
    if (bytes.length < 2 || bytes.length > 17 || bytes[0] > 1)
        throw new ClientException("Invalid " ~ t.name ~ " value");
    Int256 unscaled;
    foreach (i, b; bytes[1 .. $])
        unscaled.words[i / 8] |= cast(ulong) b << (8 * (i % 8));
    if (bytes[0] == 0)
    {
        // two's complement: invert and add one (the magnitude is below 2^128)
        bool carry = true;
        foreach (ref w; unscaled.words)
        {
            w = ~w;
            if (carry)
                carry = ++w == 0;
        }
    }
    return Decimal(unscaled, t.scale);
}

// money (8 bytes): the high 32 bits, then the low 32 bits of value × 10^4; smallmoney (4 bytes): an int
private long moneyUnscaled(scope const(ubyte)[] bytes) @safe pure nothrow @nogc
in (bytes.length == 8 || bytes.length == 4)
{
    if (bytes.length == 4)
        return fromLittleEndian!int(bytes[0 .. 4]);
    return (cast(long) fromLittleEndian!int(bytes[0 .. 4]) << 32) | fromLittleEndian!uint(bytes[4 .. 8]);
}

// A decimal or money value as sign, magnitude and scale
private struct Unscaled
{
    bool valid; // false: the magnitude needs more than 64 bits, or the bytes are invalid
    bool negative;
    ulong magnitude;
    uint scale;
}

private Unscaled smallUnscaled(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe pure nothrow @nogc
{
    Unscaled u;
    if (isMoney(t))
    {
        if (bytes.length != 8 && bytes.length != 4)
            return u;
        const v = moneyUnscaled(bytes);
        u.negative = v < 0;
        u.magnitude = u.negative ? -cast(ulong) v : v;
        u.scale = 4;
        u.valid = true;
        return u;
    }
    // a sign byte (1 positive, 0 negative), then the little-endian magnitude
    if (bytes.length < 2 || bytes.length > 17 || bytes[0] > 1)
        return u;
    const end = bytes.length < 9 ? bytes.length : 9;
    foreach (b; bytes[end .. $])
        if (b != 0)
            return u;
    foreach_reverse (b; bytes[1 .. end])
        u.magnitude = (u.magnitude << 8) | b;
    u.negative = bytes[0] == 0 && u.magnitude != 0; // no negative zero
    u.scale = t.scale;
    u.valid = true;
    return u;
}

private static immutable ulong[20] pow10 = () {
    ulong[20] p = 1;
    foreach (i; 1 .. p.length)
        p[i] = p[i - 1] * 10;
    return p;
}();

// 10^0 to 10^22: the powers of ten a double holds exactly
private static immutable double[23] exactPow10 = () {
    double[23] p = 1;
    foreach (i; 1 .. p.length)
        p[i] = p[i - 1] * 10;
    return p;
}();

/++
The `uniqueidentifier` in `bytes`. The first three groups are little-endian on
the wire, the rest is in order.

Throws: `ClientException` for other types.
+/
UUID uuidValue(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe
{
    if (t.type != TdsType.guid)
        throw unsupported(t, "a UUID");
    if (bytes.length != 16)
        throw new ClientException("Invalid uniqueidentifier value");
    ubyte[16] b = [
        bytes[3], bytes[2], bytes[1], bytes[0], bytes[5], bytes[4], bytes[7], bytes[6], bytes[8],
        bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
    ];
    return UUID(b);
}

/++
The value in `bytes` (of type `t`) as text, as SQL Server writes it:

$(UL
$(LI strings as they are; `char`/`varchar` decoded from the collation's code page;)
$(LI integers and decimals in decimal, decimals with all their `scale` digits;)
$(LI `money` with 4 fraction digits (`CONVERT` style 2);)
$(LI `real`/`float` as the shortest decimal that reads back as the same value,
    e.g. `0.1` (SQL Server's default `CONVERT` keeps only 6 digits);)
$(LI dates and times as `CONVERT(nvarchar, x)` writes them, `datetime` with style
    121 (`2024-01-31 12:34:56.997`), `smalldatetime` with style 120;)
$(LI `uniqueidentifier` in upper case, binary strings as `0x` and upper-case hex
    (`CONVERT` style 1).)
)

Throws: `ClientException` for types without a text form yet, and for
`char`/`varchar` in a code page that is not supported.
+/
string textValue(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe
{
    switch (t.type)
    {
    case TdsType.nvarchar:
    case TdsType.nchar:
    case TdsType.ntext:
    case TdsType.xml: // UTF-16LE on the wire
        return decodeUtf16le(bytes);
    case TdsType.bigVarchar:
    case TdsType.bigChar:
    case TdsType.varchar:
    case TdsType.char_:
    case TdsType.text:
        return eightBitText(t, bytes);
    case TdsType.guid:
        return guidText(t, bytes);
    default:
        if (isInteger(t))
            return integerValue(t, bytes).to!string;
        if (isDecimal(t) || isMoney(t))
            return decimalValue(t, bytes).toFixedString();
        if (isFloat(t))
            return shortestText(floatValue(t, bytes), bytes.length == 4);
        if (isTemporal(t))
            return decodeTemporal(t, bytes).toString();
        if (isBinary(t))
            return hexText(bytes);
        throw unsupported(t, "text");
    }
}

/++
The value in `bytes` (of type `t`) as a `Variant` holding its natural D type:
`ubyte` (`tinyint`), `short`, `int`, `long`, `bool` (`bit`), `float`
(`real`), `double`, `Decimal` (decimals and money), `string`, `ubyte[]`
(binary strings), `Date`, `Duration` (`time`: since midnight), `SysTime`
(`datetime2`, `datetime`, `smalldatetime` in UTC; `datetimeoffset` with its
offset), `UUID`.

Throws: `ClientException` for types that are not supported yet.
+/
Variant variantValue(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe
{
    if (isInteger(t))
    {
        const v = integerValue(t, bytes);
        if (t.type == TdsType.bit || t.type == TdsType.bitN)
            return makeVariant(v != 0);
        switch (bytes.length)
        {
        case 1:
            return makeVariant(cast(ubyte) v);
        case 2:
            return makeVariant(cast(short) v);
        case 4:
            return makeVariant(cast(int) v);
        default:
            return makeVariant(v);
        }
    }
    if (isFloat(t))
    {
        const v = floatValue(t, bytes);
        return bytes.length == 4 ? makeVariant(cast(float) v) : makeVariant(v);
    }
    if (isDecimal(t) || isMoney(t))
        return makeVariant(decimalValue(t, bytes));
    if (isBinary(t))
        return makeVariant(bytes.dup);
    if (t.type == TdsType.guid)
        return makeVariant(uuidValue(t, bytes));
    if (isTemporal(t))
    {
        const v = decodeTemporal(t, bytes);
        final switch (v.kind)
        {
        case TemporalKind.date:
            return makeVariant(v.date);
        case TemporalKind.time:
            return makeVariant(v.sinceMidnight);
        case TemporalKind.dateTime:
        case TemporalKind.dateTimeOffset:
            return makeVariant(v.sysTime);
        }
    }
    return makeVariant(textValue(t, bytes));
}

/++
Wraps `value` in a `Variant`: memory-safe, but `std.variant` is not annotated
`@safe`. Only for types whose copy and destruction are plain (the attribute
would hide a `@system` postblit, copy constructor or destructor of `T`).
+/
package(mssql) Variant makeVariant(T)(T value) @trusted
        if (!hasElaborateCopyConstructor!T && !hasElaborateDestructor!T)
{
    import std.traits : Unqual;

    // a Variant of a const(long) doesn't convert to long
    Unqual!T copy = value;
    return Variant(copy);
}

unittest
{
    // the types that getVariant promises, without const (#93)
    import mssql.types.typeinfo : ValueFormat;

    const bigint = TypeInfo(TdsType.intN, ValueFormat.byteLength, 8);
    const(ubyte)[] bytes = [42, 0, 0, 0, 0, 0, 0, 0];
    const v = variantValue(bigint, bytes);
    assert(v.type == typeid(long) && v.get!long == 42);
    const real8 = TypeInfo(TdsType.floatN, ValueFormat.byteLength, 8);
    bytes = [0, 0, 0, 0, 0, 0, 0xF8, 0x3F];
    const d = variantValue(real8, bytes);
    assert(d.type == typeid(double) && d.get!double == 1.5);
}

/// `char`/`varchar` text in the code page of the column collation.
private string eightBitText(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe pure
{
    import dbwire.charset.codepage : CodePage;
    import mssql.types.collations : codePageOf;

    foreach (b; bytes)
        if (b >= 0x80)
        {
            const number = codePageOf(t.collation);
            CodePage page;
            if (number <= 0 || !CodePage.find(number, page))
                throw new ClientException("Text in code page " ~ (number < 0 ? "?" : number.to!string)
                        ~ " (collation LCID 0x" ~ t.collation.lcid.to!string(16) ~ ", sort id " ~ t.collation
                            .sortId.to!string ~ ") is not supported; use nvarchar or a UTF-8 collation");
            return page.decode(bytes);
        }
    return cast(string) bytes.idup; // ASCII is UTF-8
}

/++
The shortest decimal text that reads back as `value` (as a `float` if
`single`) whatever way the reader rounds ties: dbwire's `shortestDigits`
with `Ties.avoid`, never a text exactly halfway between two values (SQL
Server reads the tie `-3.668192745606422e+16` as the lower neighbour, a
correctly rounded `strtod` as the even one), laid out by `formatDigits`:
plain when the decimal exponent X of d.ddd × 10^X is at least -4 and below
15 (6 for `real`: the digits each type is guaranteed to hold; SQL Server's
own text also writes `100`), else `d.ddde±XX` with at least two exponent
digits: `0.1`, `-1.5`, `100`, `1e+15`, `1.5e-05`; `nan`, `-nan`, `inf`,
`-inf` as `%g` writes them.
+/
private string shortestText(double value, bool single) @safe pure nothrow
{
    import std.math : isInfinity, isNaN, signbit;
    import dbwire.types.floattext : FloatLayout, Ties, formatDigits, shortestDigits;

    if (single)
        value = cast(float) value;
    if (isNaN(value))
        return signbit(value) ? "-nan" : "nan";
    if (isInfinity(value))
        return value < 0 ? "-inf" : "inf";
    if (value == 0)
        return signbit(value) ? "-0" : "0";
    const d = single ? shortestDigits(cast(float) value, Ties.avoid) : shortestDigits(value, Ties.avoid);
    return formatDigits(d, signbit(value) != 0, FloatLayout(-4, single ? 6 : 15, false));
}

@safe unittest
{
    import std.math : ldexp;

    assert(shortestText(0.1, false) == "0.1" && shortestText(0.1f, true) == "0.1");
    double sum = 0.1;
    sum += 0.2; // at run time: a constant expression is folded at real precision
    assert(shortestText(sum, false) == "0.30000000000000004");
    assert(shortestText(-1.5, false) == "-1.5" && shortestText(1e300, false) == "1e+300");
    assert(shortestText(100, false) == "100" && shortestText(123_456_789.125, false) == "123456789.125");
    assert(shortestText(1e14, false) == "100000000000000" && shortestText(1e15, false) == "1e+15");
    assert(shortestText(123_456_789_012_345.6, false) == "123456789012345.6");
    assert(shortestText(1.2345678901234567e17, false) == "1.2345678901234566e+17");
    assert(shortestText(100_000, true) == "100000" && shortestText(1_000_000, true) == "1e+06");
    assert(shortestText(1_234_567, true) == "1.234567e+06" && shortestText(1e-5, true) == "1e-05");
    assert(shortestText(0.0001, false) == "0.0001" && shortestText(1.5e-5, false) == "1.5e-05");
    assert(shortestText(-0.0, false) == "-0" && shortestText(double.nan, false) == "nan");
    assert(shortestText(-double.infinity, false) == "-inf");
    assert(shortestText(double.max, false) == "1.7976931348623157e+308");
    assert(shortestText(ldexp(1.0, -1074), false) == "5e-324" && shortestText(float.max, true) == "3.4028235e+38");
    assert(shortestText(1e300, true) == "inf"); // a real: what the float becomes
    assert(shortestText(-36_681_927_456_064_224.0, false) == "-3.6681927456064224e+16"); // not the tie -3.668192745606422e+16
}

// `0x` and two upper-case hex digits per byte
private string hexText(scope const(ubyte)[] bytes) @safe pure nothrow
{
    static char[] build(scope const(ubyte)[] bytes) @safe pure nothrow
    {
        auto r = new char[2 + 2 * bytes.length];
        r[0 .. 2] = "0x";
        foreach (i, b; bytes)
        {
            r[2 + 2 * i] = hexDigits[b >> 4];
            r[3 + 2 * i] = hexDigits[b & 15];
        }
        return r;
    }

    return build(bytes); // a new array from a pure function: unique, so it converts
}

// A uniqueidentifier as SQL Server writes it: the first three groups little-endian, upper-case hex
private string guidText(const ref TypeInfo t, scope const(ubyte)[] bytes) @safe pure
{
    static immutable ubyte[16] order = [3, 2, 1, 0, 5, 4, 7, 6, 8, 9, 10, 11, 12, 13, 14, 15];
    if (bytes.length != 16)
        throw new ClientException("Invalid " ~ t.name ~ " value");
    char[36] r;
    size_t n;
    foreach (i, k; order)
    {
        if (i == 4 || i == 6 || i == 8 || i == 10)
            r[n++] = '-';
        r[n++] = hexDigits[bytes[k] >> 4];
        r[n++] = hexDigits[bytes[k] & 15];
    }
    return r[].idup;
}

private ClientException unsupported(const ref TypeInfo t, string target) @safe pure
{
    if (t.type == TdsType.udt)
        return new ClientException("Cannot read a " ~ t.name ~ " value as " ~ target ~ ": read its bytes "
                ~ "(getBytes), or convert it in the query (e.g. CAST(x AS nvarchar(max)), x.STAsText())");
    return new ClientException("Cannot read a " ~ t.name ~ " value as " ~ target);
}

/++
The base type and value of a `sql_variant` value: `bytes` holds the base type,
the number of property bytes, the properties (precision and scale, scale, or
collation and maximum length), then the value ([MS-TDS] 2.2.5.5.4).

Throws: `ClientException` if the value is malformed.
+/
void unwrapVariant(const(ubyte)[] bytes, out TypeInfo inner, out const(ubyte)[] data) @safe pure
{
    if (bytes.length < 2 || bytes.length < 2 + bytes[1])
        throw new ClientException("Invalid sql_variant value");
    const props = bytes[2 .. 2 + bytes[1]];
    data = bytes[2 + bytes[1] .. $];
    inner.type = cast(TdsType) bytes[0];
    inner.format = ValueFormat.fixed;
    inner.maxLength = cast(uint) data.length;
    switch (inner.type)
    {
    case TdsType.decimalN:
    case TdsType.numericN:
        if (props.length != 2)
            throw new ClientException("Invalid sql_variant decimal");
        inner.precision = props[0];
        inner.scale = props[1];
        break;
    case TdsType.timeN:
    case TdsType.datetime2N:
    case TdsType.datetimeOffsetN:
        if (props.length != 1 || props[0] > 7)
            throw new ClientException("Invalid sql_variant time");
        inner.scale = props[0];
        break;
    case TdsType.bigVarchar:
    case TdsType.bigChar:
    case TdsType.nvarchar:
    case TdsType.nchar:
        if (props.length != 7)
            throw new ClientException("Invalid sql_variant string");
        inner.collation = Collation.fromBytes(props[0 .. 5]);
        break;
    default:
        break;
    }
}

///
@safe unittest
{
    import std.exception : assertThrown;
    import mssql.types.typeinfo : Collation, ValueFormat;

    const int4 = TypeInfo(TdsType.int4, ValueFormat.fixed, 4);
    const intN = TypeInfo(TdsType.intN, ValueFormat.byteLength, 8);
    const tiny = TypeInfo(TdsType.int1, ValueFormat.fixed, 1);
    assert(integerValue(int4, [0xFE, 0xFF, 0xFF, 0xFF]) == -2);
    assert(integerValue(intN, [0x05, 0, 0, 0, 0, 0, 0, 0x80]) == long.min + 5);
    assert(integerValue(intN, [0xC8]) == 200 && integerValue(tiny, [0xC8]) == 200); // tinyint is unsigned
    assert(textValue(int4, [0x2A, 0, 0, 0]) == "42");

    const nvarchar = TypeInfo(TdsType.nvarchar, ValueFormat.ushortLength, 20);
    assert(textValue(nvarchar, [0x78, 0x00, 0x39, 0x04]) == "xй");

    auto varchar = TypeInfo(TdsType.bigVarchar, ValueFormat.ushortLength, 20);
    varchar.collation = Collation(0x409, 0x0D, 0, 52); // SQL_Latin1_General_CP1_CI_AS
    assert(textValue(varchar, cast(const(ubyte)[]) "plain") == "plain");
    assert(textValue(varchar, [0x63, 0x61, 0x66, 0xE9, 0x80]) == "café€"); // code page 1252
    varchar.collation.flags |= 0x40; // a UTF-8 collation
    assert(textValue(varchar, [0xC3, 0xA9]) == "é");
    varchar.collation = Collation(0x411, 0x0D, 0, 0); // Japanese_CI_AS: code page 932
    assert(textValue(varchar, [0x93, 0xFA, 0x96, 0x7B]) == "日本");
    varchar.collation = Collation(0x439, 0x0D, 2, 0); // Indic_General_100_CI_AS: Unicode only
    assertThrown!ClientException(textValue(varchar, [0xE9]));

    const float8 = TypeInfo(TdsType.floatN, ValueFormat.byteLength, 8);
    assert(floatValue(float8, [0, 0, 0, 0, 0, 0, 0xF8, 0x3F]) == 1.5);
    assert(textValue(float8, [0x9A, 0x99, 0x99, 0x99, 0x99, 0x99, 0xB9, 0x3F]) == "0.1");
    const float4 = TypeInfo(TdsType.floatN, ValueFormat.byteLength, 4);
    assert(textValue(float4, [0xCD, 0xCC, 0xCC, 0x3D]) == "0.1");
    assert(textValue(float8, [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xEF, 0x7F]) == "1.7976931348623157e+308"); // double.max
    assert(textValue(float4, [0xFF, 0xFF, 0x7F, 0x7F]) == "3.4028235e+38"); // float.max
    assertThrown!ClientException(integerValue(nvarchar, [1, 0]));
}

@safe unittest
{
    import mssql.types.typeinfo : ValueFormat;

    // golden bytes from SQL Server 2022
    auto dec = TypeInfo(TdsType.decimalN, ValueFormat.byteLength, 5);
    dec.precision = 9;
    dec.scale = 2;
    const d = decimalValue(dec, [0x00, 0x15, 0xCD, 0x5B, 0x07]); // sign 0: negative
    assert(d.toFixedString() == "-1234567.89" && textValue(dec, [0x00, 0x15, 0xCD, 0x5B, 0x07]) == "-1234567.89");
    assert(integerValue(dec, [0x00, 0x15, 0xCD, 0x5B, 0x07]) == -1_234_567); // truncated
    dec.precision = 38;
    dec.scale = 0;
    const ubyte[] max38 = [
        0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0x3F, 0x22, 0x8A, 0x09, 0x7A, 0xC4, 0x86, 0x5A, 0xA8, 0x4C, 0x3B,
        0x4B
    ];
    assert(textValue(dec, max38) == "99999999999999999999999999999999999999");
    dec.scale = 3;
    assert(textValue(dec, [0x01, 0xDC, 0x05, 0, 0]) == "1.500"); // all scale digits

    const money = TypeInfo(TdsType.moneyN, ValueFormat.byteLength, 8);
    const ubyte[] minMoney = [0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x00, 0x00]; // high half first
    assert(textValue(money, minMoney) == "-922337203685477.5808");
    assert(decimalValue(money, [0, 0, 0, 0, 0x4E, 0x61, 0xBC, 0x00]).toString() == "1234.5678");
    const smallMoney = TypeInfo(TdsType.moneyN, ValueFormat.byteLength, 4);
    assert(textValue(smallMoney, [0x00, 0x00, 0x00, 0x80]) == "-214748.3648");

    const guid = TypeInfo(TdsType.guid, ValueFormat.byteLength, 16);
    const ubyte[] g = [
        0xFF, 0x19, 0x96, 0x6F, 0x86, 0x8B, 0x11, 0xD0, 0xB4, 0x2D, 0x00, 0xC0, 0x4F, 0xC9, 0x64, 0xFF
    ];
    assert(textValue(guid, g) == "6F9619FF-8B86-D011-B42D-00C04FC964FF");
    assert(uuidValue(guid, g) == UUID("6f9619ff-8b86-d011-b42d-00c04fc964ff"));

    const varbinary = TypeInfo(TdsType.bigVarbinary, ValueFormat.ushortLength, 4);
    assert(textValue(varbinary, [0x01, 0xAB]) == "0x01AB" && textValue(varbinary, []) == "0x");
}

unittest  // Variant.get is @system
{
    import std.datetime.date : Date;
    import mssql.types.typeinfo : ValueFormat;

    // natural D types
    const tiny = TypeInfo(TdsType.intN, ValueFormat.byteLength, 1);
    assert(variantValue(tiny, [200]).get!ubyte == 200);
    const bit = TypeInfo(TdsType.bitN, ValueFormat.byteLength, 1);
    assert(variantValue(bit, [1]).get!bool);
    const float4 = TypeInfo(TdsType.floatN, ValueFormat.byteLength, 4);
    assert(variantValue(float4, [0, 0, 0xC0, 0x3F]).get!float == 1.5f);
    const money = TypeInfo(TdsType.moneyN, ValueFormat.byteLength, 4);
    assert(variantValue(money, [0x10, 0x27, 0, 0]).get!Decimal.toString() == "1");
    const date = TypeInfo(TdsType.dateN, ValueFormat.byteLength, 3);
    assert(variantValue(date, [0x63, 0x46, 0x0B]).get!Date == Date(2024, 1, 31));
    auto varchar = TypeInfo(TdsType.bigVarchar, ValueFormat.ushortLength, 10);
    assert(variantValue(varchar, cast(const(ubyte)[]) "abc").get!string == "abc");
}

// The 64-bit paths of getLong/getDouble agree with the Decimal ones
@safe unittest
{
    import std.exception : assertThrown;
    import std.math : signbit;
    import std.random : Mt19937_64, uniform;
    import dbwire.io.buffer : toLittleEndian;

    auto rng = Mt19937_64(42);
    foreach (round; 0 .. 20_000)
    {
        const ulong m = round % 3 == 0 ? uniform(0UL, 1UL << 53, rng) : round % 3 == 1 ? uniform(0UL, ulong.max, rng)
            : uniform(0UL, 1_000_000, rng);
        const ubyte scale = cast(ubyte) uniform(0, 39, rng);
        auto t = TypeInfo(TdsType.decimalN, ValueFormat.byteLength, 17);
        t.scale = scale;
        ubyte[17] bytes;
        bytes[0] = round & 1;
        bytes[1 .. 9] = toLittleEndian(m);
        const d = decimalValue(t, bytes[]);
        assert(floatValue(t, bytes[]) == d.toDouble());
        long whole;
        bool fits = true;
        try
            whole = d.toLong();
        catch (Exception)
            fits = false;
        if (fits)
            assert(integerValue(t, bytes[]) == whole);
        else
            assertThrown!ClientException(integerValue(t, bytes[]));
        // smallmoney and money
        const long v = cast(long) m;
        const mt = TypeInfo(TdsType.moneyN, ValueFormat.byteLength, 8);
        ubyte[8] mb;
        mb[0 .. 4] = toLittleEndian(cast(int)(v >> 32));
        mb[4 .. 8] = toLittleEndian(cast(uint) v);
        const md = decimalValue(mt, mb[]);
        assert(floatValue(mt, mb[]) == md.toDouble() && integerValue(mt, mb[]) == md.toLong());
    }
    auto z = TypeInfo(TdsType.decimalN, ValueFormat.byteLength, 5);
    const ubyte[5] negativeZero = [0, 0, 0, 0, 0];
    assert(floatValue(z, negativeZero[]) == 0 && !floatValue(z, negativeZero[]).signbit);
}

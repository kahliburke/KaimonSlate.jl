# Values between people's workers travel as plain data (plaindata.jl): what it carries comes back as
# it was, with its types; anything else is refused when written, and bytes that are not plain data
# are refused when read, before anything is built from them.
using ReTest
import Dates
include(joinpath(@__DIR__, "..", "src", "plaindata.jl"))
using .PlainData: encode, decode

struct Point
    x::Int
end

@testset "plain data comes back as it was, with its types" begin
    vals = Any[1, Int8(-3), UInt64(7), 2.5, Float32(1.5), 1 + 2im, 1.5 + 2im, 3//4, true, 'é', "reef", :site, nothing, missing,
               [3.2, 4.8, 6.1], ["North", "Bay"], [1 2; 3 4], Union{Missing,Float64}[1.0, missing], [[1.0], [2.0, 3.0]],
               Any[1, "a", :b], Int[], (mean = 4.46, machine = "ada-laptop"), (1, "x"), "x" => 3,
               Dict("North" => 41, "Bay" => 57), Set([1, 2]), Dates.Date(2026, 12, 3), Dates.DateTime(2026, 12, 3, 9, 30)]
    for v in vals
        w = decode(encode(v))
        @test isequal(w, v)
        @test typeof(w) == typeof(v)
    end
    @test decode(encode(1:5)) == 1:5 && decode(encode(1:2:9)) == 1:2:9
    @test decode(encode(range(0, 1; length = 5))) ≈ range(0, 1; length = 5)
    @test decode(encode(BitVector([1, 0, 1]))) == [true, false, true]
    big = rand(300_000)
    @test decode(encode(big)) == big
end

@testset "a value that is not plain data is refused, saying its type" begin
    for v in (Point(1), x -> x, sum, Ref(1), stdout, Point)
        e = try encode(v); nothing catch e; e end
        @test e isa PlainData.Unsupported
        @test occursin("do not travel between people's workers", sprint(showerror, e))
    end
    @test_throws PlainData.Unsupported encode([Point(1)])
    @test_throws PlainData.Unsupported encode((a = Point(1),))
end

@testset "bytes that are not plain data are refused before anything is built" begin
    good = encode([1.0, 2.0])
    @test_throws PlainData.Bad decode(UInt8[])
    @test_throws PlainData.Bad decode(rand(UInt8, 64))
    @test_throws PlainData.Bad decode(vcat(good, 0x00))                       # bytes after the value
    # An array claiming more elements than the bytes hold.
    huge = vcat(Vector{UInt8}("SLPD1"), 0x06, 0x01, 0x0e, 0x01, reinterpret(UInt8, [Int64(2)^40]))
    @test_throws PlainData.Bad decode(huge)
    # An element type not on the list.
    @test_throws PlainData.Bad decode(vcat(Vector{UInt8}("SLPD1"), 0x06, 0xff))
    # A value nested past the limit.
    deep = vcat(Vector{UInt8}("SLPD1"), repeat([0x07, reinterpret(UInt8, [Int64(1)])...], 100), 0x01)
    @test_throws PlainData.Bad decode(deep)
    # A container whose elements are not its element type.
    lie = vcat(Vector{UInt8}("SLPD1"), 0x06, 0x02, 0x01, reinterpret(UInt8, [Int64(1)]), 0x03, 0x01, 0x01)
    @test_throws PlainData.Bad decode(lie)
end

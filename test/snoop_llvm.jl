using Test

using SnoopCompileCore, SnoopCompile

@testset "@snoop_llvm" begin

    @snoop_llvm "func_names.csv" "llvm_timings.yaml" begin
        @eval module M
            i(x) = x+5
            h(a::Array) = i(a[1]::Integer) + 2
            g(y::Integer) = h(Any[y])
        end;
        @eval M.g(3)
    end;

    times, info = SnoopCompile.read_snoop_llvm("func_names.csv", "llvm_timings.yaml")

    @test sum(length ∘ last, times) == 3  # i(), h(), g(), which may be optimized together
    @test length(info) == 3  # i(), h(), g()

    # Methods of one function that are compiled separately
    @snoop_llvm "func_names.csv" "llvm_timings.yaml" begin
        @eval module M
            f(x) = x+5
            f(x::Float64, y) = sin(x)*y
        end;
        @eval M.f(3)
        @eval M.f(3.0, 2)
    end;

    times, info = SnoopCompile.read_snoop_llvm("func_names.csv", "llvm_timings.yaml")

    @test allunique(reduce(vcat, last.(times)))
    @test length(info) == 2

    rm("func_names.csv")
    rm("llvm_timings.yaml")
end

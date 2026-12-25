using SnoopCompileCore, SnoopCompile, InteractiveUtils, MethodAnalysis, Pkg, Test
import PrettyTables # so that the report_invalidations.jl file is loaded

module SnooprTests
f(x::Int)  = 1
f(x::Bool) = 2
applyf(container) = f(container[1])
callapplyf(container) = applyf(container)

# "multi-caller". Mimics invalidations triggered by defining ==(::SomeType, ::Any)
mc(x, y) = false
mc(x::Int, y::Int) = x === y
mc(x::Symbol, y::Symbol) = x === y
function mcc(container, y)
    x = container[1]
    return mc(x, y)
end
function mcc(container, y, extra)
    x = container[1]
    return mc(x, y) + extra
end
mccc1(container, y) = mcc(container, y)
mccc2(container, y) = mcc(container, y, 10)

struct MyInt <: Integer
    x::Int
end

# Target of a manually-registered `UnionAll` method-table backedge
uacallee(::Int) = 1
uacaller(x) = uacallee(x)

end

# For recursive filtermod
module Inner
    op(a, b) = a + b
end
module Outer
    using ..Inner
    function runop(list)
        acc = 0
        for item in list
            acc = Inner.op(acc, item)
        end
        return acc
    end
end


@testset "@snoop_invalidations" begin
    prefix = "$(@__MODULE__).SnooprTests."

    c = Any[1]
    @test SnooprTests.callapplyf(c) == 1
    mi1 = methodinstance(SnooprTests.applyf, (Vector{Any},))
    mi2 = methodinstance(SnooprTests.callapplyf, (Vector{Any},))

    @test length(uinvalidated([mi1])) == 1  # issue #327
    @test length(uinvalidated([mi1, "verify_methods", mi2])) == 1
    @test length(uinvalidated([mi1, "invalidate_mt_cache"])) == 0

    invs = @snoop_invalidations SnooprTests.f(::AbstractFloat) = 3
    umis = uinvalidated(invs)
    @test !isempty(umis)
    trees = invalidation_trees(invs)

    methinvs = only(trees)
    m = which(SnooprTests.f, (AbstractFloat,))
    @test methinvs.method == m
    @test methinvs.reason === :inserting
    sig, root = only(methinvs.mt_backedges)
    @test sig === Tuple{typeof(SnooprTests.f), Any}
    @test root.mi == mi1
    @test SnoopCompile.getroot(root) === root
    @test root.depth == 0
    child = only(root.children)
    @test child.mi == mi2
    @test SnoopCompile.getroot(child) === root
    @test child.depth == 1
    @test isempty(child.children)
    @test isempty(methinvs.backedges)

    io = IOBuffer()
    print(io, methinvs)
    str = String(take!(io))
    @test startswith(str, "inserting f(::AbstractFloat)")
    @test occursin("mt_backedges: 1: signature", str)
    @test occursin("triggered MethodInstance for $(prefix)applyf(::$(Vector{Any})) (1 children)", str)

    cf = Any[1.0f0]
    @test SnooprTests.callapplyf(cf) == 3
    mi1 = methodinstance(SnooprTests.applyf, (Vector{Any},))
    mi2 = methodinstance(SnooprTests.callapplyf, (Vector{Any},))
    @test [ci.def for ci in mi1.backedges] == [mi2]
    mi3 = methodinstance(SnooprTests.f, (AbstractFloat,))
    invs = @snoop_invalidations SnooprTests.f(::Float32) = 4
    trees = invalidation_trees(invs)

    methinvs = only(trees)
    m = which(SnooprTests.f, (Float32,))
    # These next are identical to the above
    @test methinvs.method == m
    @test methinvs.reason === :inserting
    have_backedges = !isempty(methinvs.backedges)
    if have_backedges
        root = only(methinvs.backedges)
        @test root.mi == mi3
        @test SnoopCompile.getroot(root) === root
        @test root.depth == 0
        child = only(root.children)
        @test child.mi == mi1
        @test SnoopCompile.getroot(child) === root
        @test child.depth == 1
    end
    if isempty(methinvs.backedges) || isempty(child.children)
        # the mt_backedges got invalidated first
        sig, root = only(methinvs.mt_backedges)
        @test sig === Tuple{typeof(Main.SnooprTests.f), Any}
        @test root.mi == mi1
        cchild = only(root.children)
        targetdepth = 1
    else
        cchild = only(child.children)
        targetdepth = 2
    end
    @test cchild.mi == mi2
    @test SnoopCompile.getroot(cchild) === root
    @test cchild.depth == targetdepth
    @test isempty(cchild.children)

    @test  any(nd->nd.mi == mi1, root)
    @test !any(nd->nd.mi == mi3, child)

    print(io, methinvs)
    str = String(take!(io))
    @test startswith(str, "inserting f(::Float32)")
    if !isempty(methinvs.backedges)
        @test occursin("backedges: 1: superseding f(::AbstractFloat)", str)
        @test occursin("with MethodInstance for $(prefix)f(::AbstractFloat) ($targetdepth children)", str)
    else
        @test occursin("signature Tuple{typeof($(prefix)f), Any} triggered", str)
        @test occursin("for $(prefix)applyf(::Vector{Any}) ($targetdepth children)", str)
    end

    show(io, root; minchildren=1)
    str = String(take!(io))
    lines = split(chomp(str), '\n')
    @test length(lines) == 1+targetdepth
    if targetdepth == 2
        @test lines[1] == "MethodInstance for $(prefix)f(::AbstractFloat) (2 children)"
        @test lines[2] == " MethodInstance for $(prefix)applyf(::$(Vector{Any})) (1 children)"
    else
        @test lines[1] == "MethodInstance for $(prefix)applyf(::$(Vector{Any})) (1 children)"
    end
    show(io, root; minchildren=2)
    str = String(take!(io))
    lines = split(chomp(str), '\n')
    @test length(lines) == 2
    @test lines[1] == (targetdepth == 2 ? "MethodInstance for $(prefix)f(::AbstractFloat) (2 children)" :
                                          "MethodInstance for $(prefix)applyf(::$(Vector{Any})) (1 children)")
    @test lines[2] == "⋮"

    if have_backedges
        ftrees = filtermod(@__MODULE__, trees)
        ftree = only(ftrees)
        @test ftree.backedges == methinvs.backedges
        @test isempty(ftree.mt_backedges)
    else
        ftrees = filtermod(SnooprTests, trees)
        @test ftrees == trees
    end

    cai = Any[1]
    cas = Any[:sym]
    @test SnooprTests.mccc1(cai, 1)
    @test !SnooprTests.mccc1(cai, 2)
    @test !SnooprTests.mccc1(cas, 1)
    @test SnooprTests.mccc2(cai, 1) == 11
    @test SnooprTests.mccc2(cai, 2) == 10
    @test SnooprTests.mccc2(cas, 1) == 10
    trees = invalidation_trees(@snoop_invalidations SnooprTests.mc(x::AbstractFloat, y::Int) = x == y)
    root = only(trees).backedges[1]
    @test count(child -> child.mi.def.name === :mcc, root.children) == 2  # `mccc2` may also be a direct child
    m = which(SnooprTests.mccc1, (Any, Any))
    ft = findcaller(m, trees)
    fnode = only(ft.backedges)
    while !isempty(fnode.children)
        fnode = only(fnode.children)
    end
    @test fnode.mi.def === m

    # Method deletion
    m = which(SnooprTests.f, (Bool,))
    invs = @snoop_invalidations Base.delete_method(m)
    trees = invalidation_trees(invs)
    tree = only(trees)
    @test tree.reason === :deleting
    @test tree.method == m

    # Method overwriting
    invs = @snoop_invalidations begin
        @eval Module() begin
            Base.@irrational twoπ 6.2831853071795864769 2*big(π)
            Base.@irrational twoπ 6.2831853071795864769 2*big(π)
        end
    end
    # Tabulate invalidations:
    io = IOBuffer()
    SnoopCompile.report_invalidations(io;
        invalidations = invs,
    )
    str = String(take!(io))
    @test occursin("Invalidations %", str)

    trees = invalidation_trees(invs)
    @test length(trees) >= 3
    str = sprint(show, trees)
    @test occursin(r"deleting Float64\(::Irrational{:twoπ}\).*invalidated:\n.*with MethodInstance for Float64\(::Irrational{:twoπ}\)", str)
    @test occursin(r"deleting Float32\(::Irrational{:twoπ}\).*invalidated:\n.*with MethodInstance for Float32\(::Irrational{:twoπ}\)", str)
    @test occursin(r"deleting BigFloat\(::Irrational{:twoπ}; precision\).*invalidated:\n.*backedges: 1: .*with MethodInstance for BigFloat\(::Irrational{:twoπ}\) \(1 children\)", str)

    # Exclusion of Core.Compiler methods
    invs = @snoop_invalidations (::Type{T})(x::SnooprTests.MyInt) where T<:Integer = T(x.x)
    umis1 = uinvalidated(invs)
    umis2 = uinvalidated(invs; exclude_corecompiler=false)

    # recursive filtermod
    list = Union{Int,String}[1,2]
    Outer.runop(list)
    invs = @snoop_invalidations Inner.op(a, b::String) = a + length(b)
    trees = invalidation_trees(invs)
    @test length(trees) == 1
    @test length(filtermod(Inner, trees)) == 1
    @test isempty(filtermod(Outer, trees))
    @test length(filtermod(Outer, trees; recursive=true)) == 1
end

@testset "UnionAll mt_backedge signatures" begin
    # issue #458: packages (e.g. Enzyme) register method-table backedges for signatures
    # with free typevars, so the invalidated signature can be a `UnionAll`.
    SnooprTests.uacaller(1)
    m = only(methods(SnooprTests.uacaller))
    ci = only(SnoopCompile.specializations(m)).cache
    sig = Tuple{typeof(SnooprTests.uacallee), <:Real}
    @test isa(sig, UnionAll)
    ccall(:jl_method_table_add_backedge, Cvoid, (Any, Any), sig, ci)

    invs = @snoop_invalidations (@eval SnooprTests uacallee(::Float64) = 2)
    trees = invalidation_trees(invs)
    tree = only(trees)
    invsig, root = only(tree.mt_backedges)
    @test invsig === sig
    @test root.mi.def === m
    @test occursin("mt_backedges: 1: signature Tuple{typeof(", sprint(show, tree))
end

@testset "Edge invalidations" begin
    cproj = Base.active_project()
    olddir = pwd()
    cd(joinpath(@__DIR__, "testmodules", "Invalidation"))
    Pkg.activate(pwd())
    Pkg.instantiate()
    Pkg.precompile()
    ref1, ref2 = Ref{Int}(0), Ref{Any}()
    invalidations = @snoop_invalidations begin
        using PkgC
        @eval PkgC begin
            const someconst = 10
            struct MyType
                x::Int8
            end
        end
        @eval begin
            PkgC.nbits(::UInt8) = 8
            PkgC.nbits(::UInt16) = 16
            Base.delete_method(which(PkgC.nbits, (Integer,)))
        end
        using PkgD
        ref1[] = PkgD.uses_someconst(1)
        ref2[] = PkgD.calls_mytype(1)
    end
    trees = invalidation_trees(invalidations)

    # Method deletion
    mtrees = filter(tree -> tree.reason === :deleting, trees)
    tree = only(mtrees)
    @test isempty(tree.backedges)
    sig, root = only(tree.mt_backedges)
    @test sig.parameters[1] === typeof(PkgC.nbits)
    @test sig.parameters[2] === Integer
    @test root.mi == only(SnoopCompile.specializations(only(methods(PkgD.call_nbits_integer))))

    btrees = filter(tree -> isa(tree.method, Core.Binding), trees)
    if VERSION < v"1.14-"   # later versions don't invalidate callers of a name that is still undefined
        tree = only(filter(tree -> tree.method.globalref.name == :undefined_function, btrees))
        @test length(tree.mt_backedges) == 1
    end
    # Before Julia 1.14 the root is `getproperty(::Module, ::Symbol)`, and its child uses the binding
    binding_user(root) = VERSION < v"1.14-" ? only(root.children) : root
    tree = only(filter(tree -> tree.method.globalref.name == :someconst, btrees))
    _, root = only(tree.mt_backedges)
    node = binding_user(root)
    @test node.mi.def == only(methods(PkgD.uses_someconst))
    tree = only(filter(tree -> tree.method.globalref.name == :MyType, btrees))
    _, root = only(tree.mt_backedges)
    node = binding_user(root)
    @test node.mi.def == only(methods(PkgD.calls_mytype))

    # Bindings have no file/line, and are reported by their qualified name
    io = IOBuffer()
    SnoopCompile.report_invalidations(io; invalidations, n_rows=0)
    str = String(take!(io))
    @test occursin("PkgC.someconst", str)
    @test occursin("PkgC.MyType", str)
    @test occursin("nbits", str)

    # Cached code that fails edge validation belongs to the package that was being loaded
    pinv = only(filter(p -> p.pkg === PkgD, invalidations_by_package(invalidations)))
    @test any(t -> any(tree -> tree.reason === :deleting, t.trees), pinv.triggers)
    str = sprint(show, pinv)
    @test occursin("rebinding", str) && occursin("PkgC.someconst", str)
    @test occursin("affecting calls to", str) && occursin("PkgC.nbits", str)

    cd(olddir)
    Pkg.activate(cproj)
end

@testset "Merging mt_backedges" begin
    # issue #364: when two invalidation trees share a signature and root
    # MethodInstance, the merged tree must retain the callers of both.
    c = Any[1]
    SnooprTests.callapplyf(c)
    SnooprTests.mccc1(c, 1)
    root = methodinstance(SnooprTests.applyf, (Vector{Any},))
    childa = methodinstance(SnooprTests.callapplyf, (Vector{Any},))
    childb = methodinstance(SnooprTests.mccc1, (Vector{Any}, Int))
    sig = Tuple{typeof(SnooprTests.f), Any}
    function mt_backedge(childmi)
        rootnode = SnoopCompile.InstanceNode(root, 0)
        SnoopCompile.InstanceNode(childmi, rootnode)
        return SnoopCompile.BackedgeMT[sig => rootnode]
    end
    list = mt_backedge(childa)
    SnoopCompile.join_invalidations!(list, mt_backedge(childb))
    _, merged = only(list)
    @test Set(child.mi for child in merged.children) == Set((childa, childb))
end

@testset "Unknown-tree attribution via logmeths cross-reference" begin
    # When a package is loaded and its precompiled CIs are already C-level invalid
    # (max_world=0), verify_method returns early without emitting an
    # insert_backedges_callee logedge. The callee CI only appears as the `cause`
    # argument of a verify_methods logedge. SnoopCompile must cross-reference the
    # :unknown etree roots against the mtrees so that transitive callers are
    # attributed to the correct inserting method rather than "unknown nothing".
    cproj = Base.active_project()
    olddir = pwd()
    cd(joinpath(@__DIR__, "testmodules", "Invalidation"))
    Pkg.activate(pwd())
    Pkg.instantiate()
    Pkg.precompile()
    invs = @snoop_invalidations begin
        using PkgE
        @eval PkgE callee(x::Int) = 1
        using PkgF
    end
    trees = invalidation_trees(invs)

    # The consolidated trees should contain exactly one inserting tree (for callee(::Int))
    # and no :unknown trees.
    unknown_trees = filter(t -> t.reason === :unknown, trees)
    inserting_trees = filter(t -> t.reason === :inserting, trees)
    @test isempty(unknown_trees)
    @test length(inserting_trees) == 1

    callee_tree = only(inserting_trees)
    @test callee_tree.method == which(PkgE.callee, (Int,))

    # transitive_caller (from PkgF) must appear somewhere in the inserting tree
    function any_mi_match(nodes, pred)
        for node in nodes
            pred(node.mi) && return true
            any_mi_match(node.children, pred) && return true
        end
        return false
    end
    transitive_mi = only(SnoopCompile.specializations(which(PkgF.transitive_caller, (Int,))))
    @test any_mi_match(callee_tree.backedges, mi -> mi === transitive_mi)

    # `PkgF`'s cached caller is assigned to `PkgF`, with the method in `PkgE` as the trigger
    pinvs = invalidations_by_package(invs)
    @test [p.pkg for p in pinvs] == [PkgE, PkgF]
    for p in pinvs
        @test p.count == length(only(p.triggers).mis) == 1
        @test only(only(p.triggers).trees).method === callee_tree.method
    end
    @test occursin(r"PkgF: 1 invalidation from 1 trigger:\n   1  inserting callee\(x::Int\d*\) .* superseding callee\(x::Integer\)", sprint(show, last(pinvs)))

    cd(olddir)
    Pkg.activate(cproj)
end

# This needs to come after "Edge invalidations", as redefining `throw_boundserror` invalidates a lot of stuff
@testset "throw_boundserror" begin
    # #268
    invs = @snoop_invalidations begin
        @eval Module() begin
            @noinline Base.throw_boundserror(A, I) = throw(BoundsError(A, I))
        end
    end
    trees = invalidation_trees(invs)
    lines = split(sprint(show, trees), '\n')
    idx = findfirst(str -> occursin("mt_disable", str), lines)
    if idx !== nothing
        @test occursin("throw_boundserror", lines[idx])
        @test occursin(r"\+\d+ more", lines[idx+1])
    end
end

export invalidations_by_package

const PackageTrigger = @NamedTuple{trees::Vector{MethodInvalidations}, root::Any, mis::Set{MethodInstance}}

struct PackageInvalidations
    pkg::Union{Module,Nothing}        # `nothing` if it could not be identified
    count::Int                        # number of distinct `MethodInstance`s invalidated
    triggers::Vector{PackageTrigger}  # most invalidations first; triggers with identical `mis` are merged
end

"""
    pkginvs = invalidations_by_package(invs)

Group the invalidations in `invs`, captured by [`SnoopCompileCore.@snoop_invalidations`](@ref),
by the package whose loading caused them, in load order.

An invalidation is assigned to a package if the package
- defines the method that invalidated code that was already loaded, or
- owns the cached code that was found to be invalid when the package was loaded. The trigger may then
  be a method from a package that was loaded earlier.

Each entry lists its triggers, along with the superseded method or the call signature that accounts
for the most invalidations. Only the top 5 triggers are displayed; `print` an entry to see them all.
`count` is the number of distinct `MethodInstance`s invalidated, `triggers[i].mis` are the ones due to
that trigger, and `triggers[i].trees` are the corresponding entries of [`invalidation_trees`](@ref), which
may include invalidations assigned to other packages. Methods that invalidated exactly the same
`MethodInstance`s are listed as a single trigger.

Combine with `@time_imports` to also see how long each package takes to load.

# Example

```julia
julia> using SnoopCompileCore

julia> invs = @snoop_invalidations @time_imports using Plots;

julia> using SnoopCompile

julia> invalidations_by_package(invs)
```
"""
function invalidations_by_package(invs::InvalidationLists)
    pkgs = Base.loaded_modules_array()
    order = Dict{Any,Int}(pkg => i for (i, pkg) in enumerate(pkgs))
    pkg_by_id = Dict{Any,Module}(Base.module_build_id(pkg) => pkg for pkg in pkgs)
    owner(x) = get(pkg_by_id, Base.object_build_id(x), nothing)

    # The packages that each `MethodInstance` was assigned to by the edge log
    edgepkgs = Dict{MethodInstance,Set{Module}}()
    for (i, tag) in enumerate(invs.logedges)
        isa(tag, String) || continue
        ci = invs.logedges[tag == "verify_methods" ? i-1 : i+1]::CodeInstance
        pkg = owner(ci)
        pkg === nothing || push!(get!(Set{Module}, edgepkgs, methodinstance(ci)), pkg)
    end
    # The `MethodInstance`s invalidated by a method definition or deletion
    methmis = Set{MethodInstance}()
    for i in 1:length(invs.logmeths)-1
        mi = invs.logmeths[i]
        isa(mi, MethodInstance) && isa(invs.logmeths[i+1], Int32) && push!(methmis, mi)
    end

    invalidated = Dict{Any,Set{MethodInstance}}()
    triggers = Dict{Any,Vector{PackageTrigger}}()
    for tree in invalidation_trees(invs)
        treepkg = trigger_package(owner, tree.method)
        treemis = Dict{Any,Set{MethodInstance}}()        # package => all its invalidations
        rootcounts = Dict{Any,Vector{Pair{Any,Int}}}()   # package => [root => number of invalidations]
        function record!(root, nodes)
            rootmis = Dict{Any,Set{MethodInstance}}()
            for node in nodes
                isdummy(node) && continue
                mi = node.mi
                frompkgs = Set{Any}(get(edgepkgs, mi, ()))
                (mi in methmis || isempty(frompkgs)) && push!(frompkgs, treepkg)
                for pkg in frompkgs
                    push!(get!(Set{MethodInstance}, rootmis, pkg), mi)
                end
            end
            for (pkg, mis) in rootmis
                union!(get!(Set{MethodInstance}, treemis, pkg), mis)
                push!(get!(Vector{Pair{Any,Int}}, rootcounts, pkg), root => length(mis))
            end
        end
        for (edge, node) in tree.mt_backedges
            record!(edge, AbstractTrees.PreOrderDFS(node))
        end
        for node in tree.backedges
            # `node` itself is the superseded callee
            record!(node.mi, Iterators.drop(AbstractTrees.PreOrderDFS(node), 1))
        end
        for (pkg, mis) in treemis
            union!(get!(Set{MethodInstance}, invalidated, pkg), mis)
            root = first(argmax(last, rootcounts[pkg]))
            pkgtriggers = get!(Vector{PackageTrigger}, triggers, pkg)
            i = findfirst(t -> t.mis == mis, pkgtriggers)
            if i === nothing
                push!(pkgtriggers, (; trees=[tree], root, mis))
            else
                push!(pkgtriggers[i].trees, tree)
            end
        end
    end
    pkginvs = [PackageInvalidations(pkg, length(mis), sort!(triggers[pkg]; by=t->length(t.mis), rev=true))
               for (pkg, mis) in invalidated]
    return sort!(pkginvs; by=p->get(order, p.pkg, typemax(Int)))
end

trigger_package(owner, m::Method) = something(owner(m), Base.moduleroot(m.module))
trigger_package(owner, b::Binding) = Base.moduleroot(b.globalref.mod)
trigger_package(owner, ::Nothing) = nothing

function Base.show(io::IO, p::PackageInvalidations)
    plural(n, str) = string(n, " ", str, n == 1 ? "" : "s")
    ntriggers = length(p.triggers)
    nshow = get(io, :limit, false)::Bool ? min(5, ntriggers) : ntriggers
    printstyled(io, p.pkg === nothing ? "unknown package" : nameof(p.pkg); bold=true)
    print(io, ": ", plural(p.count, "invalidation"), " from ", plural(ntriggers, "trigger"))
    nshow < ntriggers && print(io, ", top ", nshow)
    println(io, ":")
    width = ndigits(length(first(p.triggers).mis))
    for (; trees, root, mis) in Iterators.take(p.triggers, nshow)
        tree = first(trees)
        print(io, "   ", lpad(length(mis), width), "  ", tree.reason)
        if isa(tree.method, Method)
            print(io, " ")
            printstyled(io, tree.method; color=:light_magenta)
        elseif isa(tree.method, Binding)
            print(io, " ")
            printstyled(io, tree.method.globalref; color=:light_magenta)
        end
        length(trees) > 1 && print(io, " (and ", length(trees) - 1, " more)")
        if isa(root, MethodInstance) && tree.reason === :inserting
            print(io, " superseding ")
            printstyled(io, root.def; color=:light_cyan)
        elseif isa(root, Type)
            print(io, " affecting calls to ")
            printstyled(io, sprint((io, sig) -> Base.show_tuple_as_call(io, Symbol(""), sig; qualified=true), root); color=:light_cyan)
        end
        println(io)
    end
end

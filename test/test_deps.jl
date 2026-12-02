# Reactivity tests: binding inference, dependency graph, staleness, pruned eval.
# Needs ExpressionExplorer:
#   julia --startup-file=no --project=/tmp/report-devenv test/report/test_deps.jl
using ReTest
using Random

include(joinpath(@__DIR__, "..", "src", "engine.jl")); using .ReportEngine

findcell(r, id) = r.cells[findfirst(c -> c.id == id, r.cells)]

# Mock kernel for the durable using-export cache test: counts import round-trips and serves a
# fixed fake registry package (top-level — structs can't live inside a @testset).
mutable struct CountingKernel <: ReportEngine.Kernel
    evals::Int
end
ReportEngine.prepare!(::CountingKernel, r::ReportEngine.Report) = ReportEngine.report_module(r)
ReportEngine.project_deps(::CountingKernel, ::ReportEngine.Report) =
    [Dict{String,Any}("name" => "FakeExpPkg", "version" => "1.2.3", "source" => "registry")]
ReportEngine.eval_capture(k::CountingKernel, r::ReportEngine.Report, ::AbstractString, ::AbstractString = "string") =
    (k.evals += 1; ReportEngine._eval_capture(ReportEngine.report_module(r), "1"))
ReportEngine.module_help(::CountingKernel, ::ReportEngine.Report, ::AbstractString) =
    Dict{String,Any}("kind" => "module",
                     "exports" => Any[Dict{String,Any}("name" => "fk_fun", "kind" => "function")])

@testset "ReportEngine deps" begin

    @testset "an edit keeps what an unchanged cell declared about itself" begin
        r = parse_report("#%% code id=host\nh = 1\n#%% code id=other\no = 2\n")
        build_dependencies!(r)
        push!(r.byid["host"].flags, :volatile_declared, :everywhere_declared)
        update_source!(r, "#%% code id=host\nh = 1\n#%% code id=other\no = 3\n")   # someone else edited
        @test :volatile_declared in r.byid["host"].flags && :everywhere_declared in r.byid["host"].flags
        update_source!(r, "#%% code id=host\nh = 2\n#%% code id=other\no = 3\n")   # its own source changed
        @test !(:volatile_declared in r.byid["host"].flags)
    end
    @testset "binding inference: reads / writes" begin
        c = Cell("c", CODE, "y = x + 1"); infer_bindings!(c)
        @test :y in c.writes
        @test :x in c.reads

        c = Cell("c", CODE, "function f(a); a + b; end"); infer_bindings!(c)
        @test :f in c.writes                 # funcdef name is a write
        @test :b in c.reads

        c = Cell("c", CODE, "const K = 10"); infer_bindings!(c)
        @test :K in c.writes
    end

    @testset "_cell_effect: one classifier for transfer/cache policy (region ↔ memo can't drift)" begin
        ce = ReportEngine._cell_effect
        E = ReportEngine
        @test ce(Cell("p", CODE, "y = f(x)")) == E.PURE                    # plain compute → transfer/cache
        pu = Cell("u", CODE, "using LinearAlgebra"); infer_bindings!(pu)
        @test ce(pu) == E.EVERYWHERE                                         # pure `using` → re-run everywhere
        scaf = Cell("s", CODE, "x = 1"); push!(scaf.flags, :import_scaffold)
        @test ce(scaf) == E.EVERYWHERE                                       # import scaffold → everywhere
        thm = Cell("t", CODE, "set_theme!(theme_dark())"); push!(thm.writes, E._THEME_SENTINEL)
        @test ce(thm) == E.EVERYWHERE                                        # theme setter → everywhere (the regression)
        res = Cell("r", CODE, "db = DuckDB.DB(p)"); push!(res.flags, :resource)
        @test ce(res) == E.RESOURCE                                        # handle → replay at read
        vol = Cell("v", CODE, "t = rand()"); push!(vol.flags, :volatile)
        @test ce(vol) == E.VOLATILE                                        # non-deterministic → transfer, not cache
        # an explicit tag WINS over an inferred per-side/pure shape
        rt = Cell("rt", CODE, "set_theme!(x)"); push!(rt.flags, :resource); push!(rt.writes, E._THEME_SENTINEL)
        @test ce(rt) == E.RESOURCE
        # the AUTHOR tag and the RUNTIME declaration are distinct flags, and each reaches EVERYWHERE
        # on its own — a cell with neither an import nor a recognisable shape.
        tag = Cell("tg", CODE, "register_op!(:foo)"); push!(tag.flags, :everywhere)
        @test ce(tag) == E.EVERYWHERE
        dec = Cell("dc", CODE, "register_op!(:foo)"); push!(dec.flags, :everywhere_declared)
        @test ce(dec) == E.EVERYWHERE
        # Same two-flag shape for VOLATILE. The runtime one is what a cell asking a host whether it
        # is signed in earns: its answer belongs to the session, so a cached one contradicts the
        # padlock the moment anyone signs in or out.
        vdec = Cell("vd", CODE, "ok = Sweep.connected(host)"); push!(vdec.flags, :volatile_declared)
        @test ce(vdec) == E.VOLATILE
        @test !ReportEngine._memoizable(vdec)
        vrep = ReportEngine.Report("vr", "vr"); push!(vrep.cells, vdec); build_dependencies!(vrep)
        @test ReportEngine._memo_status(vrep, vdec) ==
              ("uncacheable", "reads live state (e.g. whether a host is signed in) — a cached answer would be stale")
        @test ReportEngine._memo_key(vrep, vdec) == ""      # no key ⇒ nothing to store, nothing to restore
        # …and nor does a cell reading it, which would restore a result computed from a stale answer.
        rd = Cell("rd", CODE, "msg = ok ? 1 : 0"); push!(vrep.cells, rd); build_dependencies!(vrep)
        @test "vd" in rd.deps && ReportEngine._memo_key(vrep, rd) == ""
        # …and it survives a pin, for the same reason the tag does.
        vpin = Cell("vp", CODE, "ok = Sweep.connected(host)")
        push!(vpin.flags, Symbol("region=gpu")); push!(vpin.flags, :volatile_declared)
        @test ce(vpin) == E.VOLATILE
        # It is Slate's own bookkeeping, never an author tag — so it must not round-trip out to the
        # header as though someone had written it.
        @test :volatile_declared in ReportEngine._INTERNAL_FLAGS
        # A cell PINNED to a region runs in exactly one place — the opposite of everywhere. `using
        # Pkg` inside it earns `:import_scaffold` from harvesting that package's exports, and
        # inferring EVERYWHERE from that stops the cell's DATA ever crossing the boundary: a
        # downstream local cell then fails with an UndefVarError for a value that computed fine on
        # the far side. Pinning beats the inferred shape.
        pin = Cell("pn", CODE, "using Statistics\nrefined = f(landed)")
        push!(pin.flags, Symbol("region=gpu")); push!(pin.flags, :import_scaffold)
        @test ce(pin) == E.PURE
        pinu = Cell("pu2", CODE, "using LinearAlgebra"); infer_bindings!(pinu)
        push!(pinu.flags, Symbol("region=gpu"))
        @test ce(pinu) == E.PURE                                           # …a bare `using` too
        # …but an EXPLICIT everywhere tag still wins: the author wrote that one on purpose.
        pine = Cell("pe", CODE, "register_op!(:foo)")
        push!(pine.flags, Symbol("region=gpu")); push!(pine.flags, :everywhere)
        @test ce(pine) == E.EVERYWHERE
        # …and pinning does not disturb the handle/non-determinism categories.
        pinr = Cell("pr", CODE, "db = DuckDB.DB(p)")
        push!(pinr.flags, Symbol("region=gpu")); push!(pinr.flags, :resource)
        @test ce(pinr) == E.RESOURCE
    end

    @testset "everywhere: author tag round-trips, runtime declaration never does" begin
        # The author tag is a real header token; the runtime classification must NOT be serialized
        # back out as one, or a declaring cell grows a tag its author never wrote.
        @test :everywhere in ReportEngine._KNOWN_TAGS
        @test !(:everywhere in ReportEngine._INTERNAL_FLAGS)
        @test :everywhere_declared in ReportEngine._INTERNAL_FLAGS
        r = parse_report("#%% code id=k everywhere\nregister_op!(:foo)")
        @test :everywhere in r.cells[1].flags
        @test occursin("everywhere", ReportEngine.serialize_report(r))
        # a runtime-declared cell serializes WITHOUT growing an `everywhere` header token
        r2 = parse_report("#%% code id=k2\nregister_op!(:foo)")
        push!(r2.cells[1].flags, :everywhere_declared)
        @test !occursin("everywhere", ReportEngine.serialize_report(r2))
    end

    @testset "anonymous functions never enter writes (synthetic __ExprExpl_anon__ names)" begin
        # ExpressionExplorer reports an anonymous function as a definition named
        # `__ExprExpl_anon__<rand>` — synthetic AND random per analysis. If one leaks into `writes`
        # it becomes a phantom memo name (undefined post-run), which used to block caching for any
        # cell containing a lambda or do-block.
        for src in ("vals = map(x -> x^2, 1:10)",
                    "s = open(io -> read(io, String), \"f\")",
                    "t = map(1:3) do i\n    i + 1\nend")
            c = Cell("c", CODE, src); infer_bindings!(c)
            @test !any(w -> startswith(String(w), "__ExprExpl_anon__"), c.writes)
        end
        c = Cell("c", CODE, "vals = map(x -> x^2, 1:10)"); infer_bindings!(c)
        @test :vals in c.writes              # the real write is still there
    end

    @testset "unknown macro arguments still contribute reads (@chain et al.)" begin
        # ExpressionExplorer swallows an unknown macro's args whole — `@chain rotations begin … end`
        # used to yield ONLY `@chain` as a reference, silently dropping the `rotations` dataflow
        # edge (broken recompute order + wrong memo closures). The arg-scan over-approximates reads.
        c = Cell("c", CODE, "out = @chain rotations begin\n    subset(:linked)\n    groupby(:origin)\nend")
        infer_bindings!(c)
        @test :rotations in c.reads
        @test :subset in c.reads && :groupby in c.reads   # block calls are reads too (using-refined deps)
        @test :out in c.writes
        @test Symbol("@chain") in c.reads                 # the macro itself stays a dep

        # nested macrocalls: the inner one's args are scanned as well
        c = Cell("c", CODE, "r = @outer begin\n    @inner df\nend"); infer_bindings!(c)
        @test :df in c.reads

        # writes are NOT taken from unexpanded macro args — no fabricated producers (an
        # assignment target inside a macro is neither a write nor a read until tier-2 expansion)
        c = Cell("c", CODE, "@someunknownmacro q = 1"); infer_bindings!(c)
        @test :q ∉ c.writes

        # …and neither is an `import`/`using` a macro swallows. `@sweep` lifts one out of its
        # do-block to run on a compute node, so the cell never binds the module here; claiming it
        # would collide with the cell that genuinely does `using Foo` and give its readers a false
        # producer. A TOP-LEVEL using in the same cell is unaffected.
        c = Cell("c", CODE, "v = @sweep(g) do p\n    using Foo\n    Foo.f(p)\nend")
        infer_bindings!(c)
        @test :v in c.writes
        @test :Foo ∉ c.writes
        c = Cell("c", CODE, "using Bar\nw = @somemacro begin\n    import Baz: qux\nend")
        infer_bindings!(c)
        @test :Baz ∉ c.writes && :qux ∉ c.writes
        @test :opaque in c.flags        # the top-level `using Bar` is still a barrier

        # slate handler macros keep their bespoke semantics: @onclick's control is NOT a read
        c = Cell("c", CODE, "@onclick btn begin\n    counter[] = counter[] + step\nend")
        infer_bindings!(c)
        @test :step in c.reads
        @test :btn ∉ c.reads

        # end-to-end: the dependency edge exists — the @chain consumer follows its producer
        r = parse_report("#%% code id=producer\nrotations = 1:10\n" *
                         "#%% code id=consumer\ncurve = @chain rotations begin\n    sum\nend")
        build_dependencies!(r)
        @test "producer" in findcell(r, "consumer").deps
    end

    @testset "redundant `using` unlocks memoization (`:using_redundant`)" begin
        # A `using X; v = solve()` cell provides X's names, yet is still memoizable: the worker caches
        # its genuinely-defined values (writes ∖ provides) and REPLAYS the `using` on restore
        # (`:import_scaffold`) to re-establish scope. `:using_redundant` marks the stricter subset whose
        # replay is a proven no-op (X already in scope upstream) — a HINT, not a safety gate. This block
        # checks both the flags and that providers memoize. Mock the resolved exports so usings aren't opaque.
        empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS)
        ReportEngine._USING_EXPORTS["FakeMemoPkg"] = [:fakesolve]
        ReportEngine._USING_EXPORTS["OtherMemoPkg"] = [:othername]
        try
            r = parse_report("#%% code id=anchor\nusing FakeMemoPkg\n" *
                             "#%% code id=heavy\nusing FakeMemoPkg\nv = fakesolve()\n" *
                             "#%% code id=novel\nusing FakeMemoPkg, OtherMemoPkg\nw = 1\n")
            build_dependencies!(r)
            anchor = findcell(r, "anchor"); heavy = findcell(r, "heavy"); novel = findcell(r, "novel")
            @test :fakesolve in anchor.provides
            @test :import_scaffold in anchor.flags         # a provider → memoizable via import-scaffold replay
            @test !(:using_redundant in anchor.flags)      # …but the FIRST provider, so not a redundant no-op
            @test ReportEngine._memoizable(anchor)         # restore replays its `using` to re-establish scope
            @test :fakesolve in heavy.provides             # heavy re-provides fakesolve (redundantly)
            @test :using_redundant in heavy.flags          # every provided name anchored upstream
            @test ReportEngine._memoizable(heavy)          # …so it memoizes despite providing
            @test :v in heavy.writes && !(:v in heavy.provides)   # the genuinely-defined value
            @test !(:using_redundant in novel.flags)       # OtherMemoPkg is NOVEL here → not redundant…
            @test :import_scaffold in novel.flags          # …yet still an import-scaffold provider
            @test ReportEngine._memoizable(novel)          # so memoizable anyway: restore replays both usings
        finally
            delete!(ReportEngine._USING_EXPORTS, "FakeMemoPkg")
            delete!(ReportEngine._USING_EXPORTS, "OtherMemoPkg")
            empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS)
        end
    end

    @testset "manual mutation declarations (`mutates=` header tag)" begin
        # Tag grammar mirrors needs=; declared names land in cell.mutates AND cell.reads
        # (a mutation is also a read — ordering vs the writer needs the edge).
        @test ReportEngine._manual_mutates(Set([Symbol("mutates=df,v"), :cache])) |> sort == [:df, :v]
        @test ReportEngine._manual_mutates(Set([Symbol("mutates="), :nocache])) == Symbol[]
        r = parse_report("#%% code id=mk\ndf = 1\n" *
                         "#%% code id=hid mutates=df\nupdate(df)\n" *   # no bang — analysis alone can't see it
                         "#%% code id=rd\nz = df + 1")
        build_dependencies!(r)
        hid = findcell(r, "hid")
        @test :df in hid.mutates
        @test :df in hid.reads
        @test "mk" in hid.deps                       # ordered after the writer
        @test "rd" in dependents_of(r, ["hid"])       # readers restale when the mutator re-runs
    end

    @testset "manual edges (`needs=` header tag)" begin
        # Tag grammar: comma list, multiple tokens union, empty segments dropped.
        @test ReportEngine._manual_needs(Set([Symbol("needs=a,b"), Symbol("needs=c"), :cache])) |> sort ==
              ["a", "b", "c"]
        @test ReportEngine._manual_needs(Set([Symbol("needs="), :nocache])) == String[]

        # No shared variable — dataflow alone sees NO edge; the tag asserts one, and the
        # dependents index (staleness propagation) picks it up like any other dep.
        r = parse_report("#%% code id=mktable\nsideeffect = 1\n" *
                         "#%% code id=agg needs=mktable\nres = 2 + 2")
        build_dependencies!(r)
        @test "mktable" in findcell(r, "agg").deps
        @test "agg" in dependents_of(r, ["mktable"])

        # Only an EARLIER CODE cell is a legal target: forward refs, unknown ids, and markdown
        # targets add no edge (and never error) — the UI flags them as inert.
        r = parse_report("#%% code id=early needs=late,ghost\nx1 = 1\n" *
                         "#%% md id=prose\n# words\n" *
                         "#%% code id=late\nx2 = 2\n" *
                         "#%% code id=mdneed needs=prose\nx3 = 3")
        build_dependencies!(r)
        @test isempty(findcell(r, "early").deps)
        @test isempty(findcell(r, "mdneed").deps)

        # A markdown HOLDER may need a code cell (prose narrating table state re-renders with it).
        r = parse_report("#%% code id=a\naa = 1\n#%% md id=m needs=a\nplain prose")
        build_dependencies!(r)
        @test "a" in findcell(r, "m").deps

        # `_memo_key` walks deps transitively — editing the manual upstream's source must
        # invalidate the reader's durable memo (the whole point for CREATE TABLE → readers).
        key_of(src_up) = begin
            rr = parse_report("#%% code id=up\n$src_up\n#%% code id=down needs=up\nd = 1")
            build_dependencies!(rr)
            ReportEngine._memo_key(rr, findcell(rr, "down"))
        end
        k1, k2 = key_of("u = 1"), key_of("u = 2")
        @test !isempty(k1) && !isempty(k2) && k1 != k2

        # The tag survives serialization (it's ordinary free-form tag storage).
        r = parse_report("#%% code id=up\nu = 1\n#%% code id=down needs=up\nd = 1")
        @test occursin("needs=up", ReportEngine.serialize_report(r))
    end

    @testset "locked cell tag: frozen against upstream churn, not against its own edit" begin
        # `_locked_key`/`_set_locked_key!` round-trip through the single-valued `lockedkey=` flag.
        @test ReportEngine._locked_key(Set([Symbol("lockedkey=abc123"), :cache])) == "abc123"
        @test ReportEngine._locked_key(Set([:cache])) == ""
        c = findcell(parse_report("#%% code id=x\n1"), "x")
        ReportEngine._set_locked_key!(c, "k1")
        @test ReportEngine._locked_key(c) == "k1"
        ReportEngine._set_locked_key!(c, "k2")          # replaces, doesn't accumulate
        @test ReportEngine._locked_key(c) == "k2"
        ReportEngine._set_locked_key!(c, "")
        @test ReportEngine._locked_key(c) == ""

        src1 = "#%% code id=a\nbase = 10\n#%% code id=b locked\nderived = base * 2"
        r = parse_report(src1)
        build_dependencies!(r)
        eval_stale!(r)
        @test findcell(r, "b").output.value_repr == "20"
        outB = findcell(r, "b").output

        # Upstream `a` changes — an ordinary dependent would restale; `locked` `b` does not.
        src2 = replace(src1, "base = 10" => "base = 99")
        update_source!(r, src2)
        @test findcell(r, "a").state == STALE           # the actual edit still restales its own cell
        @test findcell(r, "b").state == FRESH            # locked: upstream churn is invisible to it
        @test findcell(r, "b").output === outB           # untouched — still the frozen result

        eval_stale!(r)
        @test findcell(r, "b").output === outB           # confirms it truly never re-ran

        # Editing the LOCKED cell's OWN source still restales it (only "other" changes are frozen out).
        src3 = replace(src2, "derived = base * 2" => "derived = base * 3")
        update_source!(r, src3)
        @test findcell(r, "b").state == STALE

        # The tag survives serialization (ordinary free-form tag storage, like `needs=`/`cache`).
        @test occursin("locked", ReportEngine.serialize_report(r))
    end

    @testset "_BIND_CACHE is a bounded LRU (no wholesale re-inference cliff)" begin
        empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS)
        # Fill past the cap with distinct cell ids; correctness survives the eviction sweep —
        # inference is recomputed (cheap), not skipped or corrupted. One aggregate @test instead of
        # one per cell — thousands of near-identical assertions don't add diagnostic value here.
        n = ReportEngine._BIND_CACHE_MAX + 5
        cells = [Cell("c$i", CODE, "v$i = $i") for i in 1:n]
        # Touch an early entry right before the overflow inserts: an LRU keeps what was USED,
        # a clear-on-full would have dumped it with everything else.
        foreach(infer_bindings!, cells[1:ReportEngine._BIND_CACHE_MAX])
        infer_bindings!(cells[3])                                     # hit → recency refreshed
        foreach(infer_bindings!, cells[(ReportEngine._BIND_CACHE_MAX + 1):n])   # overflow → evict oldest tenth
        @test all(i -> Symbol("v$i") in cells[i].writes, 1:n)
        @test length(ReportEngine._BIND_CACHE) <= ReportEngine._BIND_CACHE_MAX
        @test haskey(ReportEngine._BIND_CACHE, "c3")                  # recently-hit entry survived
        @test haskey(ReportEngine._BIND_CACHE, "c$n")                 # newest survived
        @test !haskey(ReportEngine._BIND_CACHE, "c1")                 # oldest untouched entry evicted
        # Targeted eviction: a cell REMOVED by an edit drops its entry immediately.
        r = parse_report("#%% code id=gone\ngv = 1\n#%% code id=stays\nsv = 2")
        build_dependencies!(r)
        @test haskey(ReportEngine._BIND_CACHE, "gone")
        update_source!(r, "#%% code id=stays\nsv = 2")
        @test !haskey(ReportEngine._BIND_CACHE, "gone")
        @test haskey(ReportEngine._BIND_CACHE, "stays")
        # rebuild_precise! evicts ONLY its own report's cells — one notebook's refinement must not
        # force every other open notebook to re-infer (the cache is shared across notebooks).
        other = parse_report("#%% code id=bystander\nbv = 9")
        build_dependencies!(other)
        @test haskey(ReportEngine._BIND_CACHE, "bystander")
        ReportEngine.rebuild_precise!(r)
        @test haskey(ReportEngine._BIND_CACHE, "bystander")   # untouched by r's rebuild
        @test haskey(ReportEngine._BIND_CACHE, "stays")       # r's cells re-cached by the rebuild
        empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS)   # don't leak into other testsets
    end

    @testset "mutation heuristics add a write (and read)" begin
        for (src, sym) in (("push!(data, 4)", :data),
                           ("data[i] = 5", :data),
                           ("obj.field = 7", :obj),
                           ("v .= 1", :v))
            c = Cell("c", CODE, src); infer_bindings!(c)
            @test sym in c.writes
            @test sym in c.reads
        end
    end

    # The `f!(x)` convention needs a real function NAME before the bang. `!` and `.!` are the
    # negation operators and also end in `!`, so the heuristic used to read `!x` as mutating x —
    # which made every cell that negated a value claim to WRITE it, chaining unrelated cells and
    # raising phantom multi-def conflicts.
    @testset "negation is not a mutating call" begin
        for (src, sym) in (("y = !flag", :flag),                    # plain negation of a name
                           ("y = sum(.!isnan.(v))", :isnan),        # broadcast negation of a broadcast call
                           ("y = map(!isnan, v)", :isnan),          # `!` applied to a function name
                           ("y = !isnan(x)", :isnan))               # `!` applied to a call result
            c = Cell("c", CODE, src); infer_bindings!(c)
            @test !(sym in c.writes)
            @test sym in c.reads                                    # still a read, so the edge is right
        end
        # …and cells using the same pattern stay independent rather than forming a chain.
        r = parse_report("#%% code id=a\na = sum(.!isnan.([1.0, NaN]))\n" *
                         "#%% code id=b\nb = sum(.!isnan.([2.0, NaN]))")
        build_dependencies!(r)
        @test all(isempty(c.deps) for c in r.cells)
    end

    # A dotted CALL shares the `:.` head with field access, but names a function rather than a
    # mutation target — `sort!(f.(v))` sorts a temporary, it does not touch `f`.
    @testset "a broadcast argument is not a mutation target" begin
        c = Cell("c", CODE, "sort!(f.(v))"); infer_bindings!(c)
        @test !(:f in c.writes)
        @test isempty(c.writes)
        c2 = Cell("c2", CODE, "sort!(obj.field)"); infer_bindings!(c2)
        @test :obj in c2.writes            # real field access still resolves to its base
    end

    @testset "@reactive sugar: name is a definer, init is read" begin
        c = Cell("c", CODE, "@reactive level = base + 1"); infer_bindings!(c)
        @test :level in c.writes          # `@reactive x = …` DEFINES x (the reactive producer)
        @test !(:level in c.mutates)      # a definition, not a mutation → no false multidef
        @test :base in c.reads            # init free vars are reads (edge to their writer)
        # a reader of the reactive gets a dep edge to the `@reactive` cell (reactivity wires up)
        r = parse_report("#%% code id=p\n@reactive level = 0\n#%% code id=r\n\"v=\$(level[])\"")
        build_dependencies!(r)
        @test "p" in r.cells[2].deps
        @test !("level" in get(r.meta, "multidef", Set{String}()))   # single definer, no collision
    end

    @testset "graph: most-recent-prior-writer" begin
        r = parse_report("#%% code id=a\nx = 1\n#%% code id=b\ny = x\n" *
                         "#%% code id=c\nx = 2\n#%% code id=d\nz = x")
        build_dependencies!(r)
        @test findcell(r, "b").deps == Set(["a"])    # reads first x
        @test findcell(r, "d").deps == Set(["c"])    # reads redefined x
        @test isempty(findcell(r, "a").deps)
        @test dependents_of(r, Set(["a"])) == Set(["a", "b"])
        @test dependents_of(r, Set(["c"])) == Set(["c", "d"])
    end

    @testset "mutation creates edge to the mutating cell, not the definer" begin
        r = parse_report("#%% code id=a\ndata = [1,2,3]\n" *
                         "#%% code id=b\npush!(data, 4)\n#%% code id=c\nsum(data)")
        build_dependencies!(r)
        @test "b" in findcell(r, "c").deps           # c depends on the mutation
        @test "a" ∉ findcell(r, "c").deps
    end

    @testset "pruned recompute: only stale cells re-run (output identity)" begin
        src1 = "#%% code id=a\nbase = 10\n#%% code id=b\nderived = base * 2\n" *
               "#%% code id=c\nindependent = 99"
        r = parse_report(src1)
        build_dependencies!(r)
        eval_stale!(r)                               # first run: all stale → all eval
        @test findcell(r, "b").output.value_repr == "20"
        outA = findcell(r, "a").output
        outB = findcell(r, "b").output
        outC = findcell(r, "c").output

        # edit only cell `a`
        src2 = replace(src1, "base = 10" => "base = 11")
        update_source!(r, src2)
        @test findcell(r, "a").state == STALE
        @test findcell(r, "b").state == STALE        # dependent of a
        @test findcell(r, "c").state == FRESH        # independent
        @test findcell(r, "c").output === outC       # carried over, untouched

        eval_stale!(r)
        @test findcell(r, "a").output !== outA       # re-ran
        @test findcell(r, "b").output !== outB       # re-ran (dependent)
        @test findcell(r, "c").output === outC       # NOT re-run
        @test findcell(r, "b").output.value_repr == "22"   # recomputed value
        # `independent` is created by eval_stale! (Core.eval) inside this testset; ReTest runs the body
        # in a fixed world, so read it via invokelatest to see the just-defined binding (1.12 world-age).
        @test Base.invokelatest(getproperty, r.mod, :independent) == 99
    end

    @testset "wildcard using / include are barriers" begin
        # A plain `using X` pulls in unknowable exports, and `include` evaluates a whole file →
        # both must stay barriers (downstream conservatively depends). A literal include's file IS
        # read for what it defines (the expansion pass), which adds edges; the barrier is the floor.
        for src in ("using Statistics", "include(\"x.jl\")")
            c = Cell("c", CODE, src); infer_bindings!(c)
            @test :opaque in c.flags
        end
        r = parse_report("#%% code id=a\nx = 1\n#%% code id=setup\nusing Statistics\n" *
                         "#%% code id=b\ny = 2")
        build_dependencies!(r)
        @test :opaque in findcell(r, "setup").flags
        @test "setup" in findcell(r, "b").deps               # downstream depends on the using
        @test "b" in dependents_of(r, Set(["setup"]))        # editing it restales downstream
    end

    @testset "a `using` inside a top-level begin block brings its names in as one written bare" begin
        c = Cell("c", CODE, "begin\n    import Pkg\n    using NotLoadedAnywherePkg\n    ready = true\nend")
        infer_bindings!(c)
        @test :opaque in c.flags && :ready in c.writes && :Pkg in c.writes
        # A cell reading what the `using` brings waits for it, whether its exports are known yet or not.
        r = parse_report("#%% code id=setup\nbegin\n    using Dates\n    \"ready\"\nend\n" *
                         "#%% code id=data\nd = Date(2024, 1)")
        build_dependencies!(r)
        @test "setup" in findcell(r, "data").deps
        @test "data" in dependents_of(r, Set(["setup"]))
        # `let` makes a scope: what is inside it is not the cell's top level.
        l = Cell("l", CODE, "let\n    y = 1\nend"); infer_bindings!(l)
        @test !(:y in l.writes)
    end

    @testset "precise import binds names, is NOT a blanket barrier" begin
        # `import X` / `import X: a` / `using X: a` bring KNOWN names → recorded as writes, so a
        # self-contained import doesn't chain every cell below it (only cells that USE the name dep).
        for (src, name) in (("import Dates", :Dates), ("import Dates: now", :now),
                            ("using Dates: now", :now), ("import Dates as D", :D))
            c = Cell("c", CODE, src); infer_bindings!(c)
            @test !(:opaque in c.flags)
            @test name in c.writes
        end
        r = parse_report("#%% code id=imp\nimport Dates\n" *
                         "#%% code id=user\nDates.today()\n" *
                         "#%% code id=indep\nz = 1")
        build_dependencies!(r)
        @test !(:opaque in findcell(r, "imp").flags)
        @test "imp" in findcell(r, "user").deps               # a cell that USES Dates depends on the import
        @test isempty(findcell(r, "indep").deps)              # an unrelated cell does NOT
        @test !("indep" in dependents_of(r, Set(["imp"])))    # re-running the import won't restale it
    end

    @testset "opaque cell becomes a barrier" begin
        bad = Cell("bad", CODE, "x = (")             # parse error → opaque
        infer_bindings!(bad)
        @test :opaque in bad.flags

        r = parse_report("#%% code id=a\nx = 1\n#%% code id=bad\nx = (\n" *
                         "#%% code id=c\ny = 2")
        build_dependencies!(r)
        @test :opaque in findcell(r, "bad").flags
        @test "bad" in findcell(r, "c").deps         # everything after depends on the barrier
        @test "a" in findcell(r, "bad").deps         # barrier depends on everything before
    end

    @testset "progressive `using` refinement: barrier becomes a precise import after it runs" begin
        # A bare `using X` is an :opaque barrier for STATIC analysis (unknowable exports), but once the
        # cell has run, X is loaded and `refine_usings!` (called at the end of eval_stale!) resolves the
        # real export set and rebuilds deps precisely — downstream depends on it only if it uses a name
        # X brings in. `Dates` is a project dep, so `using Dates` actually loads here.
        empty!(ReportEngine._USING_EXPORTS); empty!(ReportEngine._USING_TRIED); empty!(ReportEngine._BIND_CACHE)
        r = parse_report("#%% code id=u\nusing Dates\n" *
                         "#%% code id=user\np = Day(3)\n" *
                         "#%% code id=indep\nz = 1 + 1")
        build_dependencies!(r)
        @test :opaque in findcell(r, "u").flags            # bare using → barrier BEFORE it runs
        @test "u" in findcell(r, "indep").deps             # conservative: even an unrelated cell depends on it

        eval_stale!(r)                                     # runs all cells, then refines the `using` barrier
        @test !(:opaque in findcell(r, "u").flags)         # refined → no longer a barrier
        @test :Day in findcell(r, "u").writes              # exports recorded as precise writes
        @test "u" in findcell(r, "user").deps              # a cell that USES `Day` depends on it
        @test isempty(findcell(r, "indep").deps)           # an unrelated cell no longer does
        @test !("indep" in dependents_of(r, Set(["u"])))   # editing the using won't restale it
        empty!(ReportEngine._USING_EXPORTS); empty!(ReportEngine._USING_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "blank cell inserted above an opaque cell doesn't perturb its deps" begin
        # Regression: an :opaque cell depends on every prior cell that DEFINES something. A
        # contentless (blank) cell defines nothing, so inserting one above an opaque cell must not
        # change that cell's deps — else `_commit_reorder!` restales the whole downstream tail and
        # re-runs the notebook on a no-op insert.
        r = parse_report("#%% code id=a\nx = 1\n#%% code id=op\nx = (\n#%% code id=d\ny = 2")
        build_dependencies!(r)
        deps_before = copy(findcell(r, "op").deps)
        @test :opaque in findcell(r, "op").flags
        @test "a" in deps_before

        # insert an empty code cell at the very top (above `a`, well above the opaque cell)
        insert!(r.cells, 1, Cell("blank", CODE, ""))
        build_dependencies!(r)
        @test isempty(findcell(r, "blank").writes)
        @test findcell(r, "op").deps == deps_before          # unchanged → no spurious restale
        @test !("blank" in findcell(r, "op").deps)
        @test dependents_of(r, Set(["blank"])) == Set(["blank"])   # nothing downstream of a blank cell
    end

    @testset "macro expansion recovers macro-hidden writes (the @kwdef reactivity hole)" begin
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
        # `Base.@kwdef struct` DEFINES the struct name, but static analysis sees only the unexpanded
        # macrocall — before expansion the write edge is missing, so editing the struct never
        # restaled its readers. prewarm_macros! (inside eval_stale!) expands in the report module
        # and recovers the write.
        r = parse_report("#%% code id=s\nBase.@kwdef struct KwFoo\n    x::Int = 1\nend\n" *
                         "#%% code id=u\nfoo = KwFoo(x = 2)\n" *
                         "#%% code id=indep\nq = 1")
        build_dependencies!(r)
        @test :macrocall in findcell(r, "s").flags          # flagged as an expansion candidate
        eval_stale!(r)
        @test :KwFoo in findcell(r, "s").writes             # recovered definition
        @test "s" in findcell(r, "u").deps                  # reader now depends on the struct cell
        @test isempty(findcell(r, "indep").deps)            # unrelated cell untouched
        @test "u" in dependents_of(r, Set(["s"]))           # editing the struct restales the reader

        # @enum: same shape — `red` used downstream must depend on the @enum cell
        r2 = parse_report("#%% code id=e\n@enum TrafficColor tc_red tc_green\n" *
                          "#%% code id=use\nsig = tc_red")
        build_dependencies!(r2); eval_stale!(r2)
        @test :tc_red in findcell(r2, "e").writes
        @test "e" in findcell(r2, "use").deps

        # A macro that only READS must not fabricate writes (the "steal an edge" guard)
        r3 = parse_report("#%% code id=a\nv = 7\n#%% code id=b\n@show v")
        build_dependencies!(r3); eval_stale!(r3)
        @test :v ∉ ReportEngine.cell_definitions(findcell(r3, "b"))
        @test "a" in findcell(r3, "b").deps                 # the read edge is still there

        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "notebook-defined macros resolve post-drain (refine_macros!)" begin
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
        # The macro doesn't exist until its cell RUNS, so prewarm can't expand it (and must not mark
        # it tried); refine_macros! after the drain recovers the write and rebuilds the graph.
        r = parse_report("#%% code id=m\nmacro defit(name)\n    esc(:(\$name = 41))\nend\n" *
                         "#%% code id=call\n@defit auto_val\n" *
                         "#%% code id=read\nz = auto_val + 1")
        build_dependencies!(r)
        @test isempty(findcell(r, "call").writes)           # invisible before expansion
        eval_stale!(r)
        @test :auto_val in findcell(r, "call").writes       # recovered post-drain
        @test "call" in findcell(r, "read").deps
        @test "read" in dependents_of(r, Set(["call"]))     # editing @defit's call restales the reader
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "a cell whose macro isn't defined yet is retried whole, not resolved in part" begin
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
        # Before its macro exists, only the cell's OTHER statement expands. That partial answer must
        # not be cached as the cell's bindings: the macro's write would then never be recovered.
        r = parse_report("#%% code id=m\nmacro defpart(name)\n    esc(:(\$name = 41))\nend\n" *
                         "#%% code id=call\n@defpart part_val\nalso_val = 1\n" *
                         "#%% code id=read\nz = part_val + 1")
        build_dependencies!(r)
        eval_stale!(r)
        @test :part_val in findcell(r, "call").writes       # the macro's write, recovered post-drain
        @test :also_val in findcell(r, "call").writes
        @test "call" in findcell(r, "read").deps
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "refine_macros! restales readers that raced a recovered producer" begin
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
        # In a PARALLEL drain a reader can start before its (not-yet-linked) macro producer and
        # error; once refinement recovers the write edge, the reader must be restaled so the
        # re-drain runs it in order. Simulate the race by marking the reader ERRORED post-drain.
        r = parse_report("#%% code id=m\nmacro mk(name)\n    esc(:(\$name = 5))\nend\n" *
                         "#%% code id=call\n@mk made_val\n" *
                         "#%% code id=read\nw = made_val * 2")
        build_dependencies!(r); eval_stale!(r)
        @test :made_val in findcell(r, "call").writes
        findcell(r, "read").state = ReportEngine.ERRORED       # pretend it raced and failed
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED)   # force re-resolution
        @test refine_macros!(r; restale_racers = true)
        @test findcell(r, "read").state == STALE               # queued for the follow-up drain
        # …and without the flag (serial drains can't race) nothing is restaled
        findcell(r, "read").state = ReportEngine.ERRORED
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED)
        @test refine_macros!(r)
        @test findcell(r, "read").state == ReportEngine.ERRORED
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "a second macro writer of one name is restaled, though it ran cleanly" begin
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
        # Two cells define the same name through a macro. Recovered after a parallel drain, the second
        # depends on the first and may have raced it, so it re-runs even though it didn't error; being a
        # recovered writer itself must not exempt it. They ran together, so the first re-runs too.
        r = parse_report("#%% code id=m\nmacro mk2(name, v)\n    esc(:(\$name = \$v))\nend\n" *
                         "#%% code id=w1\n@mk2 twice_val 1\n" *
                         "#%% code id=w2\n@mk2 twice_val 2")
        build_dependencies!(r); eval_stale!(r)
        @test "w1" in findcell(r, "w2").deps
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED)   # force re-resolution
        writers = Set{String}()
        @test refine_macros!(r; rebuild = false, recovered = writers)
        @test writers == Set(["w1", "w2"])
        ReportEngine.rebuild_precise!(r)
        ReportEngine.restale_macro_racers!(r, writers)
        @test findcell(r, "w2").state == STALE
        @test findcell(r, "w1").state == STALE        # it ran alongside w2, which may have disturbed it
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "macroexpand config opt-out keeps the conservative analysis" begin
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
        r = parse_report("#%% code id=s\nBase.@kwdef struct KwOpt\n    x::Int = 1\nend\n" *
                         "#%% code id=u\nfoo2 = KwOpt(x = 2)")
        r.meta["macroexpand"] = false
        build_dependencies!(r); eval_stale!(r)
        s = findcell(r, "s")
        @test :KwOpt ∉ setdiff(s.writes, s.observed)        # no expansion-recovered write when opted out…
        @test :KwOpt in s.observed                          # …though the run is still seen to bind it
        @test isempty(ReportEngine.pending_macro_cells(r))  # and no round-trips queued
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE)
    end

    @testset "using-export resolution persists across sessions (disk seed, no round-trip)" begin
        tmp = joinpath(mktempdir(), "usings.json")
        oldpath = ReportEngine._USING_DISK_PATH[]
        ReportEngine._USING_DISK_PATH[] = tmp
        wipe!() = (empty!(ReportEngine._USING_EXPORTS); empty!(ReportEngine._USING_TRIED);
                   empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS);
                   ReportEngine._USING_DISK[] = nothing)
        try
            wipe!()
            src = "#%% code id=u\nusing FakeExpPkg\n#%% code id=r\nfk_fun()"
            r = parse_report(src); build_dependencies!(r)
            k1 = CountingKernel(0)
            @test prewarm_usings!(r, k1)                     # cold: resolves via the kernel…
            @test k1.evals == 1                              # …paying exactly one import round-trip
            @test ReportEngine._USING_EXPORTS["FakeExpPkg"] == [:fk_fun]
            @test "u" in findcell(r, "r").deps               # graph precise from the first run
            @test isfile(tmp)                                # …and the resolution persisted

            wipe!()                                          # "restart": session caches gone, file stays
            r2 = parse_report(src); build_dependencies!(r2)
            k2 = CountingKernel(0)
            @test prewarm_usings!(r2, k2)                    # warm: seeded straight from disk…
            @test k2.evals == 0                              # …with ZERO import round-trips
            @test ReportEngine._USING_EXPORTS["FakeExpPkg"] == [:fk_fun]
            @test "u" in findcell(r2, "r").deps
        finally
            ReportEngine._USING_DISK_PATH[] = oldpath
            wipe!()
        end
    end

    @testset "resolution generation: stale verdicts self-heal WITHOUT rebuild_precise!" begin
        # The invariant this guards: a cached inference verdict is only valid for the resolution
        # state it was computed under. A future code path that mutates _USING_EXPORTS without
        # remembering rebuild_precise! (a pool preload, a remote state sync) must NOT be able to
        # serve the stale verdict — the generation stamp turns the mistake into a lazy recompute.
        tmp = joinpath(mktempdir(), "usings.json")
        oldpath = ReportEngine._USING_DISK_PATH[]
        ReportEngine._USING_DISK_PATH[] = tmp
        wipe2!() = (empty!(ReportEngine._USING_EXPORTS); empty!(ReportEngine._USING_TRIED);
                    empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS);
                    ReportEngine._USING_DISK[] = nothing)
        try
            wipe2!()
            c = Cell("genc", CODE, "using FakeExpPkg")
            infer_bindings!(c)
            @test :opaque in c.flags                    # unresolved → barrier, and now CACHED
            r = parse_report("#%% code id=genc\nusing FakeExpPkg")
            # Resolve through the kernel and DELIBERATELY skip rebuild_precise! / cache clearing.
            @test ReportEngine.resolve_usings!(r, CountingKernel(0), ["FakeExpPkg"])
            c2 = Cell("genc", CODE, "using FakeExpPkg")
            infer_bindings!(c2)                         # same id, same source, same hash…
            @test !(:opaque in c2.flags)                # …but the generation moved → recomputed
            @test :fk_fun in c2.writes
        finally
            ReportEngine._USING_DISK_PATH[] = oldpath
            wipe2!()
        end
    end

    @testset "backref: a top-level read above its definer is flagged (ordering footgun)" begin
        # Cell A reads x, cell B (below) defines it — edges point backward, so document order
        # silently swallows the dependency; the diagnostic surfaces it (reader, definer).
        r = parse_report("#%% code id=a\ny = x + 1\n#%% code id=b\nx = 3")
        build_dependencies!(r)
        @test r.meta["backref"] == Dict("x" => ["a", "b"])
        # reordering clears it
        r2 = parse_report("#%% code id=b\nx = 3\n#%% code id=a\ny = x + 1")
        build_dependencies!(r2)
        @test isempty(r2.meta["backref"])
        # a forward reference inside a FUNCTION BODY is legit — resolved at call time, never flagged
        r3 = parse_report("#%% code id=a\nf() = g()\n#%% code id=b\ng() = 1")
        build_dependencies!(r3)
        @test isempty(r3.meta["backref"])
        r3b = parse_report("#%% code id=a\nfunction h()\n    later_val + 1\nend\n#%% code id=b\nlater_val = 2")
        build_dependencies!(r3b)
        @test isempty(r3b.meta["backref"])
        # a name PROVIDED below (import) is availability, not an ordering mistake
        r4 = parse_report("#%% code id=a\nt = now()\n#%% code id=b\nimport Dates: now")
        build_dependencies!(r4)
        @test isempty(r4.meta["backref"])
        # a name only MUTATED below is not DEFINED below
        r5 = parse_report("#%% code id=a\ns = sum(acc)\n#%% code id=b\npush!(acc, 1)")
        build_dependencies!(r5)
        @test isempty(r5.meta["backref"])
        # markdown interpolation reads are immediate — prose above its value is the same footgun
        r6 = parse_report("#%% md id=m\nvalue: {{ shown }}\n#%% code id=d\nshown = 42")
        build_dependencies!(r6)
        @test r6.meta["backref"] == Dict("shown" => ["m", "d"])
    end

    @testset "global-theme cells wire theme→plot edges (Makie theme reactivity)" begin
        # set_theme! mutates process state no binding carries — the synthetic _THEME_SENTINEL
        # write/read pair turns that into real dataflow, so theme edits restale figures.
        r = parse_report("#%% code id=th\nset_theme!(theme_dark())\n" *
                         "#%% code id=plot\nfig = Figure(); lines!(Axis(fig[1, 1]), xs, ys); fig\n" *
                         "#%% code id=pure\nz = 1 + 1")
        build_dependencies!(r)
        @test "th" in findcell(r, "plot").deps              # figure depends on the theme setter
        @test isempty(findcell(r, "pure").deps)             # pure compute untouched
        @test "plot" in dependents_of(r, Set(["th"]))       # editing the theme restales the figure
        @test !("pure" in dependents_of(r, Set(["th"])))
        @test isempty(r.meta["multidef"])                   # the sentinel never reads as a collision
        @test ReportEngine._memo_key(r, findcell(r, "th")) != ""   # theme setter → memoizable via theme-replay on restore
        # consecutive theme cells chain (update_theme! composes onto set_theme!'s state)
        r2 = parse_report("#%% code id=a\nset_theme!(theme_dark())\n" *
                          "#%% code id=b\nupdate_theme!(fontsize = 20)\n" *
                          "#%% code id=p\nfig = Figure()")
        build_dependencies!(r2)
        @test "a" in findcell(r2, "b").deps
        @test "b" in findcell(r2, "p").deps                 # the figure follows the LAST mutation
        @test "p" in dependents_of(r2, Set(["a"]))          # editing the first still reaches it
        # no theme cell above a plot ⇒ a read with no writer ⇒ no edge
        r3 = parse_report("#%% code id=p\nfig = Figure()\n#%% code id=q\nq = 2")
        build_dependencies!(r3)
        @test isempty(findcell(r3, "p").deps)
    end

    @testset "ground truth: restale never under-invalidates (randomized notebooks)" begin
        # THE invariant ("staleness never under-invalidates", deps.jl header): for notebooks whose
        # true dataflow is known BY CONSTRUCTION, the engine's blast radius must contain every cell
        # whose result could actually change — for every possible single-cell edit. Over-restale is
        # allowed (precision is best-effort); under-restale is the bug class this guards against,
        # across plain bindings, in-place mutation, markdown interpolation, deferred function refs,
        # and macro-hidden writes all at once.
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS)
        rng = Random.MersenneTwister(23)
        ok = true
        for trial in 1:15
            n = rand(rng, 6:18)
            io = IOBuffer()
            truedeps = [Int[] for _ in 1:n]        # cell idx → TRUE direct upstream cell idxs
            writer_of = Dict{Symbol,Int}()          # name → its (unique) defining cell
            mutators_of = Dict{Symbol,Vector{Int}}()
            # cells 1–2: a macro-hidden definition + its reader (exercises expansion recovery)
            print(io, "#%% code id=c1\nBase.@kwdef struct GT$(trial); x::Int = 1; end\n")
            writer_of[Symbol("GT$(trial)")] = 1
            print(io, "#%% code id=c2\ngtv = [GT$(trial)().x]\n")
            push!(truedeps[2], 1); writer_of[:gtv] = 2
            for i in 3:n
                avail = collect(keys(writer_of))
                # a name's TRUE producers: its definer + every prior mutator
                producers(nm, upto) = vcat(writer_of[nm],
                                           [m for m in get(mutators_of, nm, Int[]) if m < upto])
                style = rand(rng)
                if style < 0.15                                        # mutation cell
                    nm = rand(rng, avail)
                    print(io, "#%% code id=c$i\npush!($nm, 1)\n")
                    append!(truedeps[i], producers(nm, i))
                    push!(get!(mutators_of, nm, Int[]), i)
                elseif style < 0.3                                     # markdown reader
                    nm = rand(rng, avail)
                    print(io, "#%% md id=c$i\nvalue: {{ sum($nm) }}\n")
                    append!(truedeps[i], producers(nm, i))
                elseif style < 0.4                                     # deferred function def (no immediate dep)
                    nm = rand(rng, avail)
                    print(io, "#%% code id=c$i\ngtf$i() = sum($nm)\n")
                    writer_of[Symbol("gtf$i")] = i                     # over-restale here is fine; under isn't asserted
                else                                                   # plain definer reading 0–3 names
                    reads = unique(rand(rng, avail, rand(rng, 0:min(3, length(avail)))))
                    rhs = isempty(reads) ? "[$i]" : "[" * join(("sum($r)" for r in reads), " + ") * "]"
                    nm = Symbol("gt$i")
                    print(io, "#%% code id=c$i\n$nm = $rhs\n")
                    for r in reads
                        append!(truedeps[i], producers(r, i))
                    end
                    writer_of[nm] = i
                end
            end
            r = parse_report(String(take!(io)))
            build_dependencies!(r)
            ReportEngine.prewarm_macros!(r)          # in-process expansion — no eval needed
            # true transitive dependents of each cell (forward closure over truedeps)
            fwd = [Int[] for _ in 1:n]
            for (i, ds) in enumerate(truedeps), d in unique(ds)
                push!(fwd[d], i)
            end
            for seed in 1:n
                truth = Set{Int}([seed]); queue = [seed]
                while !isempty(queue)
                    for d in fwd[pop!(queue)]
                        d in truth || (push!(truth, d); push!(queue, d))
                    end
                end
                engine = dependents_of(r, Set(["c$seed"]))
                ok &= all(t -> "c$t" in engine, truth)
            end
        end
        @test ok
        empty!(ReportEngine._MACRO_BINDS); empty!(ReportEngine._MACRO_TRIED); empty!(ReportEngine._BIND_CACHE); empty!(ReportEngine._BIND_TICKS)
    end

    @testset "structural fuzz: garbage in, invariants hold (never a throw)" begin
        # Load-bearing structural invariants under hostile input: parse/build/update cycles over
        # notebooks salted with unparseable garbage must never throw, and must always leave
        # (1) every dep pointing at an EARLIER cell (document order = topological order),
        # (2) the dependents index an exact transpose of deps, (3) byid complete, (4) no self-deps.
        rng = Random.MersenneTwister(31)
        garbage = ("x = (", "@nosuchmacro q = ", ")))(((", "function f(", "end end", "\"unterminated",
                   "x = 1; y = (a b c)", "🤖 = ∅ ⊕ ∅")
        structural_ok(r) = begin
            pos = Dict(c.id => i for (i, c) in enumerate(r.cells))
            all(c -> all(d -> haskey(pos, d) && pos[d] < pos[c.id], c.deps), r.cells) &&
            all(c -> !(c.id in c.deps), r.cells) &&
            length(r.byid) == length(r.cells) &&
            Set((p, d) for (p, ds) in r.dependents for d in ds) ==
                Set((d, c.id) for c in r.cells for d in c.deps)
        end
        ok = true
        for trial in 1:20
            n = rand(rng, 4:14)
            mk() = begin
                io = IOBuffer()
                for i in 1:n
                    if rand(rng) < 0.3
                        print(io, "#%% code id=g$i\n$(rand(rng, garbage))\n")
                    else
                        prev = rand(rng, 1:max(1, i - 1))
                        print(io, "#%% code id=g$i\nfz$i = $(i == 1 ? "1" : "fz$prev + 1")\n")
                    end
                end
                String(take!(io))
            end
            src = mk()
            r = try
                rr = parse_report(src); build_dependencies!(rr); rr
            catch
                ok = false; continue
            end
            ok &= structural_ok(r)
            for _ in 1:3                     # edit cycles: mutate one random cell's source
                cells = split(src, "#%% "; keepempty = false)
                j = rand(rng, 1:length(cells))
                header, _ = split(String(cells[j]), '\n'; limit = 2)
                cells[j] = header * "\nfzedit = $(rand(rng, 1:99))\n"
                src = join(("#%% " * String(c) for c in cells), "")
                try
                    update_source!(r, src)
                catch
                    ok = false; break
                end
                ok &= structural_ok(r)
            end
        end
        @test ok
    end

    @testset "dependents index: BFS ≡ the old fixpoint (equivalence oracle)" begin
        # `dependents_of` walks `report.dependents` (the transpose of `deps`, rebuilt by
        # `build_dependencies!`). Keep the pre-index fixpoint as the reference: any divergence on a
        # random graph means the index is stale or the transpose is wrong.
        function reference_dependents(report, ids)
            stale = Set{String}(ids)
            changed = true
            while changed
                changed = false
                for c in report.cells
                    if c.id ∉ stale && !isdisjoint(c.deps, stale)
                        push!(stale, c.id)
                        changed = true
                    end
                end
            end
            return stale
        end
        rng = Random.MersenneTwister(7)
        ok = true
        for trial in 1:25
            n = rand(rng, 3:25)
            io = IOBuffer()
            for i in 1:n
                r = rand(rng)
                if r < 0.08
                    print(io, "#%% code id=c$i\nx$i = (\n")                    # opaque barrier
                elseif r < 0.16 && i > 1
                    print(io, "#%% md id=c$i\nvalue is {{ x$(rand(rng, 1:i-1)) }}\n")  # interpolating md
                else
                    reads = i == 1 ? Int[] : unique(rand(rng, 1:i-1, rand(rng, 0:3)))
                    rhs = isempty(reads) ? "$i" : join(("x$j" for j in reads), " + ")
                    print(io, "#%% code id=c$i\nx$i = $rhs\n")
                end
            end
            rep = parse_report(String(take!(io)))
            build_dependencies!(rep)
            # the transpose really is the transpose of `deps`
            ok &= all(c -> all(p -> c.id in get(rep.dependents, p, String[]), c.deps), rep.cells)
            for _ in 1:5
                seed = Set(("c$(rand(rng, 1:n))" for _ in 1:rand(rng, 1:3)))
                ok &= dependents_of(rep, seed) == reference_dependents(rep, seed)
            end
        end
        @test ok
    end

    @testset "multidef: names defined in 2+ cells are flagged" begin
        r = parse_report("#%% code id=a\nx = 1\ng() = 1\n#%% code id=b\nx = 2\n#%% code id=c\nz = 3")
        build_dependencies!(r)
        md = r.meta["multidef"]
        @test "x" in md            # defined in cells a and b
        @test !("g" in md)         # single definer
        @test !("z" in md)         # single definer
        # single-cell notebook → nothing flagged
        r2 = parse_report("#%% code id=a\nx = 1\ny = 2")
        build_dependencies!(r2)
        @test isempty(r2.meta["multidef"])
        # LOCALS mutated in place (let-block / comprehension / loop locals) must NOT count as global
        # writes — two cells each mutating their OWN same-named local is not a collision.
        r3 = parse_report("#%% code id=a\nlet\n  acc = zeros(3)\n  acc[1] = 1\n  push!(acc, 0.0)\n  sum(acc)\nend\n" *
                          "#%% code id=b\nlet\n  acc = zeros(2)\n  acc[2] = 9\n  sum(acc)\nend")
        build_dependencies!(r3)
        @test isempty(r3.meta["multidef"])          # `acc` is local to each cell — no real collision
        # In-place mutation is NOT a definition, so it never counts toward the multi-def collision (which
        # flags redefinitions — 2+ DEFINERS). Two cells that only MUTATE the same global don't define it, so
        # nothing is flagged; `buf` being undefined is a runtime error, caught elsewhere — not a multi-def.
        r4 = parse_report("#%% code id=a\nbuf[1] = 1\n#%% code id=b\npush!(buf, 2)")
        build_dependencies!(r4)
        @test isempty(r4.meta["multidef"])
        @test :buf in findcell(r4, "a").mutates                     # recorded as a mutation…
        @test !(:buf in cell_definitions(findcell(r4, "a")))        # …NOT a definition
        # The reactive producer+handler pattern: one cell DEFINES a value, another MUTATES it in place
        # (`prog[] = …`). The mutator is not a second definer, so this is NOT flagged — the false collision
        # (and false "defines" label) the mutate/rebind split fixes.
        r4b = parse_report("#%% code id=a\nprog = 0\n#%% code id=b\nprog[] = 5")
        build_dependencies!(r4b)
        @test isempty(r4b.meta["multidef"])
        @test :prog in cell_definitions(findcell(r4b, "a"))         # cell a defines prog
        @test :prog in findcell(r4b, "b").mutates                   # cell b only mutates it
        @test !(:prog in cell_definitions(findcell(r4b, "b")))      # …so it is not a definer
        # `using X` in TWO cells is NOT a collision — re-importing the same exports is a no-op, not a
        # redefinition (the reported bug). Seed the resolved-exports cache (normally filled post-eval).
        lock(ReportEngine._USING_LOCK) do; ReportEngine._USING_EXPORTS["FakeMod"] = [:foo, :bar]; end
        r5 = parse_report("#%% code id=a\nusing FakeMod\n#%% code id=b\nusing FakeMod\nfoo()\n")
        build_dependencies!(r5)
        @test isempty(r5.meta["multidef"])                       # foo/bar are PROVIDED (imported), not defined
        @test :foo in findcell(r5, "a").writes                   # …still in `writes` (so readers get a dep edge)
        @test :foo in findcell(r5, "a").provides                 # …and marked as provided, not a definition
        # a genuine redefinition ALONGSIDE the import is still flagged; the import name is not
        lock(ReportEngine._USING_LOCK) do; ReportEngine._USING_EXPORTS["FakeMod2"] = [:baz]; end
        r6 = parse_report("#%% code id=a\nusing FakeMod2\nq = 1\n#%% code id=b\nq = 2\n")
        build_dependencies!(r6)
        @test "q" in r6.meta["multidef"] && !("baz" in r6.meta["multidef"])
    end

    @testset "methods added in several cells are multiple dispatch, not a collision" begin
        r = parse_report("#%% code id=a\nstruct Foo end\nBase.show(io::IO, ::Foo) = print(io, \"foo\")\n" *
                         "#%% code id=b\nstruct Bar end\nfunction Base.show(io::IO, ::MIME\"text/plain\", ::Bar)\n  print(io, \"bar\")\nend\n" *
                         "#%% code id=c\narea(r::Real) = π * r^2\n" *
                         "#%% code id=d\narea(s::Tuple) = s[1] * s[2]\n" *
                         "#%% code id=e\ntotal = area(2.0) + area((1, 3))\n")
        build_dependencies!(r)
        @test isempty(r.meta["multidef"])
        # A caller depends on every cell holding a method of what it calls, not only the last one.
        @test issubset(Set(["c", "d"]), findcell(r, "e").deps)
        # The same method in two cells is a redefinition, whatever its arguments are called.
        r2 = parse_report("#%% code id=a\nf(x::Int) = 1\n#%% code id=b\nf(y::Int) = 2\n")
        build_dependencies!(r2)
        @test "f" in r2.meta["multidef"]
        # A name assigned as a value in one cell and given a method in another still collides, and the
        # assignment starts the method chain over: a reader depends only on the cells after it.
        r3 = parse_report("#%% code id=a\ng(x) = 1\n#%% code id=b\ng = 5\n#%% code id=c\ng(x::Int) = 2\n#%% code id=d\ng(3)\n")
        build_dependencies!(r3)
        @test "g" in r3.meta["multidef"]
        @test "c" in findcell(r3, "d").deps && !("a" in findcell(r3, "d").deps)
    end

    @testset "`global x` is a write, even where EE reads it as a local" begin
        # Reported against the BonitoSlate example: a cell assigning its result with `global` from
        # inside a `let`, and a reader that never got an edge to it. ExpressionExplorer sees the
        # name bound EARLIER in the same scope and calls it a local, reporting no definition at all
        # — but one `global v` makes every `v` in that scope the global, so the cell does bind it.
        # A missing edge is not a missing optimisation: the reader shows a stale value with no
        # error, or on a first run reaches a binding that does not exist yet (world age).
        shadow = "#%% code id=w\nlet\n  s = ([1,2,3,4], nothing)\n  sx, _ = s\n  global sx = sum(sx)\nend\n" *
                 "#%% code id=r\nsx * 10"
        r = parse_report(shadow); build_dependencies!(r)
        @test :sx in findcell(r, "w").writes
        @test "w" in findcell(r, "r").deps

        # The same shape without destructuring — a plain local, then `global`.
        r2 = parse_report("#%% code id=w\nlet\n  v = 1\n  global v = 2\nend\n#%% code id=r\nv")
        build_dependencies!(r2)
        @test :v in findcell(r2, "w").writes && "w" in findcell(r2, "r").deps

        # Every spelling of the declaration binds, including bare, typed and multiple.
        for (src, want) in ("let\n  global a\n  a = 1\nend" => [:a],
                            "let\n  global b::Int = 1\nend" => [:b],
                            "let\n  global c, d = (1, 2)\nend" => [:c, :d],
                            "for i in 1:1\n  global e = i\nend" => [:e],
                            "if true\n  global f = 1\nend" => [:f])
            got = ReportEngine._collect_global_decls!(Set{Symbol}(), Meta.parse(src))
            @test sort(collect(got)) == want
        end
        # `_` is a discard, not a binding.
        @test isempty(ReportEngine._collect_global_decls!(Set{Symbol}(), Meta.parse("let\n  global _, g = (1,2)\nend")) ∩ Set([:_]))

        # A `global` in a function BODY binds when the function is CALLED, not when the defining
        # cell runs — so this pass abstains rather than wiring an edge from every helper.
        @test isempty(ReportEngine._collect_global_decls!(Set{Symbol}(), Meta.parse("function h()\n  global hv = 1\nend")))
        @test isempty(ReportEngine._collect_global_decls!(Set{Symbol}(), Meta.parse("k() = (global kv = 1)")))
        # …and a cell with no `global` at all is untouched.
        @test isempty(ReportEngine._collect_global_decls!(Set{Symbol}(), Meta.parse("let\n  v = 1\n  v + 1\nend")))
    end

    @testset "`eval` is a barrier, like `include`" begin
        # `@eval x = 1` / `eval(:(x = 1))` / `Core.eval(m, ex)` bind a global that no macro-aware
        # pass can see, because the expression is assembled at RUN time — macroexpand.jl resolves
        # `@enum` and `Base.@kwdef` precisely and can say nothing about these. Unmarked, the reader
        # kept a stale value with no error, which is how this was found.
        for src in ("@eval ev = 1", "eval(:(ev = 1))", "Core.eval(@__MODULE__, :(ev = 1))",
                    "Base.eval(Main, :(ev = 1))")
            r = parse_report("#%% code id=w\n$src\n\n#%% code id=r\nev")
            build_dependencies!(r)
            @test :opaque in findcell(r, "w").flags
            @test "w" in findcell(r, "r").deps
        end
        # …and the blast radius stays where it was: an ordinary cell keeps a PRECISE edge rather
        # than becoming a barrier, and an unrelated macro wires nothing at all.
        r = parse_report("#%% code id=w\npv = 1\n\n#%% code id=r\npv")
        build_dependencies!(r)
        @test !(:opaque in findcell(r, "w").flags) && "w" in findcell(r, "r").deps
        r2 = parse_report("#%% code id=w\n@show 1 + 1\n\n#%% code id=r\nqq")
        build_dependencies!(r2)
        @test !(:opaque in findcell(r2, "w").flags) && isempty(findcell(r2, "r").deps)
        # `include` is untouched by the widened callee test, dotted form included.
        for src in ("include(\"x.jl\")", "Main.include(\"x.jl\")")
            r3 = parse_report("#%% code id=w\n$src\n\n#%% code id=r\nzz")
            build_dependencies!(r3)
            @test :opaque in findcell(r3, "w").flags
        end
    end

end

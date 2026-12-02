# Tools a notebook offers agents — `@agent_tool`.
#
#     """
#         shot_energy(shot::Int; window::Float64 = 1.0) -> String
#
#     The stored energy of shot `shot`, averaged over `window` seconds.
#     """
#     @agent_tool access = :view function shot_energy(shot::Int; window::Float64 = 1.0)
#         …
#     end
#
# The function is defined like any other. On a hub of one's own the worker offers it through its gate,
# so agents of the Kaimon server see it as soon as the cell runs. A hosted hub reads the declarations
# from the notebook's source instead (`agent_tool_decls`), so its knowledge base can list them without
# running anything, and a call runs the function in the notebook's worker (collab.jl). `access` is who
# on the project may call it there, `:contribute` (the default) or `:view`; `name` renames the tool.
#
# Shared by the engine and the worker, like tools.jl, whose `_gate_module` it uses.

"Who on a project may call a notebook's tool: its contributors, or everyone who can view it."
const AGENT_TOOL_ACCESS = ("contribute", "view")

# `@agent_tool [name = "…"] [access = :view] <function definition>` → its options and the definition.
function _agent_tool_parts(args)
    args = filter(a -> !(a isa LineNumberNode), collect(args))
    isempty(args) && error("@agent_tool expects a function definition")
    opts = Dict{Symbol,String}()
    for a in args[1:end-1]
        (a isa Expr && a.head === :(=) && a.args[1] isa Symbol) ||
            error("@agent_tool takes `name = \"…\"` and `access = :view` before the function")
        k, v = a.args[1], a.args[2]
        k in (:name, :access) || error("@agent_tool has no option `$k`")
        (v isa QuoteNode || v isa Symbol || v isa AbstractString) || error("@agent_tool's `$k` must be written out, not computed")
        opts[k] = string(v isa QuoteNode ? v.value : v)
    end
    get(opts, :access, "contribute") in AGENT_TOOL_ACCESS || error("@agent_tool's access is :contribute or :view")
    occursin(r"^[A-Za-z_][A-Za-z0-9_]*$", get(opts, :name, "x")) || error("@agent_tool's name is letters, digits and _")
    return opts, last(args)
end

# The call of a function definition, `function f(…) … end` or `f(…) = …`, past `where` and a return type.
function _agent_tool_call(fdef)
    (fdef isa Expr && fdef.head in (:function, :(=))) || return nothing
    sig = fdef.args[1]
    while sig isa Expr && sig.head in (:where, :(::))
        sig = sig.args[1]
    end
    return (sig isa Expr && sig.head === :call && sig.args[1] isa Symbol) ? sig : nothing
end

"`@agent_tool`'s expansion: the definition (documentable), then the tool offered through the worker's gate."
function _agent_tool_expand(args...)
    opts, fdef = _agent_tool_parts(args)
    call = _agent_tool_call(fdef)
    call === nothing && error("@agent_tool expects a named function definition")
    f = call.args[1]
    return Expr(:block,
                esc(Expr(:macrocall, GlobalRef(Base, Symbol("@__doc__")), LineNumberNode(0), fdef)),
                :(__slate_offer_tool($(get(opts, :name, string(f))), $(esc(f)))),
                nothing)
end

"""
    _offer_agent_tool(name, f)

Offer `f` as tool `name` through this process's gate when one is running (a notebook worker's is),
merged with the tools it serves already. Without a running gate it does nothing.
"""
function _offer_agent_tool(name::AbstractString, f::Function)
    g = _gate_module()
    (g === nothing || !isdefined(g, :_running) || !Base.invokelatest(getfield(g, :_running))) && return nothing
    try
        tool = Base.invokelatest(getfield(g, :GateTool), String(name), f)
        Base.invokelatest(getfield(g, :serve); tools = [tool], force = true)
    catch e
        @debug "slate: could not offer a notebook's tool" name exception = e
    end
    return nothing
end

# ── Reading declarations from source ─────────────────────────────────────────────────────────────

"""
    agent_tool_decls(source) -> Vector{Dict{String,Any}}

The tools `@agent_tool` declares in Julia source `source` (a cell's), read from the source alone:
each `name`, `function`, `description` (its docstring), `access` and `schema`, the JSON schema of its
parameters. A declaration that cannot be read is left out.
"""
function agent_tool_decls(source::AbstractString)
    out = Dict{String,Any}[]
    occursin("@agent_tool", source) || return out
    ex = try
        Meta.parseall(source)
    catch
        return out
    end
    _walk_agent_tools!(out, ex, "")
    return out
end

_is_doc_macro(m) = m === Symbol("@doc") || m == GlobalRef(Core, Symbol("@doc"))

function _walk_agent_tools!(out, ex, doc::String)
    ex isa Expr || return
    if ex.head === :macrocall
        args = filter(a -> !(a isa LineNumberNode), ex.args[2:end])
        if _is_doc_macro(ex.args[1]) && length(args) == 2
            _walk_agent_tools!(out, args[2], args[1] isa AbstractString ? String(args[1]) : "")
        elseif ex.args[1] === Symbol("@agent_tool")
            d = try
                _agent_tool_decl(args, doc)
            catch
                nothing
            end
            d === nothing || push!(out, d)
        end
    elseif ex.head in (:toplevel, :block)
        foreach(a -> _walk_agent_tools!(out, a, ""), ex.args)
    end
    return
end

function _agent_tool_decl(args, doc::String)
    opts, fdef = _agent_tool_parts(args)
    call = _agent_tool_call(fdef)
    call === nothing && return nothing
    props, required = Dict{String,Any}(), String[]
    for a in call.args[2:end]
        if a isa Expr && a.head === :parameters
            for k in a.args
                _agent_tool_param!(props, required, k, true)
            end
        else
            _agent_tool_param!(props, required, a, false)
        end
    end
    schema = Dict{String,Any}("type" => "object", "properties" => props)
    isempty(required) || (schema["required"] = required)
    f = string(call.args[1])
    return Dict{String,Any}("name" => get(opts, :name, f), "function" => f,
                            "description" => strip(doc), "access" => get(opts, :access, "contribute"),
                            "schema" => schema)
end

# One parameter of the signature: `x`, `x::T`, `x::T = v` (optional), or a splat (left out).
function _agent_tool_param!(props, required, a, kw::Bool)
    optional = a isa Expr && a.head === :kw
    optional && (a = a.args[1])
    a isa Expr && a.head === :... && return
    name, T = a isa Symbol ? (a, :Any) :
              (a isa Expr && a.head === :(::) && length(a.args) == 2 && a.args[1] isa Symbol) ? (a.args[1], a.args[2]) :
              return
    props[string(name)] = _json_type(T)
    optional || push!(required, string(name))
    return
end

const _JSON_INTEGER = (:Int, :Int64, :Int32, :Integer, :UInt, :UInt64, :UInt32)
const _JSON_NUMBER = (:Float64, :Float32, :Real, :Number, :AbstractFloat)
const _JSON_STRING = (:String, :AbstractString, :Symbol)

# The JSON schema of a parameter type written `T` in a signature. A type with no JSON counterpart is
# taken as a string, naming the type, which the worker converts on the way in.
function _json_type(T)
    T in _JSON_INTEGER && return Dict{String,Any}("type" => "integer")
    T in _JSON_NUMBER && return Dict{String,Any}("type" => "number")
    T in _JSON_STRING && return Dict{String,Any}("type" => "string")
    T === :Bool && return Dict{String,Any}("type" => "boolean")
    if T isa Expr && T.head === :curly && T.args[1] in (:Vector, :AbstractVector) && length(T.args) == 2
        return Dict{String,Any}("type" => "array", "items" => _json_type(T.args[2]))
    end
    if T isa Expr && T.head === :curly && T.args[1] === :Union
        others = filter(x -> x !== :Nothing, T.args[2:end])
        length(others) == 1 && return _json_type(only(others))
    end
    T === :Any && return Dict{String,Any}()
    return Dict{String,Any}("type" => "string", "description" => "Julia type: $T")
end

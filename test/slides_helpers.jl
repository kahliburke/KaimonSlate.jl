# The setup that the slide deck test files (`test_slides*.jl`) share. Each file includes it into its
# own module.
using ReTest
using Poppler_jll
import JSON
using KaimonSlate
const NS = KaimonSlate.NotebookServer
const RE = KaimonSlate.ReportEngine

_mknb(src) = NS.LiveNotebook("deck", "/tmp/slidetest.jl", RE.parse_report(src),
    RE.InProcessKernel(), 1, String[], String[], ReentrantLock(), Channel{String}[],
    ReentrantLock(), "", false, Dict{String,String}())

# A tool type for `create_tools` that keeps what each tool was registered with.
struct _XTool; name::String; f::Any; timeout_ms::Any; end
_XTool(name, f; timeout_ms = nothing) = _XTool(String(name), f, timeout_ms)

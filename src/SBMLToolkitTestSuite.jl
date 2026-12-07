module SBMLToolkitTestSuite

using Catalyst: ReactionSystem
using DataFrames: DataFrame, rename!
using DelimitedFiles: readdlm, writedlm
using ModelingToolkit: AbstractSystem, ODESystem, bound_parameters, complete, equations,
    observed, parameters
using OrdinaryDiffEqRosenbrock: Rodas4, Rodas5
using Plots: plot, plot!, savefig
using SBML: readSBMLFromString, set_level_and_version
using SBMLToolkit: checksupport_file, convert_simplify_math
using SciMLBase: ODEProblem, solve, successful_retcode

import Catalyst
import Downloads
import ModelingToolkit
import Sundials

# Catalyst v16 / MTK v11 replaced `convert(ODESystem, rs; ...)` with
# `Catalyst.ode_model(rs; ...)` and renamed `structural_simplify` to `mtkcompile`.
# These shims keep the verifier working against both the v14/v15+v9 stack and the
# v16+v11 stack until the lower bounds are dropped.
@static if pkgversion(Catalyst) >= v"16"
    _to_odesystem(rs; kwargs...) = Catalyst.ode_model(rs; kwargs...)
else
    _to_odesystem(rs; kwargs...) = convert(ODESystem, rs; kwargs...)
end

@static if isdefined(ModelingToolkit, :mtkcompile)
    _simplify_system(sys) = ModelingToolkit.mtkcompile(sys)
else
    _simplify_system(sys) = ModelingToolkit.structural_simplify(sys)
end

const algomap = Dict(
    "00177" => Rodas4(),
    "00170" => Rodas5(),
    "00305" => Rodas5(),
    "00325" => Rodas5(),
    "00862" => Rodas4(),
    "00863" => Rodas4(),
    "00864" => Rodas4(),
    "00882" => Rodas4()
)

const special_tolerances = Dict(
    "00172" => 100,
    "00201" => 100,
    "00358" => 100,
    "00387" => 100
)

const expected_errs = [
    "are not yet implemented.",
    "Please make reaction irreversible or rearrange kineticLaw to the form `term1 - term2`.",
    "COBREXA.jl",  # Occurs when model requires fbc package
    "Stoichiometry must be a non-negative integer.",
    "RequestError(",
    "neither reactions or rateRules",
]

function getcases(case_ids::AbstractVector{<:Integer})
    return map(x -> x[(end - 4):end], .*("0000", string.(case_ids)))
end

"""
    setup_settings_txt(text::AbstractString) -> Dict{String, Union{Int, Float64}}

Parse settings from an SBML test case settings file.
Returns a dictionary mapping setting names to their numeric values.
"""
function setup_settings_txt(text::AbstractString)
    ls = split(text, "\n")
    spls = split.(ls, ": ")
    filter!(x -> length(x) == 2, spls)
    result = Dict{String, Union{Int, Float64}}()
    for parts in spls
        key = String(parts[1])
        val = Meta.parse(parts[2])
        if val isa Int
            result[key] = val
        elseif val isa Float64
            result[key] = val
        elseif val isa Integer
            result[key] = Int(val)
        elseif val isa Real
            result[key] = Float64(val)
        end
    end
    return result
end

# `DataFrame(sol)` holds only the unknowns of the compiled system.
function _add_eliminated_outputs!(sol_df::DataFrame, sol, sys::AbstractSystem, requested)
    observed_names = Set(chopsuffix(string(eq.lhs), "(t)") for eq in observed(sys))
    parameter_names = Set(string(p) for ps in (parameters(sys), bound_parameters(sys)) for p in ps)
    for name in setdiff(requested, names(sol_df))
        if name in observed_names
            sol_df[!, name] = sol[Symbol(name)]
        elseif name in parameter_names
            sol_df[!, name] = fill(sol.ps[Symbol(name)], length(sol.t))
        end
    end
    return sol_df
end

function to_concentrations(sol, ml, res_df::DataFrame, ia::Dict, sys = nothing)
    volumes = [1.0]
    sol_df = DataFrame(sol)
    # The test suite heads the time column `time` in some cases and `Time` in others.
    rename!(sol_df, [first(names(res_df)); chopsuffix.(names(sol_df)[2:end], "(t)")])
    isnothing(sys) || _add_eliminated_outputs!(sol_df, sol, sys, names(res_df))
    for sn in names(sol_df)[2:end]
        if haskey(ml.species, sn)
            spec = ml.species[sn]
            comp = ml.compartments[spec.compartment]
            ic = spec.initial_concentration
            # isnothing(ic) || haskey(ia, sn[1:end-3]) ? push!(volumes, 1.) : push!(volumes, comp.size)
            isnothing(spec.initial_amount) ? push!(volumes, comp.size) : push!(volumes, 1.0)  # Todo: see if this line works better than the above
        else
            push!(volumes, 1.0)
        end
    end
    sol_df = sol_df ./ Array(volumes)'

    idx = [sol.t[i] in res_df[:, 1] ? true : false for i in 1:length(sol.t)]
    sol_df = sol_df[idx, :]
    return sol_df[:, [c for c in names(res_df) if c in names(sol_df)]]
end

function _matches_reference(sol_df::DataFrame, res_df::DataFrame)
    reference_names = names(res_df)
    names(sol_df) == reference_names || return false
    sol_df[!, 1] == res_df[!, 1] || return false
    return all(reference_names[2:end]) do name
        isapprox(sol_df[!, name], res_df[!, name]; atol = 1.0e-9, rtol = 3.0e-2)
    end
end

"plots the difference between the suites' reported solution and DiffEq's sol"
function verify_plot(
        case::AbstractString, sys, solm::AbstractMatrix, resm::AbstractMatrix,
        ts::AbstractVector, logdir::AbstractString
    )
    open(joinpath(logdir, case * ".txt"), "w") do file
        write(file, "Reactions:\n")
        write(file, repr(equations(sys)) * "\n")
        write(file, "ODEs:\n")
        write(file, repr(equations(sys)) * "\n")
    end
    plt = plot(ts, solm)
    plt = plot!(ts, resm, linestyle = :dot)
    return savefig(joinpath(logdir, case * ".png"))
end

function read_case(case::AbstractString)
    base_url = "https://raw.githubusercontent.com/sbmlteam/sbml-test-suite/master/cases/semantic/$case/$case"
    sbml_url = base_url * "-sbml-l3v2.xml"
    settings_url = base_url * "-settings.txt"
    results_url = base_url * "-results.csv"

    sbml = String(take!(Downloads.download(sbml_url, IOBuffer())))
    settings = String(take!(Downloads.download(settings_url, IOBuffer())))
    results = String(take!(Downloads.download(results_url, IOBuffer())))

    # Read results
    settings = setup_settings_txt(settings)
    values, header = readdlm(IOBuffer(results), ','; header = true)
    res_df = DataFrame(values, vec(header))
    return (sbml, settings, res_df)
end

function checksupport_string(sbml::AbstractString)
    return mktemp() do path, io
        write(io, sbml)
        close(io)
        checksupport_file(path)
    end
end

function write_results(path::AbstractString, results::DataFrame)
    open(path, "w") do io
        writedlm(io, permutedims(string.(names(results))), ',')
        writedlm(io, Matrix(results), ',')
    end
    return path
end

function verify_case(
        case::AbstractString, logdir::AbstractString; verbose::Bool = true, reader = read_case
    )
    k = 0
    diffeq_retcode = :nothing
    expected_err = false
    res = false
    err = ""
    try
        # Read case
        sbml, settings, res_df = reader(case)
        # Read SBML
        checksupport_string(sbml)
        ml = readSBMLFromString(
            sbml, doc -> begin
                set_level_and_version(3, 2)(doc)
                convert_simplify_math(doc)
            end
        )
        # ia = readSBMLFromString(sbml, doc -> begin
        #     set_level_and_version(3, 2)(doc)
        # end)

        # ia = ia.initial_assignments
        ia = Dict()  # Todo: figure out if ia are divided by volume or not (688 isn't)
        k = 1

        rs = complete(ReactionSystem(ml))
        k = 2

        sys = _to_odesystem(
            rs; include_zero_odes = true,
            combinatoric_ratelaws = false
        )
        if length(ml.events) > 0
            sys = ODESystem(ml)
        end
        k = 3

        ssys = _simplify_system(sys)
        k = 4

        ts = res_df[:, 1]  # LinRange(settings["start"], settings["duration"], settings["steps"]+1)
        prob = ODEProblem(
            ssys, Pair[], (settings["start"], Float64(settings["duration"]));
            saveat = ts
        )
        k = 5

        algorithm = get(algomap, case, Sundials.CVODE_BDF())
        f = get(special_tolerances, case, 1.0)
        sol = solve(
            prob, algorithm; abstol = settings["absolute"] / f,
            reltol = settings["relative"] / f
        )
        diffeq_retcode = sol.retcode
        k = successful_retcode(diffeq_retcode) ? 6 : k

        sol_df = to_concentrations(sol, ml, res_df, ia, ssys)
        write_results(joinpath(logdir, "SBMLTk_" * case * ".csv"), sol_df)

        solm = Matrix(sol_df)
        resm = Matrix(res_df[:, [c for c in names(sol_df) if c in names(res_df)]])
        res = _matches_reference(sol_df, res_df)
        res || verify_plot(case, sys, solm, resm, ts, logdir)
    catch e
        err = string(e)
        expected_err = any(occursin.(expected_errs, err))
        if length(err) > 1000 # cutoff since I got ArgumentError: row size (9088174) too large
            err = err[1:1000]
        end
    finally
        verbose && @info("Case $(case) done with a code $k and error msg: $err")
        return (case, expected_err, res, err, k, diffeq_retcode)
    end
end

"""
    verify_all(case_ids::AbstractVector{<:Integer}, logdir::AbstractString; verbose = true) -> DataFrame

Run SBML semantic-test-suite cases with SBMLToolkit and write per-case diagnostics to
`logdir`.

# Arguments
- `case_ids`: integer semantic-test-suite case identifiers. Each identifier is padded to
  five digits before its SBML resources are downloaded.
- `logdir`: writable directory for the summary CSV, simulated trajectories, and failure
  diagnostics.

# Keyword Arguments
- `verbose = true`: print each case result and the final summary table when `true`.

# Returns
A `DataFrame` with one row per requested case and the columns `case`, `expected_err`,
`res`, `error`, `k`, and `diffeq_retcode`. `res` records numerical agreement with the
reference data. `expected_err` distinguishes known unsupported SBML constructs from
unexpected failures, while `k` records the last completed verification stage.

# Notes
This function downloads the official SBML test-suite resources and writes files to
`logdir`; callers should use it in an environment with network access. Failed numerical
comparisons produce a text diagnostic and a plot in `logdir`.

# Examples
```julia
using SBMLToolkitTestSuite

mktempdir() do logdir
    verify_all([172], logdir; verbose = false)
end
```
"""
function verify_all(case_ids::AbstractVector{<:Integer}, logdir::AbstractString; verbose::Bool = true)
    cases = getcases(case_ids)
    df = DataFrame(
        case = String[], expected_err = Bool[], res = Bool[],
        error = String[], k = Int64[], diffeq_retcode = Any[]
    )
    for case in cases
        ret = verify_case(case, logdir; verbose = verbose)
        verbose && @info ret
        push!(df, ret, promote = true)
    end
    verbose && print(df)
    fn = joinpath(logdir, "test_suite_$(cases[1])-$(cases[end]).csv")
    write_results(fn, df)
    return df
end

export verify_all

end
